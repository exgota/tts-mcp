import CoreML
import Foundation

/// Kokoro-82M as static Core ML stages, token IDs in, 24 kHz audio out.
///
/// duration (CPU, FP32 front) → expand to frames → pitch and noise (CPU, FP32) → decoder front
/// (Neural Engine) while the harmonic source is built on the CPU → row-folded vocoder (Neural
/// Engine) → inverse STFT. The GPU is not used.
///
/// Stage order and packages follow github.com/mattmireles/kokoro-coreml. Placement was measured on
/// an M4 against an FP32 reference. In FP16 on the Neural Engine the duration front (a 12-layer
/// ALBERT) costs 1.8 dB of same-excitation SNR and the pitch stage costs 10 dB, so both run in FP32
/// on the CPU. The decoder and vocoder tolerate FP16 and are far faster on the Neural Engine. With
/// the GPU out of the pipeline there is no GPU wake-up stall after idle and no GPU compile cache.
final class SynthesisPipeline {
    static let sampleRate = 24_000
    /// Token capacities of the duration functions, ascending. A text takes the smallest that holds it.
    static let tokenCapacities = [32, 64, 128]
    static var tokenCapacity: Int { tokenCapacities.last! }
    /// Duration frames are 40 per second, 600 samples each.
    static let samplesPerFrame = 600
    static let noiseSeed: UInt64 = 42

    struct Bucket {
        let seconds: Int
        /// Capacity in duration frames.
        var frames: Int { seconds * 40 }
    }

    static let buckets = [Bucket(seconds: 2), Bucket(seconds: 3), Bucket(seconds: 7)]
    /// Loaded at start, because short and typical alerts use them. The others load on first use.
    static let residentSeconds: Set<Int> = [2, 3]
    static var maximumFrames: Int { buckets.last!.frames }

    struct Timings: Codable {
        var duration = 0.0
        var pitch = 0.0
        var decoderFront = 0.0
        var vocoder = 0.0
        var inverseTransform = 0.0
        var total = 0.0

        mutating func add(_ other: Timings) {
            duration += other.duration
            pitch += other.pitch
            decoderFront += other.decoderFront
            vocoder += other.vocoder
            inverseTransform += other.inverseTransform
            total += other.total
        }

        var summary: String {
            String(
                format: "duration %.0f, pitch %.0f, decoder %.0f, vocoder %.0f ms",
                duration * 1000, pitch * 1000, decoderFront * 1000, vocoder * 1000)
        }
    }

    struct Output {
        let audio: [Float]
        /// Frames per token as the model predicted them, and as spoken after bucket fitting.
        let modelDurations: [Int]
        let durations: [Int]
        let frames: Int
        let bucketSeconds: Int
        let timings: Timings
        /// Everything the FP32 reference needs to reproduce this call.
        let harmonicSource: [Float]
        let noise: [Float]
    }

    private struct BucketModels {
        let pitchFront: MLModel
        let pitchBack: MLModel
        let decoderFront: MLModel
        let vocoder: MLModel
        let geometry: FoldGeometry
        let noise: [Float]
    }

    /// The throwaway Neural Engine pass runs only after a quiet spell this long. Back to back it
    /// would only compete with the stages it is meant to help.
    static let wakeIdleSeconds = 5.0
    /// The bucket whose decoder front the throwaway pass runs: the one typical alerts use.
    static let wakeBucketSeconds = 3

    private let modelDirectory: URL
    private let idleUnloadSeconds: Double
    private struct DurationModels {
        let capacity: Int
        let front: MLModel
        let back: MLModel
    }

    private let durationModels: [DurationModels]
    /// Short and typical alerts use these, so they are always loaded.
    private let residentModels: [Int: BucketModels]
    /// Other buckets load on first use and unload after `idleUnloadSeconds` without one. Guarded by
    /// `residencyLock`, because the unload runs on its own queue.
    private var onDemandModels: [Int: BucketModels] = [:]
    private var lastUse: [Int: UInt64] = [:]
    private var unloadPending = false
    private let residencyLock = NSLock()
    private let wakeInputs: MLFeatureProvider
    private let linearWeights: [Float]
    private let linearBias: Float
    /// Only the synthesizing thread touches it.
    private var lastFinished: UInt64?

    private static func nanoseconds() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

    private static func load(
        _ name: String, _ units: MLComputeUnits, in directory: URL, function: String? = nil
    ) throws -> MLModel {
        let url = directory.appendingPathComponent("\(name).mlmodelc")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SpeechError.model("missing \(url.path)")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        configuration.functionName = function
        return try MLModel(contentsOf: url, configuration: configuration)
    }

    /// The four packages of a bucket load side by side, about twice as fast as one after another.
    /// Each stage is one package with a function per bucket, so the weights are stored once.
    private static func loadBucket(_ bucket: Bucket, in directory: URL) throws -> BucketModels {
        var pitchFront: MLModel?, pitchBack: MLModel?, decoderFront: MLModel?, vocoder: MLModel?
        var failure: Error?
        let lock = NSLock()
        let jobs: [() throws -> Void] = [
            {
                pitchFront = try load(
                    "kokoro_pitch_front_multifunction", .cpuOnly, in: directory, function: "t\(bucket.frames)")
            },
            {
                pitchBack = try load(
                    "kokoro_pitch_back_multifunction", .cpuOnly, in: directory, function: "t\(bucket.frames)")
            },
            {
                decoderFront = try load(
                    "kokoro_decoder_pre_multifunction", .cpuAndNeuralEngine, in: directory,
                    function: "bucket_\(bucket.seconds)s")
            },
            { vocoder = try load("kokoro_generator_fold_\(bucket.seconds)s", .cpuAndNeuralEngine, in: directory) },
        ]
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            do { try jobs[index]() } catch {
                lock.lock()
                failure = failure ?? error
                lock.unlock()
            }
        }
        if let failure { throw failure }
        guard let pitchFront, let pitchBack, let decoderFront, let vocoder else {
            throw SpeechError.model("bucket \(bucket.seconds)s did not load")
        }
        guard let geometry = FoldGeometry(model: vocoder) else {
            throw SpeechError.model("vocoder for \(bucket.seconds)s is not a folded package")
        }
        return BucketModels(
            pitchFront: pitchFront, pitchBack: pitchBack, decoderFront: decoderFront,
            vocoder: vocoder, geometry: geometry,
            // The harmonic source noise depends only on the seed and the bucket length.
            noise: harmonicNoise(f0FrameCount: bucket.frames * 2, seed: noiseSeed))
    }

    /// Loads the resident buckets up front, so a typical alert never pays a load. Larger buckets
    /// load when an alert needs them.
    init(modelDirectory: URL, idleUnloadSeconds: Double) throws {
        self.modelDirectory = modelDirectory
        self.idleUnloadSeconds = idleUnloadSeconds
        struct HarmonicWeights: Decodable {
            let linear_weights: [Float]
            let linear_bias: Float
        }
        let weights = try JSONDecoder().decode(
            HarmonicWeights.self,
            from: Data(contentsOf: modelDirectory.appendingPathComponent("hnsf_weights.json")))
        linearWeights = weights.linear_weights
        linearBias = weights.linear_bias

        durationModels = try Self.tokenCapacities.map {
            DurationModels(
                capacity: $0,
                front: try Self.load(
                    "kokoro_duration_front_multifunction", .cpuOnly, in: modelDirectory, function: "t\($0)"),
                back: try Self.load(
                    "kokoro_duration_back_multifunction", .cpuOnly, in: modelDirectory, function: "t\($0)"))
        }
        var resident: [Int: BucketModels] = [:]
        for bucket in Self.buckets where Self.residentSeconds.contains(bucket.seconds) {
            resident[bucket.seconds] = try Self.loadBucket(bucket, in: modelDirectory)
        }
        residentModels = resident

        let wake = Bucket(seconds: Self.wakeBucketSeconds)
        wakeInputs = try MLDictionaryFeatureProvider(dictionary: [
            "asr": MLFeatureValue(multiArray: try makeArray([1, 512, wake.frames])),
            "f0": MLFeatureValue(multiArray: try makeArray([1, 1, wake.frames * 2])),
            "n_input": MLFeatureValue(multiArray: try makeArray([1, 1, wake.frames * 2])),
            "ref_s": MLFeatureValue(multiArray: try makeArray([1, 256])),
            "mask": MLFeatureValue(multiArray: try makeArray([1, 1, wake.frames])),
        ])
    }

    // MARK: - Residency

    private func models(for bucket: Bucket) throws -> BucketModels {
        if let resident = residentModels[bucket.seconds] { return resident }
        residencyLock.lock()
        defer { residencyLock.unlock() }
        let loaded: BucketModels
        if let existing = onDemandModels[bucket.seconds] {
            loaded = existing
        } else {
            loaded = try Self.loadBucket(bucket, in: modelDirectory)
            onDemandModels[bucket.seconds] = loaded
        }
        lastUse[bucket.seconds] = Self.nanoseconds()
        scheduleUnload(after: idleUnloadSeconds)
        return loaded
    }

    /// Starts loading, in the background, the bucket an utterance of about `frames` duration frames
    /// will need, so the load runs under the duration stage instead of after it.
    func anticipate(frames: Int) {
        guard let bucket = Self.buckets.first(where: { $0.frames >= frames }),
              !Self.residentSeconds.contains(bucket.seconds) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in _ = try? models(for: bucket) }
    }

    /// Unloads every on-demand bucket now, for a caller that loaded them only to compile their programs.
    func unloadOnDemandBuckets() {
        residencyLock.lock()
        defer { residencyLock.unlock() }
        onDemandModels.removeAll()
        lastUse.removeAll()
    }

    /// Must hold `residencyLock`.
    private func scheduleUnload(after seconds: Double) {
        guard !unloadPending else { return }
        unloadPending = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds + 0.25) { [self] in
            unloadIdleBuckets()
        }
    }

    private func unloadIdleBuckets() {
        residencyLock.lock()
        defer { residencyLock.unlock() }
        unloadPending = false
        let now = Self.nanoseconds()
        var soonest: Double?
        for seconds in Array(onDemandModels.keys) {
            let idle = Double(now &- (lastUse[seconds] ?? 0)) / 1e9
            if idle >= idleUnloadSeconds {
                onDemandModels[seconds] = nil
                lastUse[seconds] = nil
            } else {
                soonest = min(soonest ?? .infinity, idleUnloadSeconds - idle)
            }
        }
        if let soonest { scheduleUnload(after: soonest) }
    }

    /// - Parameters:
    ///   - tokens: phoneme IDs framed by the boundary token, at most `tokenCapacity`.
    ///   - style: 256-value voice style row.
    func synthesize(tokens: [Int32], style: [Float], speed: Float) throws -> Output {
        try autoreleasepool { try run(tokens: tokens, style: style, speed: speed) }
    }

    private func run(tokens: [Int32], style: [Float], speed: Float) throws -> Output {
        guard tokens.count <= Self.tokenCapacity else { throw SpeechError.utteranceTooLong }
        var timings = Timings()
        let start = CFAbsoluteTimeGetCurrent()
        var mark = start
        func lap() -> Double {
            let now = CFAbsoluteTimeGetCurrent()
            defer { mark = now }
            return now - mark
        }

        // After a quiet spell the Neural Engine takes about 20 ms to power up. A throwaway pass
        // pays that while the CPU is busy with the duration and pitch stages. Back to back the
        // engine is already awake, so the pass is skipped.
        let started = Self.nanoseconds()
        let quiet = lastFinished.map { Double(started &- $0) / 1e9 >= Self.wakeIdleSeconds } ?? true
        let wake = DispatchGroup()
        if quiet, let waking = residentModels[Self.wakeBucketSeconds] {
            DispatchQueue.global(qos: .userInteractive).async(group: wake) { [wakeInputs] in
                _ = try? waking.decoderFront.prediction(from: wakeInputs)
            }
        }
        // An alert rejected below must not leave the pass running into the next call.
        defer {
            wake.wait()
            lastFinished = Self.nanoseconds()
        }

        // Duration.
        guard let duration = durationModels.first(where: { $0.capacity >= tokens.count }) else {
            throw SpeechError.utteranceTooLong
        }
        let tokenCapacity = duration.capacity
        let identifiers = try MLMultiArray(shape: [1, NSNumber(value: tokenCapacity)], dataType: .int32)
        let attention = try MLMultiArray(shape: [1, NSNumber(value: tokenCapacity)], dataType: .int32)
        let identifierPointer = identifiers.dataPointer.assumingMemoryBound(to: Int32.self)
        let attentionPointer = attention.dataPointer.assumingMemoryBound(to: Int32.self)
        for index in 0..<tokenCapacity {
            identifierPointer[index] = index < tokens.count ? tokens[index] : 0
            attentionPointer[index] = index < tokens.count ? 1 : 0
        }
        let styleArray = try makeArray([1, 256], values: style)
        let speedArray = try makeArray([1], values: [speed])
        let front = try predict(duration.front, ["input_ids": identifiers, "attention_mask": attention])
        let back = try predict(duration.back, [
            "d_en": output(front, "d_en"), "t_cnn": output(front, "t_cnn"),
            "ref_s": styleArray, "speed": speedArray, "attention_mask": attention,
        ])
        let predicted = try output(back, "pred_dur")
        var durations = (0..<tokens.count).map { max(1, Int(predicted[[0, NSNumber(value: $0)]].doubleValue.rounded())) }
        let modelDurations = durations
        Self.fitSmallBucket(&durations, tokens: tokens)
        let frames = durations.reduce(0, +)
        guard let bucket = Self.buckets.first(where: { $0.frames >= frames }) else { throw SpeechError.utteranceTooLong }
        // A larger bucket that is not loaded yet loads here, and the time counts as duration.
        let models = try self.models(for: bucket)
        timings.duration = lap()

        // Expand to frames, then predict pitch and noise.
        let aligned = try expandToFrames(
            floatValues(try output(back, "d")), durations: durations, channels: 640,
            tokenLength: tokenCapacity, capacity: bucket.frames, tokenMajor: true)
        let text = try expandToFrames(
            floatValues(try output(back, "t_en")), durations: durations, channels: 512,
            tokenLength: tokenCapacity, capacity: bucket.frames, tokenMajor: false)
        let mask = try makeArray([1, 1, bucket.frames], values: [Float](repeating: 1, count: frames))
        let prosodyStyle = try makeArray([1, 128], values: Array(style[128..<256]))
        let shared = try predict(models.pitchFront, ["en": aligned, "mask": mask])
        let pitch = try predict(models.pitchBack, ["x": output(shared, "x"), "s": prosodyStyle, "mask": mask])
        let pitchLength = bucket.frames * 2
        var f0 = Array(floatValues(try output(pitch, "F0_pred")).prefix(frames * 2))
        var noiseCurve = Array(floatValues(try output(pitch, "N_pred")).prefix(frames * 2))
        f0 += [Float](repeating: 0, count: pitchLength - f0.count)
        noiseCurve += [Float](repeating: 0, count: pitchLength - noiseCurve.count)
        timings.pitch = lap()

        // The harmonic source needs only the pitch curve, so it runs on the CPU while the decoder
        // front runs on the Neural Engine.
        var harmonic: (har: [Float], frames: Int) = ([], 0)
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInteractive).async(group: group) { [linearWeights, linearBias] in
            harmonic = buildHarmonicSource(
                f0Padded: f0, linearWeights: linearWeights, linearBias: linearBias,
                seed: Self.noiseSeed, noise: models.noise)
        }
        defer { group.wait() }
        wake.wait()
        let decoded = try predict(models.decoderFront, [
            "asr": text,
            "f0": try makeArray([1, 1, pitchLength], values: f0),
            "n_input": try makeArray([1, 1, pitchLength], values: noiseCurve),
            "ref_s": styleArray,
            "mask": mask,
        ])
        group.wait()
        timings.decoderFront = lap()

        // Vocoder.
        let validFrames = frames * 2
        let vocoderInput = try foldedGeneratorInputs(
            xPre: output(decoded, "x_pre"), validXPreFrames: validFrames, har: harmonic.har,
            harFrames: harmonic.frames, refS: style, geometry: models.geometry)
        let logits = try output(models.vocoder.prediction(from: vocoderInput), "logits")
        timings.vocoder = lap()
        var audio = foldedGeneratorAudio(logits: logits, validXPreFrames: validFrames, geometry: models.geometry)
        audio.removeLast(max(0, audio.count - frames * Self.samplesPerFrame))
        timings.inverseTransform = lap()
        timings.total = CFAbsoluteTimeGetCurrent() - start

        return Output(
            audio: audio, modelDurations: modelDurations, durations: durations, frames: frames, bucketSeconds: bucket.seconds, timings: timings,
            harmonicSource: harmonic.har, noise: models.noise)
    }

    /// Token IDs of ; : , . ! ? and the dashes, and of the space between words.
    private static let punctuationTokens: Set<Int32> = [1, 2, 3, 4, 5, 6, 9, 10]
    private static let spaceToken: Int32 = 16

    /// A smaller bucket's vocoder takes about two thirds of the next one's time or less, and a typical
    /// alert overruns a bucket by a few frames. Such an utterance (up to 12% over a bucket other than
    /// the largest) gives up time from the final stop, then the gaps between words, then the
    /// drawn-out last sound, then the longest sounds, until it fits. The leading silence stays: the
    /// model mutes its first quarter second regardless.
    static func fitSmallBucket(_ durations: inout [Int], tokens: [Int32]) {
        guard durations.count > 3 else { return }
        for bucket in buckets.dropLast() {
            let capacity = bucket.frames
            var excess = durations.reduce(0, +) - capacity
            if excess <= 0 { return }
            guard excess <= capacity * 12 / 100 else { continue }
            let inner = 1..<(durations.count - 1)
            let finalStop = inner.last.map { punctuationTokens.contains(tokens[$0]) ? $0 : nil } ?? nil
            let lastSound = inner.reversed().first {
                !punctuationTokens.contains(tokens[$0]) && tokens[$0] != spaceToken
            }
            func shorten(_ indices: [Int], floor: Int) {
                var progressed = true
                while excess > 0, progressed {
                    progressed = false
                    for index in indices where excess > 0 && durations[index] > floor {
                        durations[index] -= 1
                        excess -= 1
                        progressed = true
                    }
                }
            }
            shorten(finalStop.map { [$0] } ?? [], floor: 2)
            shorten(inner.filter { tokens[$0] == spaceToken || punctuationTokens.contains(tokens[$0]) }, floor: 1)
            shorten(lastSound.map { [$0] } ?? [], floor: 8)
            while excess > 0 {
                guard let longest = inner.max(by: { durations[$0] < durations[$1] }), durations[longest] > 2 else { break }
                durations[longest] -= 1
                excess -= 1
            }
            return
        }
    }

    private func predict(_ model: MLModel, _ inputs: [String: MLMultiArray]) throws -> MLFeatureProvider {
        let features = inputs.mapValues { MLFeatureValue(multiArray: $0) }
        return try model.prediction(from: MLDictionaryFeatureProvider(dictionary: features))
    }

    private func output(_ provider: MLFeatureProvider, _ name: String) throws -> MLMultiArray {
        guard let array = provider.featureValue(for: name)?.multiArrayValue else {
            throw SpeechError.model("missing output \(name)")
        }
        return array
    }
}

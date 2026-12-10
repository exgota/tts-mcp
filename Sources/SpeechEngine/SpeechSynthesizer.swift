import Foundation

/// User pronunciation overrides, `~/.config/tts-mcp/lexicon.json`. `substitutions` replace a
/// written word with words to say; `phonemes` give a word its pronunciation in Kokoro's alphabet.
public struct PronunciationLexicon: Codable, Sendable {
    public var substitutions: [String: String]
    public var phonemes: [String: String]

    public init(substitutions: [String: String] = [:], phonemes: [String: String] = [:]) {
        self.substitutions = substitutions
        self.phonemes = phonemes
    }

    public static func load(_ url: URL) throws -> PronunciationLexicon {
        try JSONDecoder().decode(PronunciationLexicon.self, from: Data(contentsOf: url))
    }
}

public struct SpeechRequest: Sendable {
    public var text: String
    public var voice: String
    public var speed: Float
    public var priority: AlertPriority
    public var chime: Bool

    public init(
        text: String, voice: String? = nil, speed: Float? = nil, priority: AlertPriority = .normal,
        chime: Bool = true
    ) {
        self.text = text
        self.voice = voice ?? SpeechSynthesizer.defaultVoice
        let base = speed ?? SpeechSynthesizer.defaultSpeed
        self.speed = min(2, max(0.5, base * (priority == .urgent ? 1.06 : 1)))
        self.priority = priority
        self.chime = chime
    }
}

public struct RenderedSpeech: Sendable {
    /// Finished 24 kHz mono audio, ready to play.
    public let samples: [Float]
    public let spokenText: String
    public let phonemes: String
    public let segments: Int
    public let bucketSeconds: [Int]
    public let synthesisSeconds: Double
    /// Parts of `synthesisSeconds`: written text to tokens, Core ML and DSP, headphone finishing.
    public let textSeconds: Double
    public let modelSeconds: Double
    public let finishingSeconds: Double
    /// Where `modelSeconds` went, for diagnosing a slow alert.
    public let stages: String
    public var audioSeconds: Double { Double(samples.count) / Double(SynthesisPipeline.sampleRate) }
}

/// What the FP32 reference needs to reproduce one vocoder call, plus the native raw output.
public struct ReferenceCapture: Codable, Sendable {
    public let tokens: [Int32]
    public let style: [Float]
    public let speed: Float
    public let modelDurations: [Int]
    public let durations: [Int]
    public let frames: Int
    /// (22, frames * 1200 + 1) harmonic source features used by the native vocoder.
    public let harmonicSource: [Float]
    /// (9, frames * 600) Gaussian noise mixed into the nine harmonics.
    public let noise: [Float]
    public let audio: [Float]
}

/// Text to finished audio. Not thread safe: the daemon calls it from one queue.
public final class SpeechSynthesizer {
    public static let defaultVoice = "af_heart"
    public static let defaultSpeed: Float = 1.05
    public static let sampleRate = SynthesisPipeline.sampleRate
    /// Alerts longer than this are cut; a notification is not an audiobook.
    public static let characterLimit = 1200
    /// How long the model for alerts over three seconds stays loaded after its last use.
    public static let largeBucketIdleSeconds = 60.0

    private let modelDirectory: URL
    private let lexiconURL: URL?
    private let pipeline: SynthesisPipeline
    private var voices: VoiceLibrary
    private var phonemizer: Phonemizer
    private var normalizer: TextNormalizer
    private var lexiconDate: Date?

    public init(
        modelDirectory: URL, lexiconURL: URL?,
        largeBucketIdleSeconds: Double = SpeechSynthesizer.largeBucketIdleSeconds
    ) throws {
        self.modelDirectory = modelDirectory
        self.lexiconURL = lexiconURL
        pipeline = try SynthesisPipeline(modelDirectory: modelDirectory, idleUnloadSeconds: largeBucketIdleSeconds)
        voices = VoiceLibrary(directory: modelDirectory.appendingPathComponent("voices"))
        let lexicon = Self.readLexicon(lexiconURL)
        phonemizer = try Phonemizer(modelDirectory: modelDirectory, customPhonemes: lexicon.phonemes)
        normalizer = TextNormalizer(substitutions: lexicon.substitutions)
        lexiconDate = Self.modificationDate(lexiconURL)
    }

    public var voiceNames: [String] { voices.names }

    private static func modificationDate(_ url: URL?) -> Date? {
        guard let url else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func readLexicon(_ url: URL?) -> PronunciationLexicon {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return PronunciationLexicon() }
        do {
            return try PronunciationLexicon.load(url)
        } catch {
            FileHandle.standardError.write(Data("lexicon ignored, \(url.path): \(error)\n".utf8))
            return PronunciationLexicon()
        }
    }

    /// Picks up lexicon edits without a restart.
    private func reloadLexiconIfChanged() throws {
        let date = Self.modificationDate(lexiconURL)
        guard date != lexiconDate else { return }
        let lexicon = Self.readLexicon(lexiconURL)
        phonemizer = try Phonemizer(modelDirectory: modelDirectory, customPhonemes: lexicon.phonemes)
        normalizer = TextNormalizer(substitutions: lexicon.substitutions)
        lexiconDate = date
    }

    /// Whether `voice` names installed voice packs. Safe to call from any thread.
    public static func isValid(voice: String, among names: [String]) -> Bool {
        let components = voice.split(separator: "+")
        return !components.isEmpty && components.allSatisfy { component in
            let fields = component.split(separator: ":")
            guard fields.count <= 2, let name = fields.first else { return false }
            let weight = fields.count > 1 ? Float(fields[1]) ?? 0 : 1
            return weight > 0 && weight.isFinite && names.contains(name.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Runs every bucket once so the Neural Engine has compiled every program. The on-demand bucket is
    /// unloaded afterwards, and loads again from Core ML's compile cache when an alert needs it.
    public func warmUp() throws {
        for text in [
            "Ready.", "Build finished, all tests passed.",
            "The speech service is ready and warmed up for the first alert.",
        ] {
            _ = try render(SpeechRequest(text: text, chime: false))
        }
        pipeline.unloadOnDemandBuckets()
    }

    /// The tones that open an alert, which `render` also prepends when the request asks for them.
    public static func chime(_ priority: AlertPriority) -> [Float] {
        AudioFinisher.chime(priority)
    }

    public func render(_ request: SpeechRequest) throws -> RenderedSpeech {
        try reloadLexiconIfChanged()
        let start = CFAbsoluteTimeGetCurrent()
        let written = String(request.text.prefix(Self.characterLimit))
        let spoken = normalizer.normalize(written)
        guard spoken.contains(where: \.isLetter) else { throw SpeechError.nothingToSay }

        var pieces: [[Float]] = []
        var phonemes: [String] = []
        var buckets: [Int] = []
        var pending = try segments(spoken, speed: request.speed)
        // A first segment that may overrun the smallest bucket starts loading the larger one now.
        if let first = pending.first { pipeline.anticipate(frames: Int(estimatedFrames(first, speed: request.speed))) }
        var textSeconds = CFAbsoluteTimeGetCurrent() - start
        var modelSeconds = 0.0
        var finishingSeconds = 0.0
        var stages = SynthesisPipeline.Timings()
        while !pending.isEmpty {
            let segment = pending.removeFirst()
            var mark = CFAbsoluteTimeGetCurrent()
            func lap() -> Double {
                let now = CFAbsoluteTimeGetCurrent()
                defer { mark = now }
                return now - mark
            }
            let sounds = (try? phonemizer.phonemes(for: segment)) ?? ""
            let tokens = phonemizer.tokens(for: sounds)
            textSeconds += lap()
            guard !tokens.isEmpty else { continue }
            do {
                let output = try pipeline.synthesize(
                    tokens: [0] + tokens + [0],
                    style: try voices.style(voice: request.voice, phonemeCount: tokens.count),
                    speed: request.speed)
                modelSeconds += lap()
                stages.add(output.timings)
                pieces.append(AudioFinisher.fade(AudioFinisher.trimSilence(output.audio)))
                finishingSeconds += lap()
                phonemes.append(sounds)
                buckets.append(output.bucketSeconds)
            } catch SpeechError.utteranceTooLong {
                // A piece that cannot be split any further is dropped; the rest is still said.
                let halves = Self.halve(segment)
                if halves.count == 2 { pending.insert(contentsOf: halves, at: 0) }
            }
        }
        guard !pieces.isEmpty else { throw SpeechError.nothingToSay }

        let finishingStart = CFAbsoluteTimeGetCurrent()
        var speech: [Float] = []
        for (index, piece) in pieces.enumerated() {
            if index > 0 { speech += AudioFinisher.silence(milliseconds: 110) }
            speech += piece
        }
        var samples = request.chime ? AudioFinisher.chime(request.priority) : []
        samples += AudioFinisher.normalizeLoudness(speech)
        samples += AudioFinisher.silence(milliseconds: 60)
        finishingSeconds += CFAbsoluteTimeGetCurrent() - finishingStart
        return RenderedSpeech(
            samples: samples, spokenText: spoken, phonemes: phonemes.joined(separator: " | "),
            segments: pieces.count, bucketSeconds: buckets,
            synthesisSeconds: CFAbsoluteTimeGetCurrent() - start, textSeconds: textSeconds,
            modelSeconds: modelSeconds, finishingSeconds: finishingSeconds, stages: stages.summary)
    }

    /// Native vocoder output without finishing, with the inputs the FP32 reference needs.
    /// The text must fit one model bucket.
    public func capture(text: String, voice: String, speed: Float) throws -> ReferenceCapture {
        let sounds = try phonemizer.phonemes(for: normalizer.normalize(text))
        let tokens = phonemizer.tokens(for: sounds)
        let framed = [0] + tokens + [0]
        let style = try voices.style(voice: voice, phonemeCount: tokens.count)
        let output = try pipeline.synthesize(tokens: framed, style: style, speed: speed)
        let samples = output.frames * SynthesisPipeline.samplesPerFrame
        let harmonicFrames = output.harmonicSource.count / 22
        let validFrames = output.frames * 120 + 1
        var harmonic: [Float] = []
        for channel in 0..<22 {
            let base = channel * harmonicFrames
            harmonic += output.harmonicSource[base..<(base + validFrames)]
        }
        let noiseLength = output.noise.count / 9
        var noise: [Float] = []
        for channel in 0..<9 {
            let base = channel * noiseLength
            noise += output.noise[base..<(base + samples)]
        }
        return ReferenceCapture(
            tokens: framed, style: style, speed: speed, modelDurations: output.modelDurations,
            durations: output.durations, frames: output.frames,
            harmonicSource: harmonic, noise: noise, audio: output.audio)
    }

    // MARK: - Segmentation

    /// Packs whole sentences into segments that fit one model call; longer sentences are halved.
    private func segments(_ text: String, speed: Float) throws -> [String] {
        var sentences: [String] = []
        var current = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            current.append(character)
            if ".!?".contains(character), index + 1 >= characters.count || characters[index + 1] == " " {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            sentences.append(current.trimmingCharacters(in: .whitespaces))
        }
        var result: [String] = []
        for sentence in sentences where !sentence.isEmpty {
            if let last = result.last, fits(last + " " + sentence, speed: speed) {
                result[result.count - 1] = last + " " + sentence
            } else {
                result.append(sentence)
            }
        }
        var index = 0
        while index < result.count {
            if !fits(result[index], speed: speed) {
                let halves = Self.halve(result[index])
                if halves.count == 2 {
                    result.replaceSubrange(index...index, with: halves)
                    continue
                }
            }
            index += 1
        }
        return result
    }

    /// A cheap estimate from the written length; the pipeline still enforces the real limit.
    private func fits(_ text: String, speed: Float) -> Bool {
        text.count <= 105 && estimatedFrames(text, speed: speed) <= Float(SynthesisPipeline.maximumFrames)
    }

    private func estimatedFrames(_ text: String, speed: Float) -> Float {
        Float(text.count) * 2.7 / speed
    }

    /// Splits at the clause break nearest the middle, else the space nearest the middle.
    private static func halve(_ text: String) -> [String] {
        let characters = Array(text)
        let middle = characters.count / 2
        let spaces = characters.indices.filter { characters[$0] == " " && $0 > 0 }
        let clauses = spaces.filter { ",;:".contains(characters[$0 - 1]) }
        let useful = clauses.filter { abs($0 - middle) < characters.count / 3 }
        guard let cut = (useful.isEmpty ? spaces : useful).min(by: { abs($0 - middle) < abs($1 - middle) })
        else { return [text] }
        return [String(characters[..<cut]), String(characters[(cut + 1)...])]
    }
}

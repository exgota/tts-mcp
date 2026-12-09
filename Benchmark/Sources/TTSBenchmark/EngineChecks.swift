import Darwin
import Foundation
import SpeechEngine

/// Checks that load the installed models in this process.
enum EngineChecks {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// The installed models, or the folder named by `TTS_MCP_MODEL_DIRECTORY` (to try packages
    /// without touching the installation).
    static var modelDirectory: URL {
        ProcessInfo.processInfo.environment["TTS_MCP_MODEL_DIRECTORY"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".local/share/tts-mcp/models")
    }

    /// The installed lexicon, or the one named by `TTS_BENCHMARK_LEXICON`, such as the
    /// repository's Resources/lexicon.json.
    static var lexiconURL: URL {
        ProcessInfo.processInfo.environment["TTS_BENCHMARK_LEXICON"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".config/tts-mcp/lexicon.json")
    }

    static func synthesizer() throws -> SpeechSynthesizer {
        try SpeechSynthesizer(modelDirectory: modelDirectory, lexiconURL: lexiconURL)
    }

    static func decibels(_ amplitude: Float) -> Float { 20 * log10(max(amplitude, 1e-9)) }

    /// Writes `<directory>/<id>.wav` for each prompt and checks the float samples before they
    /// are quantized: no NaN or infinity, nothing at full scale, edges that start and end at zero.
    static func render(prompts: [Prompt], directory: URL, voice: String?, speed: Float?, chime: Bool) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let synthesizer = try synthesizer()
        var invalid = 0, clipped = 0, clicks = 0
        var peaks: [Float] = [], levels: [Float] = []
        for prompt in prompts {
            let rendered = try synthesizer.render(
                SpeechRequest(text: prompt.text, voice: voice, speed: speed, chime: chime))
            let samples = rendered.samples
            invalid += samples.count { !$0.isFinite }
            clipped += samples.count { abs($0) >= 0.999 }
            if abs(samples.first ?? 0) > 0.002 || abs(samples.last ?? 0) > 0.002 { clicks += 1 }
            peaks.append(samples.map(abs).max() ?? 0)
            let voiced = samples.filter { abs($0) > 0.01 }
            levels.append((voiced.reduce(0) { $0 + $1 * $1 } / Float(max(voiced.count, 1))).squareRoot())
            try WaveFile.write(samples, to: directory.appendingPathComponent("\(prompt.id).wav"))
        }
        print(String(
            format: "signal: %d files, %d non-finite samples, %d clipped samples, %d files with an edge click",
            prompts.count, invalid, clipped, clicks))
        print(String(
            format: "signal: peak %.1f to %.1f dBFS, speech level %.1f to %.1f dBFS",
            decibels(peaks.min() ?? 0), decibels(peaks.max() ?? 0),
            decibels(levels.min() ?? 0), decibels(levels.max() ?? 0)))
    }

    /// Shows what the normalizer and phonemizer make of a text, for tuning the lexicon.
    static func phonemes(_ texts: [String]) throws {
        let synthesizer = try synthesizer()
        for text in texts {
            let rendered = try synthesizer.render(SpeechRequest(text: text, chime: false))
            print("\(text)\n  said:     \(rendered.spokenText)\n  phonemes: \(rendered.phonemes)")
        }
    }

    static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)]
    }

    static let typicalAlerts = [
        "Pull request twelve is ready for your review.",
        "The build passed and all forty tests are green.",
        "Deploy finished. Staging is live and healthy.",
        "I need your approval before I run the migration.",
    ]

    static func latency(runs: Int) throws {
        let synthesizer = try synthesizer()
        try synthesizer.warmUp()
        var everything: [Double] = []
        for text in typicalAlerts {
            let request = SpeechRequest(text: text)
            _ = try synthesizer.render(request)
            var total: [Double] = [], text_: [Double] = [], model: [Double] = [], finishing: [Double] = []
            var last: RenderedSpeech?
            for _ in 0..<runs {
                let rendered = try synthesizer.render(request)
                total.append(rendered.synthesisSeconds * 1000)
                text_.append(rendered.textSeconds * 1000)
                model.append(rendered.modelSeconds * 1000)
                finishing.append(rendered.finishingSeconds * 1000)
                last = rendered
                // Alerts arrive apart, not back to back.
                Thread.sleep(forTimeInterval: 0.2)
            }
            everything += total
            print(String(
                format: "%.2f s audio, bucket %@: p50 %.1f ms, p95 %.1f ms (text %.1f, model %.1f, finishing %.1f)",
                last!.audioSeconds, "\(last!.bucketSeconds)", percentile(total, 0.5), percentile(total, 0.95),
                percentile(text_, 0.5), percentile(model, 0.5), percentile(finishing, 0.5)))
        }
        print(String(
            format: "all %d warm runs: p50 %.1f ms, p95 %.1f ms, max %.1f ms", everything.count,
            percentile(everything, 0.5), percentile(everything, 0.95), everything.max() ?? 0))
        // Not part of the gate: a long alert, which uses the larger bucket.
        let long = SpeechRequest(
            text: "The nightly benchmark finished. Two of the thirty checks failed, so please take a look when you can.")
        var times: [Double] = []
        var last: RenderedSpeech?
        _ = try synthesizer.render(long)  // Loads the larger bucket, which is not what is timed here.
        for _ in 0..<runs {
            let rendered = try synthesizer.render(long)
            times.append(rendered.synthesisSeconds * 1000)
            last = rendered
            Thread.sleep(forTimeInterval: 0.2)
        }
        print(String(
            format: "long alert, %.2f s audio, buckets %@: p50 %.1f ms, p95 %.1f ms (%@)", last!.audioSeconds,
            "\(last!.bucketSeconds)", percentile(times, 0.5), percentile(times, 0.95), last!.stages))
    }

    /// Dumps what `compare_with_reference.py` needs to reproduce each native vocoder call in FP32.
    static func capture(prompts: [Prompt], directory: URL, limit: Int) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let synthesizer = try synthesizer()
        var written = 0
        for prompt in prompts where written < limit {
            let capture: ReferenceCapture
            do {
                capture = try synthesizer.capture(
                    text: prompt.text, voice: SpeechSynthesizer.defaultVoice, speed: SpeechSynthesizer.defaultSpeed)
            } catch {
                continue  // Longer than one bucket.
            }
            struct Header: Codable {
                let tokens: [Int32]
                let style: [Float]
                let speed: Float
                let modelDurations: [Int]
                let durations: [Int]
                let frames: Int
            }
            try JSONEncoder().encode(Header(
                tokens: capture.tokens, style: capture.style, speed: capture.speed,
                modelDurations: capture.modelDurations, durations: capture.durations, frames: capture.frames))
                .write(to: directory.appendingPathComponent("\(prompt.id).json"))
            for (suffix, values) in [
                ("harmonic", capture.harmonicSource), ("noise", capture.noise), ("audio", capture.audio),
            ] {
                try values.withUnsafeBytes { Data($0) }
                    .write(to: directory.appendingPathComponent("\(prompt.id).\(suffix).f32"))
            }
            written += 1
        }
        print("captured \(written) utterances in \(directory.path)")
    }

    // MARK: - Memory

    /// `phys_footprint` in megabytes, the number Activity Monitor shows and the daemon reports.
    static func footprintMegabytes() -> Double {
        var information = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &information) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(information.phys_footprint) / 1_048_576 : .nan
    }

    static let longAlert = SpeechRequest(
        text: "The nightly benchmark finished. Two of the thirty checks failed, so please take a look when you can.")

    /// Footprint after each step of a daemon's life, and what the larger bucket costs to bring back.
    /// `idleSeconds` must exceed the pipeline's unload timeout to see the unload.
    static func residency(idleSeconds: Double) throws {
        func report(_ label: String) {
            print(String(format: "%-34@ %6.1f MB", label as NSString, footprintMegabytes()))
        }
        func timed(_ request: SpeechRequest, _ synthesizer: SpeechSynthesizer) throws -> (Double, RenderedSpeech) {
            let began = CFAbsoluteTimeGetCurrent()
            let rendered = try synthesizer.render(request)
            return ((CFAbsoluteTimeGetCurrent() - began) * 1000, rendered)
        }
        report("process start")
        let synthesizer = try synthesizer()
        report("models loaded")
        try synthesizer.warmUp()
        report("after warm-up")
        Thread.sleep(forTimeInterval: 3)
        report("resting, 3 s after warm-up")
        let short = SpeechRequest(text: typicalAlerts[0])
        var (milliseconds, _) = try timed(short, synthesizer)
        print(String(format: "first short alert after warm-up: %.1f ms", milliseconds))
        report("after a short alert")
        var rendered: RenderedSpeech
        (milliseconds, rendered) = try timed(longAlert, synthesizer)
        print(String(format: "first long alert: %.1f ms (buckets %@)", milliseconds, "\(rendered.bucketSeconds)"))
        report("after the first long alert")
        (milliseconds, rendered) = try timed(longAlert, synthesizer)
        print(String(format: "second long alert: %.1f ms", milliseconds))
        report("after the second long alert")
        print(String(format: "idle %.0f s", idleSeconds))
        Thread.sleep(forTimeInterval: idleSeconds)
        report("resting after idle")
        (milliseconds, _) = try timed(short, synthesizer)
        print(String(format: "short alert after idle: %.1f ms", milliseconds))
        (milliseconds, rendered) = try timed(longAlert, synthesizer)
        print(String(format: "long alert after idle: %.1f ms (buckets %@)", milliseconds, "\(rendered.bucketSeconds)"))
        report("after the long alert, post idle")
    }

    /// Synthesis time of a typical alert after each quiet spell, grouped by length of the spell.
    /// A gap of 0 is back to back. Shows what the Neural Engine wake-up pass buys, and what skipping
    /// it after short gaps costs.
    static func afterIdle(gaps: [Double], rounds: Int = 8) throws {
        let synthesizer = try synthesizer()
        try synthesizer.warmUp()
        var byGap: [Double: [Double]] = [:]
        for round in 0..<rounds {
            for gap in gaps {
                Thread.sleep(forTimeInterval: gap)
                let request = SpeechRequest(text: typicalAlerts[round % typicalAlerts.count])
                let rendered = try synthesizer.render(request)
                byGap[gap, default: []].append(rendered.synthesisSeconds * 1000)
            }
        }
        for gap in gaps.sorted() {
            let values = byGap[gap] ?? []
            print(String(
                format: "after %5.1f s idle: p50 %.1f ms, p95 %.1f ms, max %.1f ms (%d alerts)", gap,
                percentile(values, 0.5), percentile(values, 0.95), values.max() ?? 0, values.count))
        }
    }

    /// Loads and unloads of the larger bucket under an unload timeout so short that it fires between
    /// alerts, with alerts at random spacing around it. Each must match the render made with the
    /// model resident, bit for bit.
    static func churn(rounds: Int) throws {
        let synthesizer = try SpeechSynthesizer(
            modelDirectory: modelDirectory,
            lexiconURL: lexiconURL,
            largeBucketIdleSeconds: 0.4)
        try synthesizer.warmUp()
        let texts = typicalAlerts + [
            longAlert.text,
            "I merged the pull request and deployed it. The smoke tests are passing, but the cache warmed slowly.",
        ]
        var reference: [String: [Float]] = [:]
        for text in texts {
            reference[text] = try synthesizer.render(SpeechRequest(text: text, chime: false)).samples
        }
        var different = 0
        var longAlerts = 0
        for _ in 0..<rounds {
            let text = texts.randomElement()!
            Thread.sleep(forTimeInterval: Double.random(in: 0...0.9))
            let rendered = try synthesizer.render(SpeechRequest(text: text, chime: false))
            if rendered.samples != reference[text] { different += 1 }
            if rendered.bucketSeconds.contains(7) { longAlerts += 1 }
        }
        print("churn: \(rounds) renders (\(longAlerts) in the larger bucket), \(different) differ from the resident render")
    }
}

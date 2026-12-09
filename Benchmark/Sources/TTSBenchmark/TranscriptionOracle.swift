import CoreML
import FluidAudio
import Foundation

/// Parakeet Ultra through FluidAudio. The first run downloads the models into FluidAudio's own
/// cache (~/Library/Application Support/FluidAudio/Models); later runs reuse them. Point
/// TTS_BENCHMARK_ASR_MODELS at a directory that already holds them to skip the download.
actor TranscriptionOracle {
    private let manager: AsrManager

    static func modelDirectory() async throws -> URL {
        if let override = ProcessInfo.processInfo.environment["TTS_BENCHMARK_ASR_MODELS"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return try await AsrModels.download(version: .ultra)
    }

    init(modelDirectory: URL) throws {
        let version = AsrModelVersion.ultra
        let vocabularyURL = modelDirectory.appendingPathComponent("parakeet_vocab.json")
        let raw = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: vocabularyURL))
        var vocabulary: [Int: String] = [:]
        for (key, piece) in raw {
            if let identifier = Int(key) { vocabulary[identifier] = piece }
        }
        func load(_ name: String, _ units: MLComputeUnits) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            return try MLModel(
                contentsOf: modelDirectory.appendingPathComponent("\(name).mlmodelc"),
                configuration: configuration)
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let models = try AsrModels(
            encoder: load("Encoder", .cpuAndNeuralEngine),
            preprocessor: load("Preprocessor", .cpuOnly),
            decoder: load("Decoder", .cpuOnly),
            joint: load("JointDecisionv3", .cpuOnly),
            configuration: configuration, vocabulary: vocabulary, version: version)
        manager = AsrManager(models: models)
    }

    /// Transcribes any audio file; resampling to 16 kHz mono happens here.
    func transcribe(_ url: URL) async throws -> String {
        var samples = try AudioConverter().resampleAudioFile(url)
        // A quarter second of leading and trailing silence around each clip.
        samples = [Float](repeating: 0, count: 4000) + samples + [Float](repeating: 0, count: 4000)
        if samples.count < 24000 {
            samples += [Float](repeating: 0, count: 24000 - samples.count)
        }
        var state = try TdtDecoderState()
        let result = try await manager.transcribe(samples, decoderState: &state)
        return result.text.replacingOccurrences(of: "<unk>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

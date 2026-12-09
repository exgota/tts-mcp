import Foundation

/// Kokoro voice packs: 510 style rows of 256 floats, selected by phoneme count.
///
/// A voice is a name (`af_heart`) or a weighted blend of names (`af_heart:0.6+af_bella:0.4`).
struct VoiceLibrary {
    private let directory: URL
    private var packs: [String: [Float]] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    var names: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }.sorted()
    }

    private mutating func pack(_ name: String) throws -> [Float] {
        if let cached = packs[name] { return cached }
        guard names.contains(name),
              let data = try? Data(contentsOf: directory.appendingPathComponent("\(name).bin")),
              data.count == 510 * 256 * 4 else { throw SpeechError.unknownVoice(name) }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        packs[name] = values
        return values
    }

    mutating func style(voice: String, phonemeCount: Int) throws -> [Float] {
        let row = max(0, min(509, phonemeCount - 1))
        var result = [Float](repeating: 0, count: 256)
        var total: Float = 0
        for component in voice.split(separator: "+") {
            let fields = component.split(separator: ":")
            guard let name = fields.first else { continue }
            let weight = fields.count > 1 ? Float(fields[1]) ?? 0 : 1
            guard weight > 0 else { throw SpeechError.unknownVoice(voice) }
            let values = try pack(name.trimmingCharacters(in: .whitespaces))
            for index in 0..<256 { result[index] += weight * values[row * 256 + index] }
            total += weight
        }
        guard total > 0 else { throw SpeechError.unknownVoice(voice) }
        return result.map { $0 / total }
    }
}

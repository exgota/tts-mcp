import Foundation

/// 16-bit mono PCM.
public enum WaveFile {
    public static func data(_ samples: [Float], sampleRate: Int = SpeechSynthesizer.sampleRate) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func append(_ text: String) { data.append(contentsOf: text.utf8) }
        func append32(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) }
        }
        func append16(_ value: Int) {
            withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) }
        }
        append("RIFF")
        append32(36 + samples.count * 2)
        append("WAVEfmt ")
        append32(16)
        append16(1)  // PCM
        append16(1)  // mono
        append32(sampleRate)
        append32(sampleRate * 2)
        append16(2)
        append16(16)
        append("data")
        append32(samples.count * 2)
        let pcm = samples.map { Int16((max(-1, min(1, $0)) * 32767).rounded()).littleEndian }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    public static func write(_ samples: [Float], to url: URL) throws {
        try data(samples).write(to: url, options: .atomic)
    }
}

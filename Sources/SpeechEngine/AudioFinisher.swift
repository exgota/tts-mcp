import Accelerate
import Foundation

public enum AlertPriority: String, Codable, Sendable {
    case normal
    case urgent
}

/// Headphone finishing for raw vocoder output: silence trim, consistent loudness under a peak
/// ceiling, click-free edges and a short chime that also wakes sleeping Bluetooth and USB DACs.
enum AudioFinisher {
    static let sampleRate = SynthesisPipeline.sampleRate
    static let peakCeiling: Float = 0.841  // -1.5 dBFS
    static let speechTargetRMS: Float = 0.126  // -18 dBFS over voiced windows

    static func trimSilence(_ samples: [Float], keepMilliseconds: Int = 40) -> [Float] {
        let window = sampleRate / 100
        let threshold: Float = 0.004  // -48 dBFS
        func loud(_ start: Int) -> Bool {
            let end = min(samples.count, start + window)
            var value: Float = 0
            samples.withUnsafeBufferPointer {
                vDSP_rmsqv($0.baseAddress! + start, 1, &value, vDSP_Length(end - start))
            }
            return value > threshold
        }
        let starts = Array(stride(from: 0, to: samples.count, by: window))
        guard let first = starts.first(where: loud), let last = starts.last(where: loud) else { return samples }
        let keep = sampleRate * keepMilliseconds / 1000
        return Array(samples[max(0, first - keep)..<min(samples.count, last + window + keep)])
    }

    static func normalizeLoudness(_ samples: [Float]) -> [Float] {
        let window = sampleRate / 50
        var energies: [Float] = []
        for start in stride(from: 0, to: samples.count - window, by: window) {
            var value: Float = 0
            samples.withUnsafeBufferPointer {
                vDSP_measqv($0.baseAddress! + start, 1, &value, vDSP_Length(window))
            }
            energies.append(value)
        }
        // Gate out pauses so a long comma does not make the words louder.
        let gate = (energies.max() ?? 0) * 0.01
        let voiced = energies.filter { $0 > gate }
        guard !voiced.isEmpty else { return samples }
        let level = (voiced.reduce(0, +) / Float(voiced.count)).squareRoot()
        guard level > 0 else { return samples }
        var gain = min(speechTargetRMS / level, 8)
        var scaled = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &gain, &scaled, 1, vDSP_Length(samples.count))
        return limit(scaled)
    }

    /// Look-ahead peak limiter: gain falls ahead of a peak over 4 ms and recovers over 60 ms.
    static func limit(_ samples: [Float]) -> [Float] {
        var gains = samples.map { abs($0) > peakCeiling ? peakCeiling / abs($0) : 1 }
        let attack = Float(1) / Float(sampleRate * 4 / 1000)
        let release = Float(1) / Float(sampleRate * 60 / 1000)
        guard gains.count > 1 else { return zip(samples, gains).map(*) }
        for index in stride(from: gains.count - 2, through: 0, by: -1) {
            gains[index] = min(gains[index], gains[index + 1] + attack)
        }
        for index in 1..<gains.count {
            gains[index] = min(gains[index], gains[index - 1] + release)
        }
        return zip(samples, gains).map(*)
    }

    static func fade(_ samples: [Float], milliseconds: Int = 6) -> [Float] {
        var result = samples
        let count = min(sampleRate * milliseconds / 1000, result.count / 2)
        guard count > 0 else { return result }
        for index in 0..<count {
            let gain = 0.5 - 0.5 * cos(Float.pi * Float(index) / Float(count))
            result[index] *= gain
            result[result.count - 1 - index] *= gain
        }
        return result
    }

    /// Normal: one soft rising pair. Urgent: a higher, quicker triple.
    static func chime(_ priority: AlertPriority) -> [Float] {
        let notes: [(frequency: Float, milliseconds: Int)] =
            priority == .urgent
            ? [(1319, 55), (1319, 55), (1760, 90)]
            : [(784, 60), (1047, 110)]
        var output: [Float] = []
        for note in notes {
            let count = sampleRate * note.milliseconds / 1000
            let tone = (0..<count).map { index -> Float in
                let time = Float(index) / Float(sampleRate)
                let envelope = min(1, time / 0.006) * exp(-time * 28)
                return 0.22 * envelope * sin(2 * Float.pi * note.frequency * time)
            }
            output += fade(tone, milliseconds: 4)
        }
        return output + silence(milliseconds: 70)
    }

    static func silence(milliseconds: Int) -> [Float] {
        [Float](repeating: 0, count: sampleRate * milliseconds / 1000)
    }
}

import Accelerate
import CoreML
import Foundation

enum SpeechError: Error, LocalizedError {
    case model(String)
    case utteranceTooLong
    case unknownVoice(String)
    case nothingToSay
    case audio(String)

    var errorDescription: String? {
        switch self {
        case .model(let message): return "model error: \(message)"
        case .utteranceTooLong: return "utterance does not fit the largest model bucket"
        case .unknownVoice(let name): return "unknown voice '\(name)'"
        case .nothingToSay: return "text has nothing pronounceable"
        case .audio(let message): return "audio error: \(message)"
        }
    }
}

/// Zero-filled float32 array.
func makeArray(_ shape: [Int]) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
    array.dataPointer.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: array.count)
    return array
}

func makeArray(_ shape: [Int], values: [Float]) throws -> MLMultiArray {
    let array = try makeArray(shape)
    values.withUnsafeBufferPointer {
        array.dataPointer.assumingMemoryBound(to: Float.self)
            .update(from: $0.baseAddress!, count: min($0.count, array.count))
    }
    return array
}

/// A Core ML output as logical row-major floats. Neural Engine outputs are fp16 with padded
/// outer strides, so the innermost axis is converted one contiguous run at a time.
func floatValues(_ array: MLMultiArray) -> [Float] {
    let shape = array.shape.map(\.intValue)
    let strides = array.strides.map(\.intValue)
    let run = shape.last ?? 0
    var output = [Float](repeating: 0, count: array.count)
    guard run > 0 else { return output }
    let runs = array.count / run
    output.withUnsafeMutableBufferPointer { destination in
        for index in 0..<runs {
            var remainder = index
            var offset = 0
            for axis in stride(from: shape.count - 2, through: 0, by: -1) {
                offset += (remainder % shape[axis]) * strides[axis]
                remainder /= shape[axis]
            }
            if strides[shape.count - 1] == 1 {
                readRun(array, offset: offset, count: run, into: destination.baseAddress! + index * run)
            } else {
                for element in 0..<run {
                    readRun(array, offset: offset + element * strides[shape.count - 1], count: 1,
                            into: destination.baseAddress! + index * run + element)
                }
            }
        }
    }
    return output
}

func copyInto(array: MLMultiArray, from source: [Float]) {
    source.withUnsafeBufferPointer {
        array.dataPointer.assumingMemoryBound(to: Float.self)
            .update(from: $0.baseAddress!, count: min($0.count, array.count))
    }
}

func makeZeroArray2D(dim: Int) throws -> MLMultiArray {
    try makeArray([1, dim])
}

func inputShapes(from model: MLModel) -> [String: [Int]] {
    var result: [String: [Int]] = [:]
    for (name, feature) in model.modelDescription.inputDescriptionsByName {
        if let constraint = feature.multiArrayConstraint {
            result[name] = constraint.shape.map(\.intValue)
        }
    }
    return result
}

/// Repeats each token's feature vector for its predicted number of frames, producing a
/// (1, channels, capacity) array. `source` holds (tokens, channels) when `tokenMajor`, else
/// (channels, tokens).
func expandToFrames(
    _ source: [Float], durations: [Int], channels: Int, tokenLength: Int, capacity: Int, tokenMajor: Bool
) throws -> MLMultiArray {
    let result = try makeArray([1, channels, capacity])
    let destination = result.dataPointer.assumingMemoryBound(to: Float.self)
    source.withUnsafeBufferPointer { input in
        var frame = 0
        for (token, duration) in durations.enumerated() {
            let count = min(duration, capacity - frame)
            guard count > 0 else { continue }
            for channel in 0..<channels {
                var value = input[tokenMajor ? token * channels + channel : channel * tokenLength + token]
                vDSP_vfill(&value, destination + channel * capacity + frame, 1, vDSP_Length(count))
            }
            frame += count
        }
    }
    return result
}

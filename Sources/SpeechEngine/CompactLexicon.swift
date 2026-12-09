import Foundation

/// A word list kept as sorted UTF-8 in two contiguous blocks and searched by bisection.
///
/// The US pronunciation lexicon has about 188,000 entries and only 4.3 MB of text. A `[String: String]`
/// of it costs far more in memory than this, and a lookup here is a handful of `memcmp` calls. Keys
/// compare by their bytes, which is how the lexicon's ASCII keys compare anyway.
struct CompactLexicon {
    private let keyBytes: [UInt8]
    /// End offset of each key in `keyBytes`; a key starts where the one before it ends.
    private let keyEnds: [UInt32]
    private let valueBytes: [UInt8]
    private let valueEnds: [UInt32]

    init(_ entries: [String: String]) {
        let sorted = entries.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
        var keyBytes: [UInt8] = []
        var valueBytes: [UInt8] = []
        var keyEnds: [UInt32] = []
        var valueEnds: [UInt32] = []
        keyEnds.reserveCapacity(sorted.count)
        valueEnds.reserveCapacity(sorted.count)
        for (key, value) in sorted {
            keyBytes.append(contentsOf: key.utf8)
            valueBytes.append(contentsOf: value.utf8)
            keyEnds.append(UInt32(keyBytes.count))
            valueEnds.append(UInt32(valueBytes.count))
        }
        self.keyBytes = keyBytes
        self.keyEnds = keyEnds
        self.valueBytes = valueBytes
        self.valueEnds = valueEnds
    }

    subscript(word: String) -> String? {
        var needle = word
        return needle.withUTF8 { query -> String? in
            guard query.count > 0 else { return nil }
            return keyBytes.withUnsafeBufferPointer { keys -> String? in
                var low = 0
                var high = keyEnds.count
                while low < high {
                    let middle = (low + high) / 2
                    let start = middle == 0 ? 0 : Int(keyEnds[middle - 1])
                    let length = Int(keyEnds[middle]) - start
                    var order = memcmp(keys.baseAddress! + start, query.baseAddress!, min(length, query.count))
                    if order == 0 { order = Int32(clamping: length - query.count) }
                    if order == 0 {
                        let valueStart = middle == 0 ? 0 : Int(valueEnds[middle - 1])
                        return String(decoding: valueBytes[valueStart..<Int(valueEnds[middle])], as: UTF8.self)
                    }
                    if order < 0 { low = middle + 1 } else { high = middle }
                }
                return nil
            }
        }
    }
}

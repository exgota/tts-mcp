import Foundation

/// Words to Kokoro's phoneme alphabet: user lexicon, then the Misaki US lexicon, then a small
/// Core ML grapheme-to-phoneme model for words neither knows.
final class Phonemizer {
    private var english: EnglishPhonemizer
    private let fallback: G2PModel
    private var fallbackCache: [String: [String]] = [:]
    let vocabulary: [String: Int32]

    init(modelDirectory: URL, customPhonemes: [String: String]) throws {
        struct Vocabulary: Decodable { let vocab: [String: Int32] }
        struct Lexicon: Decodable {
            let lower: [String: [String]]
            let caseSensitive: [String: [String]]
        }
        vocabulary = try JSONDecoder().decode(
            Vocabulary.self,
            from: Data(contentsOf: modelDirectory.appendingPathComponent("kokoro-vocab.json"))).vocab
        let lexicon = try JSONDecoder().decode(
            Lexicon.self,
            from: Data(contentsOf: modelDirectory.appendingPathComponent("g2p/us_lexicon_cache.json")))
        let allowed = Set(vocabulary.keys)
        func join(_ entries: [String: [String]]) -> [String: String] {
            entries.mapValues { $0.filter(allowed.contains).joined() }
        }
        let punctuation = Set(
            vocabulary.keys.compactMap(\.first).filter { !$0.isLetter && !$0.isNumber && !$0.isWhitespace })
        english = EnglishPhonemizer(
            wordToPhonemes: CompactLexicon(join(lexicon.lower)),
            caseSensitiveWordToPhonemes: CompactLexicon(join(lexicon.caseSensitive)),
            allowedPunctuation: punctuation)
        english.customLexicon = customPhonemes
        fallback = try G2PModel(directory: modelDirectory.appendingPathComponent("g2p"))
    }

    /// Anything the model cannot pronounce is left out; one bad token never silences an alert.
    func phonemes(for text: String) throws -> String {
        try english.phonemize(text) { word in
            if let cached = fallbackCache[word] { return cached }
            // Longer than this is a key or a blob, not a word anyone wants to hear.
            guard word.count <= 40, let result = try? fallback.phonemize(word: word) else { return nil }
            fallbackCache[word] = result
            return result
        }
    }

    func tokens(for phonemes: String) -> [Int32] {
        phonemes.unicodeScalars.compactMap { vocabulary[String($0)] }
    }
}

struct KokoroG2PError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

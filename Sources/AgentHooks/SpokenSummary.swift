import Foundation

/// A spoken line from an agent's final message without a model: its opening sentence, cleaned of
/// markdown, links and asides. Agents put the outcome first, so the opening is the summary.
public enum SpokenSummary {
    /// Longer openings are cut at a clause boundary, or at this many words.
    public static let wordLimit = 20

    public static func opening(of message: String) -> String {
        let blocks = textBlocks(message)
        guard let first = blocks.first else { return "" }
        let sentences = splitSentences(first.text)
        var line = sentences.first ?? first.text
        // A terse opening ("All done.") is completed by the sentence after it, when that is prose.
        if words(line).count < 4 {
            if sentences.count > 1 {
                line += " " + sentences[1]
            } else if blocks.count > 1, blocks[1].isProse, let next = splitSentences(blocks[1].text).first {
                line += " " + next
            }
        }
        return finished(limited(line))
    }

    /// The message ends, or opens, by asking the person something.
    public static func asksQuestion(_ message: String) -> Bool {
        let blocks = textBlocks(message)
        return [blocks.first, blocks.last].contains { block in
            guard let block else { return false }
            return splitSentences(block.text).contains { $0.hasSuffix("?") }
        }
    }

    // MARK: - Blocks

    struct Block {
        var text: String
        /// A paragraph rather than a list item.
        var isProse: Bool
    }

    /// Paragraphs and list items in order, without code, headings, tables, images or rules.
    static func textBlocks(_ message: String) -> [Block] {
        let source = replace(message, #"```[\s\S]*?(```|$)"#, with: "\n")
        var blocks: [Block] = []
        var paragraph: [String] = []
        func flush() {
            let text = clean(paragraph.joined(separator: " "))
            if !text.isEmpty { blocks.append(Block(text: text, isProse: true)) }
            paragraph = []
        }
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("|") || line.hasPrefix("<")
                || line.allSatisfy({ "-*_=".contains($0) }) {
                flush()
                continue
            }
            if let item = firstMatch(line, #"^(?:[-*•+]|\d+[.)])\s+(.*)$"#) {
                flush()
                let text = clean(item)
                if !text.isEmpty { blocks.append(Block(text: text, isProse: false)) }
                continue
            }
            paragraph.append(line.hasPrefix(">") ? String(line.drop { $0 == ">" || $0 == " " }) : line)
        }
        flush()
        return blocks
    }

    static func clean(_ text: String) -> String {
        var text = replace(text, #"!\[[^\]]*\]\([^)]*\)"#, with: "")
        text = replace(text, #"\[([^\]]+)\]\([^)]*\)"#, with: "$1")
        text = replace(text, #"<?\b(?:https?|t3-thread)://\S+"#, with: "")
        // Addresses and angle-bracketed identities read as a string of dots.
        text = replace(text, #"\s*<[^<>]*>"#, with: "")
        text = replace(text, #"\s*\S+@\S+\.\w+"#, with: "")
        // Asides in parentheses are for reading, not for hearing.
        text = replace(text, #"\s*\([^()]*\)"#, with: "")
        text = replace(text, #"\*\*|__|~~|`"#, with: "")
        text = replace(text, #"(?<![\w*])\*([^*]+)\*(?![\w*])"#, with: "$1")
        text = replace(text, #"\s+"#, with: " ")
        text = replace(text, #"\s+([.,;:!?])"#, with: "$1")
        // A line that ended on a colon before a link or list reads as a full stop.
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix(":") { text = String(text.dropLast()) + "." }
        return text
    }

    // MARK: - Sentences and words

    private static let abbreviations: Set<String> = ["e.g", "i.e", "etc", "vs", "approx", "cf", "mr", "mrs", "ms", "dr"]

    static func splitSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            current.append(character)
            guard ".!?".contains(character) else { continue }
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            guard next == nil || next!.isWhitespace else { continue }
            if character == "." {
                let word = current.dropLast().split(separator: " ").last.map { $0.lowercased() } ?? ""
                if abbreviations.contains(word) { continue }
            }
            let sentence = current.trimmingCharacters(in: .whitespaces)
            if !sentence.isEmpty { sentences.append(sentence) }
            current = ""
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { sentences.append(rest) }
        return sentences
    }

    static func words(_ text: String) -> [Substring] {
        text.split(whereSeparator: \.isWhitespace)
    }

    /// Cut at the last clause boundary within the limit that keeps at least five words.
    static func limited(_ line: String) -> String {
        let words = words(line)
        guard words.count > wordLimit else { return line }
        let boundary = (4..<wordLimit).last { index in
            words[index].last.map { ",;:".contains($0) } == true
                || (index + 1 < words.count && ["—", "–", "-"].contains(words[index + 1]))
        }
        return words.prefix((boundary ?? wordLimit - 1) + 1).joined(separator: " ")
    }

    static func finished(_ line: String) -> String {
        var line = line.trimmingCharacters(in: .whitespaces)
        while let last = line.last, ",;:—–-".contains(last) { line.removeLast() }
        line = line.trimmingCharacters(in: .whitespaces)
        guard let last = line.last else { return "" }
        return ".!?".contains(last) ? line : line + "."
    }

    // MARK: - Regular expressions

    static func replace(_ text: String, _ pattern: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        return expression.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    static func firstMatch(_ text: String, _ pattern: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}

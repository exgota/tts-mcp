import Foundation

/// Checks that a spoken line quotes the agent's message. It shares no code with `SpokenSummary`,
/// which writes the line, and reads the message with its own small scanner.
///
/// The rule: the line is a few stretches of the message, word for word. A stretch may begin
/// anywhere for the first one and only where a sentence begins for the rest, and inside a stretch
/// nothing is passed over except what is not read aloud: an aside in parentheses, code, a link's
/// address, an image or an address. So a line that leaves a word out of the middle of a sentence
/// ("is complete" from "is not complete"), or joins the halves of two sentences, fails.
///
/// What it does not establish: that the sentences are the ones worth saying, that a sentence cut
/// short still means the same, or that the punctuation is the message's ("I merged it." passes
/// against "I merged it?").
public enum QuotationCheck {
    /// The number of stretches of `message` that spell `line`, nil when no such stretches exist.
    public static func stretches(of line: String, in message: String) -> Int? {
        let wanted = tokens(line).map(\.word)
        guard !wanted.isEmpty else { return 0 }
        let source = tokens(message)
        var starts: [String: [Int]] = [:]
        for (index, token) in source.enumerated() { starts[token.word, default: []].append(index) }
        // fewest[position]: the fewest stretches that spell the line from `position` on.
        var fewest = [Int?](repeating: nil, count: wanted.count + 1)
        fewest[wanted.count] = 0
        for position in stride(from: wanted.count - 1, through: 0, by: -1) {
            for start in starts[wanted[position]] ?? [] where position == 0 || source[start].beginsSentence {
                // Every way to go on from here: a word that matches is taken, and an unspoken
                // word may be passed over whether it matches or not.
                var open = [(reached: position, index: start)]
                var seen: Set<[Int]> = []
                while let (reached, index) = open.popLast() {
                    guard reached < wanted.count, index < source.count, seen.insert([reached, index]).inserted else { continue }
                    if source[index].word == wanted[reached] {
                        if let rest = fewest[reached + 1], rest + 1 < fewest[position] ?? .max { fewest[position] = rest + 1 }
                        open.append((reached + 1, index + 1))
                    }
                    if source[index].isUnspoken, reached > position { open.append((reached, index + 1)) }
                }
            }
        }
        return fewest[0]
    }

    public static func holds(for line: String, in message: String) -> Bool {
        stretches(of: line, in: message) != nil
    }

    struct Token: Equatable {
        var word: String
        /// The first word after a full stop, a question or exclamation mark, a colon or a new line.
        var beginsSentence: Bool
        /// Inside parentheses, code, a link's address, an image, a markup tag, or a web or mail
        /// address: text that a spoken line may pass over.
        var isUnspoken: Bool
    }

    /// The words of `text` in order, lowercased, without fenced code. Letters and digits make a
    /// word; an apostrophe or an emphasis mark inside one does not end it, and a minus sign
    /// before a number belongs to it.
    static func tokens(_ text: String) -> [Token] {
        let characters = Array(withoutStruckText(withoutFencedCode(text)))
        let unspoken = unspokenCharacters(characters)
        var tokens: [Token] = []
        var word = ""
        var wordIsUnspoken = false
        var beginsSentence = true
        // A sentence ends at its mark once white space follows, with closing quotes between.
        var markSeen = false
        func endWord() {
            guard !word.isEmpty else { return }
            tokens.append(Token(word: word, beginsSentence: beginsSentence, isUnspoken: wordIsUnspoken))
            word = ""
            // A sentence that opens with code or an aside begins, for speech, at the word after it.
            if !wordIsUnspoken { beginsSentence = false }
        }
        for (index, character) in characters.enumerated() {
            if character.isLetter || character.isNumber {
                if word.isEmpty {
                    wordIsUnspoken = unspoken[index]
                    let negative = character.isNumber && index > 0 && "-−".contains(characters[index - 1])
                        && (index == 1 || characters[index - 2].isWhitespace)
                    if negative { word = "-" }
                }
                word += character.lowercased()
                markSeen = false
            } else if "'’*_~".contains(character), !word.isEmpty {
                continue
            } else {
                endWord()
                if character == "\n" {
                    beginsSentence = true
                    markSeen = false
                } else if ".?!:".contains(character) {
                    markSeen = true
                } else if character.isWhitespace {
                    if markSeen { beginsSentence = true }
                    markSeen = false
                } else if !"\"”’')]*_`".contains(character) {
                    markSeen = false
                }
            }
        }
        endWord()
        return tokens
    }

    /// For each character, whether it stands in text that is not read aloud.
    private static func unspokenCharacters(_ characters: [Character]) -> [Bool] {
        var unspoken = [Bool](repeating: false, count: characters.count)
        func mark(_ range: Range<Int>) { for index in range { unspoken[index] = true } }
        func closing(_ close: Character, after start: Int, within limit: Int = 400) -> Int? {
            let end = min(characters.count, start + 1 + limit)
            return (start + 1..<end).first { characters[$0] == close || characters[$0] == "\n" }
                .flatMap { characters[$0] == close ? $0 : nil }
        }
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "`", let end = closing("`", after: index) {
                mark(index..<end + 1)
                index = end + 1
            } else if character == "(", let end = closing(")", after: index) {
                // The address of a link, or an aside.
                mark(index..<end + 1)
                index = end + 1
            } else if character == "!", index + 1 < characters.count, characters[index + 1] == "[",
                      let end = closing("]", after: index + 1) {
                mark(index..<end + 1)
                index = end + 1
            } else if character == "<", index + 1 < characters.count,
                      characters[index + 1].isLetter || "/!".contains(characters[index + 1]),
                      let end = closing(">", after: index) {
                mark(index..<end + 1)
                index = end + 1
            } else {
                index += 1
            }
        }
        // A web or mail address: the run of characters without white space around "://" or "@".
        var start = 0
        while start < characters.count {
            guard !characters[start].isWhitespace else { start += 1; continue }
            var end = start
            while end < characters.count, !characters[end].isWhitespace { end += 1 }
            let run = characters[start..<end]
            if run.contains("@") || String(run).contains("://") { mark(start..<end) }
            start = end
        }
        return unspoken
    }

    /// Text between two pairs of tildes is what the agent took back, so it is not there to quote.
    static func withoutStruckText(_ text: String) -> String {
        let parts = text.components(separatedBy: "~~")
        guard parts.count > 2 else { return text }
        // The odd parts stand between an opening and a closing pair; a last unclosed pair strikes nothing.
        return parts.enumerated().filter { $0.offset % 2 == 0 || $0.offset == parts.count - 1 }.map(\.element).joined(separator: " ")
    }

    /// A fence is a line that opens with three backticks and does not close them on the same line.
    static func withoutFencedCode(_ text: String) -> String {
        var inside = false
        return text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                let trimmed = line.drop { $0 == " " }
                let fence = trimmed.hasPrefix("```") && !trimmed.dropFirst(3).contains("```")
                if fence { inside.toggle() }
                return !fence && !inside
            }.joined(separator: "\n")
    }
}

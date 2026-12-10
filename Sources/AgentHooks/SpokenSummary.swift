import Foundation

/// A spoken line from an agent's final message without a model: the outcome, then what the message
/// asks of the person, both in the agent's own words and cleaned of markdown, links and asides.
/// Nothing is paraphrased. Leaving words out can still change what a sentence says, so every line
/// is checked against the message by `QuotationCheck` before it is spoken.
public enum SpokenSummary {
    /// A longer outcome is cut at a clause boundary, or at this many words.
    public static let wordLimit = 20
    /// The same for a request, which is spoken whole when it can be.
    public static let requestWordLimit = 24
    /// An outcome and a request that together pass `lineWordLimit` leave the outcome at its first
    /// clause within this many words, when it has one. The request is what the person acts on.
    public static let lineWordLimit = 30
    public static let shortOutcomeWordLimit = 12
    /// And for a line the agent left for the end of the turn.
    public static let noteWordLimit = 40

    /// Spoken for a request too short to mean anything alone ("Waiting on you.").
    public static let requestWithoutWords = "It needs something from you."
    static let asideWordLimit = 3
    /// A sentence with no clause to stop at may run this many words past its limit to its end.
    static let unbrokenSentenceAllowance = 8

    /// The line for a finished turn: the outcome, then the request when the message makes one.
    public static func line(for message: String) -> String {
        var outcome = opening(of: message)
        guard let request = request(in: message) else { return outcome }
        // The outcome may hold the start of the request: a message that opens with its question,
        // or a terse opening completed by the label the request begins with.
        outcome = splitSentences(outcome)
            .filter { !request.lowercased().contains($0.dropLast().lowercased()) }
            .joined(separator: " ")
        if outcome.isEmpty { return request }
        if words(outcome).count + words(request).count > lineWordLimit,
           let boundary = clauseBoundary(in: words(outcome), below: shortOutcomeWordLimit) {
            outcome = finished(words(outcome).prefix(boundary + 1).joined(separator: " "))
        }
        return outcome + " " + request
    }

    /// The outcome: the first sentence of the section the agent labelled as its summary, else of
    /// the message, after an opening that only answers the person ("You're right.", "Yes, and").
    public static func opening(of message: String) -> String {
        let blocks = textBlocks(message)
        guard !blocks.isEmpty else { return "" }
        let start = blocks.firstIndex { $0.isSummary } ?? 0
        var sentences = splitSentences(blocks[start].text)
        var following = blocks.dropFirst(start + 1).first
        if let first = sentences.first {
            switch acknowledgement(first) {
            case .none:
                break
            case .leadIn(let rest):
                // The rest starts the line now, in the casing the agent writes in.
                sentences[0] = first.first?.isUppercase == true ? rest.prefix(1).uppercased() + rest.dropFirst() : rest
            case .whole:
                if sentences.count > 1 {
                    sentences.removeFirst()
                } else if let next = following, next.isProse {
                    sentences = splitSentences(next.text)
                    following = nil
                }
            }
        }
        var line = sentences.first ?? blocks[start].text
        // A terse opening ("All done.") is completed by the sentence after it, when that is prose.
        if words(line).count < 4 {
            if sentences.count > 1 {
                line += " " + sentences[1]
            } else if let next = following, next.isProse, let sentence = splitSentences(next.text).first {
                line += " " + sentence
            }
        }
        // A list that opens the message is read under its heading, which may turn its meaning
        // ("What did not get done").
        if let heading = blocks[start].heading {
            line = heading.trimmingCharacters(in: CharacterSet(charactersIn: ".:!")) + ": " + line
        }
        return finished(limited(line, to: wordLimit))
    }

    /// What the message asks of the person, in its own words: its closing question, else its
    /// opening one, else the last sentence that says it needs them. Nil when it asks nothing.
    public static func request(in message: String) -> String? {
        let blocks = textBlocks(message)
        guard let last = blocks.indices.last else { return nil }
        // A question in the middle is usually answered by the text after it.
        var places = [last]
        if last > 0 { places.append(last - 1) }
        if last > 1 { places.append(0) }
        for place in places {
            let sentences = splitSentences(blocks[place].text)
            if let index = sentences.lastIndex(where: { $0.hasSuffix("?") && !isQuoted($0) }) {
                return worded(sentences, at: index)
            }
        }
        for place in blocks.indices.reversed() {
            let sentences = splitSentences(blocks[place].text)
            guard let index = sentences.lastIndex(where: needsThePerson) else { continue }
            // A label ("Waiting on you:", "What I need from you") is spoken with what it labels.
            let text = blocks[place].text
            let isLabel = blocks[place].introducesList
                || (sentences.count == 1 && words(text).count < 7 && text.last.map { !".!?".contains($0) } == true)
            if index == sentences.count - 1, isLabel, place < last, let item = splitSentences(blocks[place + 1].text).first {
                let label = sentences[index].trimmingCharacters(in: CharacterSet(charactersIn: ".:!"))
                return finished(limited(label + ": " + item, to: requestWordLimit))
            }
            return worded(sentences, at: index)
        }
        return nil
    }

    /// A line the agent wrote to be spoken, cleaned like any other text and kept to a few sentences.
    public static func note(_ text: String) -> String {
        finished(limited(clean(text.replacingOccurrences(of: "\n", with: " ")), to: noteWordLimit))
    }

    /// A terse request ("Want me to?") is spoken with the sentence it follows, like a terse opening.
    private static func worded(_ sentences: [String], at index: Int) -> String {
        let request = sentences[index]
        if words(request).count >= 4 {
            let said = finished(limited(request, to: requestWordLimit))
            // A question that is cut is still a question.
            return request.hasSuffix("?") && !said.hasSuffix("?") ? said.dropLast() + "?" : said
        }
        if index > 0, words(sentences[index - 1]).count + words(request).count <= requestWordLimit {
            return sentences[index - 1] + " " + request
        }
        return requestWithoutWords
    }

    // MARK: - Acknowledgements and requests

    enum Acknowledgement: Equatable {
        case none
        /// The whole sentence answers the person and reports nothing ("Fair enough on that.").
        case whole
        /// The sentence reports something after answering ("You were right: the cache was stale.").
        case leadIn(String)
    }

    /// Phrases that answer the person. The short words count only directly before punctuation, so
    /// "No tests failed." and "Right now it is running." are left alone.
    private static let acknowledgingPhrases =
        #"you(?:'re|’re| were| are) (?:right|correct)|fair enough|agreed|good (?:catch|call|point)|"#
        + #"that(?: one)?(?:'s|’s| is) on me|my mistake|it(?:'s|’s| is) not just you|got it|understood|short answer"#
    private static let acknowledgingWords = #"yes|yep|yeah|no|nope|ok|okay|sure|right|true|thanks|thank you"#

    static func acknowledgement(_ sentence: String) -> Acknowledgement {
        let either = "(?:\(acknowledgingPhrases)|\(acknowledgingWords))"
        if matches(sentence, "^(?i)(?:(?:\(acknowledgingPhrases))(?:\\s+[^\\s,;:]+){0,3}|(?:\(acknowledgingWords)))[.!]$") {
            return .whole
        }
        if let rest = firstMatch(sentence, "^(?i)\(either)\\s*(?:[,;:]|\\s[—–-])\\s*(?:(?:and|but|so)\\s+)?(\\S.*)$") {
            return .leadIn(rest)
        }
        return .none
    }

    private static let needing =
        #"\bneeds? you\b|\bneeds? (?:\w+ ){0,2}from you\b|"#
        + #"\bneeds? your (?:\w+ )?(?:approval|yes|ok|okay|go-ahead|go|decision|answer|input|sign-off|permission|confirmation|word|pick|choice|review|eyes|help)\b|"#
        + #"\bwhat i need from you\b|\bwaiting (?:on|for) you\b|"#
        + #"\b(?:is|it's|it’s|that's|that’s|are|stays|remains) your call\b|\btell me (?:which|whether|if|what|when)\b"#
    /// A denial ("nothing needs you", "needs you: nothing") or a condition ("when one needs you").
    private static let notNeeding =
        #"\b(?:nothing|no one|nobody|none|never|not|doesn't|doesn’t|does not|don't|don’t|do not|no longer|"#
        + #"when|whenever|if|unless|until|once)\b[^.?!]{0,40}\b(?:needs? you|needs? your|waiting (?:on|for) you|your call)\b"#
        + #"|\bneeds? you:?\s+(?:nothing|none|never|no\b)"#

    /// The sentence says the agent needs the person without asking a question.
    static func needsThePerson(_ sentence: String) -> Bool {
        matches(sentence, "(?i)" + needing) && !matches(sentence, "(?i)" + notNeeding) && !isQuoted(sentence)
    }

    /// The sentence is speech the agent is quoting or writing, not the agent speaking: it opens
    /// with a quotation mark, or one is left open or closed in it.
    static func isQuoted(_ sentence: String) -> Bool {
        let marks = sentence.filter { "\"“”".contains($0) }
        return sentence.first.map { "\"“".contains($0) } == true || marks.count % 2 == 1
    }

    // MARK: - Blocks

    struct Block {
        var text: String
        /// A paragraph rather than a list item.
        var isProse: Bool
        /// The agent labelled it as its summary, with a heading above it or a label at its start.
        var isSummary = false
        /// It ends on a colon, as the line over a list does.
        var introducesList = false
        /// The heading directly above it, when it is a list item: the heading says what the list is.
        var heading: String? = nil
    }

    private static let summaryLabel = #"(?:summary|tl;?dr|in short|bottom line|outcome|verdict)"#

    /// Paragraphs and list items in order, without code, headings, tables, images or rules.
    static func textBlocks(_ message: String) -> [Block] {
        let source = replace(message, #"```[\s\S]*?(```|$)"#, with: "\n")
        var blocks: [Block] = []
        var paragraph: [String] = []
        // Whether the heading directly above the next block names it as the summary.
        var underSummaryHeading = false
        // The heading directly above the next block, unless it names the summary.
        var headingAbove: String?
        func append(_ text: String, isProse: Bool) {
            let introducesList = replace(text, #"[*_`\s]+$"#, with: "").hasSuffix(":")
            var text = clean(text)
            var isSummary = underSummaryHeading
            if let rest = firstMatch(text, "^(?i)\(summaryLabel)\\s*:\\s*(\\S.*)$") {
                text = rest
                isSummary = true
            }
            if !text.isEmpty {
                blocks.append(Block(
                    text: text, isProse: isProse, isSummary: isSummary, introducesList: introducesList,
                    heading: isProse ? nil : headingAbove))
            }
            underSummaryHeading = false
            headingAbove = nil
        }
        func flush() {
            if !paragraph.isEmpty { append(paragraph.joined(separator: " "), isProse: true) }
            paragraph = []
        }
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("#") {
                flush()
                let heading = clean(String(line.drop { $0 == "#" || $0 == " " }))
                underSummaryHeading = matches(heading, "^(?i)\(summaryLabel)\\b")
                headingAbove = underSummaryHeading || heading.isEmpty ? nil : heading
                continue
            }
            if line.hasPrefix("|") || line.hasPrefix("<") || line.allSatisfy({ "-*_=".contains($0) }) {
                flush()
                underSummaryHeading = false
                headingAbove = nil
                continue
            }
            if let item = firstMatch(line, #"^(?:[-*•+]|\d+[.)])\s+(.*)$"#) {
                flush()
                append(item, isProse: false)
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
        text = replace(text, #"\s*<[A-Za-z/!][^<>]*>"#, with: "")
        text = replace(text, #"\s*\S+@\S+\.\w+"#, with: "")
        // Struck text is what the agent took back.
        text = replace(text, #"~~[^~]*~~"#, with: "")
        text = withoutAsides(text)
        text = replace(text, #"\*\*|__|~~|`"#, with: "")
        text = replace(text, #"(?<![\w*])\*([^*]+)\*(?![\w*])"#, with: "$1")
        text = replace(text, #"\s+"#, with: " ")
        text = replace(text, #"\s+([.,;:!?])"#, with: "$1")
        // A line that ended on a colon before a link or list reads as a full stop.
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix(":") { text = String(text.dropLast()) + "." }
        return text
    }

    /// Asides in parentheses are for reading, not for hearing: a commit, a build number, a gloss.
    /// The one kept is an aside of more than `asideWordLimit` words that ends its sentence, which
    /// is often the caveat ("6 of 8 pass (two still fail on Safari)."); it is said after a comma.
    private static func withoutAsides(_ text: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: #"\s*\(([^()]*)\)(\s*[.!?](?=\s|$)|\s*$)?"#) else { return text }
        var result = ""
        var position = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let inside = Range(match.range(at: 1), in: text) else { continue }
            result += text[position..<whole.lowerBound]
            let aside = text[inside].trimmingCharacters(in: .whitespaces)
            let end = Range(match.range(at: 2), in: text).map { text[$0].trimmingCharacters(in: .whitespaces) }
            if let end, words(aside).count > asideWordLimit, !aside.contains("`") {
                result += ", " + aside + end
            } else {
                result += end ?? ""
            }
            position = whole.upperBound
        }
        return result + text[position...]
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

    /// Cut at the last clause boundary within the limit that keeps at least five words and does
    /// not stop inside a quotation. A sentence with no such boundary is kept whole when it ends
    /// within `unbrokenSentenceAllowance` more words, and is otherwise cut at the limit, where
    /// trailing short words ("and the") are dropped so that it does not stop on a connective.
    static func limited(_ line: String, to wordLimit: Int) -> String {
        let words = words(line)
        guard words.count > wordLimit else { return line }
        if let boundary = clauseBoundary(in: words, below: wordLimit) {
            return words.prefix(boundary + 1).joined(separator: " ")
        }
        if words.count <= wordLimit + unbrokenSentenceAllowance { return line }
        var kept = Array(words.prefix(wordLimit))
        while kept.count > 5, let last = kept.last, last.filter(\.isLetter).count <= 3 { kept.removeLast() }
        return kept.joined(separator: " ")
    }

    /// The last word under the limit that ends a clause, after at least four others.
    private static func clauseBoundary(in words: [Substring], below wordLimit: Int) -> Int? {
        func quotationIsOpen(after index: Int) -> Bool {
            let marks = words.prefix(index + 1).joined().filter { "\"“”".contains($0) }
            return marks.count % 2 == 1
        }
        return (4..<min(wordLimit, words.count)).last { index in
            (words[index].last.map { ",;:".contains($0) } == true
                || (index + 1 < words.count && ["—", "–", "-"].contains(words[index + 1])))
                && !quotationIsOpen(after: index)
        }
    }

    static func finished(_ line: String) -> String {
        var line = line.trimmingCharacters(in: .whitespaces)
        while let last = line.last, ",;:—–-".contains(last) { line.removeLast() }
        line = line.trimmingCharacters(in: .whitespaces)
        guard let last = line.last else { return "" }
        return ".!?".contains(last) ? line : line + "."
    }

    // MARK: - Regular expressions

    /// Compiling an expression costs more than using it, and a long message uses each many times.
    private static let expressions = NSCache<NSString, NSRegularExpression>()

    private static func expression(_ pattern: String) -> NSRegularExpression? {
        if let known = expressions.object(forKey: pattern as NSString) { return known }
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        expressions.setObject(compiled, forKey: pattern as NSString)
        return compiled
    }

    static func replace(_ text: String, _ pattern: String, with template: String) -> String {
        guard let expression = expression(pattern) else { return text }
        return expression.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    static func matches(_ text: String, _ pattern: String) -> Bool {
        guard let expression = expression(pattern) else { return false }
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func firstMatch(_ text: String, _ pattern: String) -> String? {
        guard let expression = expression(pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}

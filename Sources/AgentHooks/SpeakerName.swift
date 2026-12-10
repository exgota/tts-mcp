import Foundation

/// Who an announcement is from, and when saying so tells the person anything. Someone following
/// one thread knows who is talking; the name is news when another thread speaks, or after a pause
/// long enough to have walked away in.
public enum SpeakerName {
    /// A session title of up to this many words is said whole; a longer one by its opening clause,
    /// which is also what a thread list shows of it before it is cut off.
    public static let titleWordLimit = 6
    /// Another thread counts as active, and its title as one to be told apart from, for this long
    /// after its last prompt.
    public static let activeSeconds: TimeInterval = 3600
    /// After this long without speech the name is said again, also for the same speaker.
    public static let repeatAfterSeconds: TimeInterval = 300

    /// The thread's title, shortened to something sayable, else the project when its folder name
    /// reads as words. Never both: the title is the more specific of the two, and two names before
    /// every line is what made the lines tiresome. `otherTitles` are those of the other active threads.
    public static func of(project: String?, title: String?, otherTitles: [String] = []) -> String? {
        callSign(for: title ?? "", among: otherTitles) ?? project.flatMap { readsAsWords($0) ? $0 : nil }
    }

    /// A folder such as `harbor_tide_charts` is a name a person would say. One made only of
    /// abbreviations (`tts-mcp`) is spelled out letter by letter, which nobody says, so a session
    /// without a title goes unnamed rather than by that.
    static func readsAsWords(_ folder: String) -> Bool {
        folder.split { !$0.isLetter }.contains { part in
            part.count > 3 && part.contains { "aeiouy".contains($0.lowercased()) }
        }
    }

    /// A title cut short with no punctuation to stop at keeps this many words.
    static let unbrokenWordLimit = 4

    /// A short title whole. A long one by its opening clause ("Release audit: the full list of
    /// open items by owner" is "Release audit"), unless another active thread opens the same way:
    /// then by the clause after what the two share, as a controller stops abbreviating a call sign
    /// while a similar one is on the frequency.
    static func callSign(for title: String, among otherTitles: [String]) -> String? {
        let words = title.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return nil }
        if words.count <= titleWordLimit { return words.joined(separator: " ") }
        let opening = openingClause(of: words)
        let others = otherTitles.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            .filter { $0.map(plain) != words.map(plain) && $0.map(plain).starts(with: opening.map(plain)) }
        let shared = others.map { other in zip(words, other).prefix { plain($0) == plain($1) }.count }.max() ?? 0
        // One word is enough for a label that opens a title, not for what tells two threads apart.
        let distinct = openingClause(of: Array(words.dropFirst(shared)), atLeast: 2)
        return (others.isEmpty || distinct.isEmpty ? opening : distinct).joined(separator: " ")
    }

    private static let connectives: Set<String> = [
        "a", "an", "and", "at", "by", "for", "from", "in", "of", "on", "or", "the", "to", "versus", "vs", "with", "&",
    ]

    /// The words up to the first clause boundary that leaves at least `minimum` of them, at most
    /// `titleWordLimit`, not ending on a connective or on punctuation.
    private static func openingClause(of words: [String], atLeast minimum: Int = 1) -> [String] {
        var clause: [String] = []
        // An aside in parentheses ends the clause, or is passed over when the clause is too short.
        var insideAside = false
        for word in words {
            if clause.count == titleWordLimit { break }
            let isDash = ["-", "–", "—"].contains(word)
            if isDash || word.hasPrefix("(") || insideAside {
                if clause.count >= minimum { break }
                insideAside = !isDash && !word.contains(")")
                continue
            }
            clause.append(word)
            if let last = word.last, ",;:".contains(last), clause.count >= minimum { break }
        }
        // The limit ended the clause, not the title's punctuation: stop where a phrase ends, before
        // the last connective, or failing that after a few words.
        let endsAtPunctuation = clause.last?.last.map { ",;:".contains($0) } == true
        if clause.count == titleWordLimit, words.count > titleWordLimit, !endsAtPunctuation {
            if let connective = clause.indices.last(where: { $0 >= max(minimum, 2) && connectives.contains(plain(clause[$0])) }) {
                clause = Array(clause.prefix(connective))
            } else {
                clause = Array(clause.prefix(unbrokenWordLimit))
            }
        }
        while let last = clause.last, connectives.contains(plain(last)), clause.count > 1 { clause.removeLast() }
        if let last = clause.indices.last { clause[last] = clause[last].trimmingCharacters(in: CharacterSet(charactersIn: ",;:.")) }
        return clause.filter { !$0.isEmpty }
    }

    /// A word as it is compared: without case or the punctuation around it.
    private static func plain(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;:.()"))
    }

    /// The last alert that was spoken aloud, as the daemon remembers it.
    public struct Spoken: Equatable {
        /// Nil for `speak` and `say`, which belong to no session.
        public var session: String?
        public var date: Date

        public init(session: String?, date: Date) {
            self.session = session
            self.date = date
        }
    }

    /// Whether an alert of `session` says its speaker's name before its text.
    public static func isSaid(
        for session: String?, after previous: Spoken?, now: Date, setting: NotificationSettings.SpeakerAnnouncement
    ) -> Bool {
        guard setting == .onChange, let session, let previous else { return true }
        return previous.session != session || now.timeIntervalSince(previous.date) > repeatAfterSeconds
    }
}

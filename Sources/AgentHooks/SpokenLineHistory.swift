import Foundation

/// A record of the line each finished turn sent to be spoken, with the message it was taken from,
/// so a line that sounded wrong can be looked up, and kept as a case for the next change to the
/// rules. What was heard can differ: the daemon may add the thread's name, tell the turn briefly
/// with others, or play only the chime. `tts-mcp status` shows how each alert was played, without
/// its words. The daemon adds the other lines it gives up because the microphone stayed in use
/// (`givenUpSource`), whose words would otherwise be lost.
///
/// Recent lines live beside the turn ledger for two days. A line the person rejects is copied to
/// `rejected_lines` beside the settings file, where it stays.
public struct SpokenLineHistory {
    public struct Entry: Codable, Equatable {
        /// Seconds since 1970.
        public var date: Double
        public var session: String
        /// The thread or project the line was from, when it had a name.
        public var speaker: String?
        /// Where the line came from, as `TurnSummary.Result.source`, or `givenUpSource`.
        public var source: String
        /// What was sent to be spoken. Empty when the line was withheld.
        public var line: String
        public var withheld: String?
        public var stretches: Int?
        /// The agent's final message, as `TurnSummary.bounded` read it. Empty for a line the agent
        /// wrote itself and for one the daemon recorded.
        public var message: String
        /// Why the person rejected the line, when they said.
        public var reason: String?

        public init(
            date: Double, session: String, speaker: String?, source: String, line: String, withheld: String? = nil,
            stretches: Int? = nil, message: String, reason: String? = nil
        ) {
            self.date = date
            self.session = session
            self.speaker = speaker
            self.source = source
            self.line = line
            self.withheld = withheld
            self.stretches = stretches
            self.message = message
            self.reason = reason
        }
    }

    /// The source of a line the daemon recorded as it gave it up unspoken: a `speak` call, an
    /// approval or a failure. `session` is empty when it belonged to none.
    public static let givenUpSource = "given_up"
    static let recentSuffix = ".spoken-line"
    public static let retention: TimeInterval = 2 * 24 * 3600

    public let recentDirectory: URL
    public let rejectedDirectory: URL

    /// The ledger's folder for recent lines and `rejected_lines` beside the settings file.
    public init(recentDirectory: URL? = nil, rejectedDirectory: URL? = nil) {
        self.recentDirectory = recentDirectory ?? TurnLedger.defaultDirectory()
        self.rejectedDirectory = rejectedDirectory
            ?? NotificationSettings.defaultURL.deletingLastPathComponent().appendingPathComponent("rejected_lines")
    }

    /// Records a line and removes the expired ones. Never throws: a hook must not fail.
    public func record(_ entry: Entry) {
        var entry = entry
        entry.message = TurnSummary.bounded(entry.message)
        _ = try? write(entry, to: recentDirectory, suffix: Self.recentSuffix, permissions: 0o700)
        removeExpired(now: Date(timeIntervalSince1970: entry.date))
    }

    /// Removes the recent lines older than `retention`; rejected lines stay. The daemon also does
    /// this as it starts, so lines do not outlive their time while none arrive. Returns how many.
    @discardableResult
    public func removeExpired(now: Date = Date()) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: recentDirectory.path)) ?? []
        var removed = 0
        for name in names where name.hasSuffix(Self.recentSuffix) && isExpired(name, at: now.timeIntervalSince1970) {
            if (try? FileManager.default.removeItem(at: recentDirectory.appendingPathComponent(name))) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// The latest lines of the last two days, newest first.
    public func recent(limit: Int, now: Date = Date()) -> [Entry] {
        let entries = entries(in: recentDirectory, suffix: Self.recentSuffix)
            .filter { now.timeIntervalSince1970 - $0.date <= Self.retention }
        return Array(entries.reversed().prefix(limit))
    }

    /// A short name for a line that stays the same while other lines arrive, unlike its place in
    /// the list: its time in milliseconds, in base 36, by its last four digits.
    public static func identifier(of entry: Entry) -> String {
        String(String(Int(entry.date * 1000), radix: 36).suffix(4))
    }

    private func isExpired(_ name: String, at now: Double) -> Bool {
        guard let microseconds = Double(name.prefix { $0.isNumber }) else { return false }
        return now - microseconds / 1_000_000 > Self.retention
    }

    /// Keeps a line the person judged wrong, with its message. Returns where.
    @discardableResult
    public func reject(_ entry: Entry, reason: String?) throws -> URL {
        var entry = entry
        entry.reason = reason
        return try write(entry, to: rejectedDirectory, suffix: ".json", permissions: 0o700)
    }

    /// The rejected lines, oldest first.
    public func rejected() -> [Entry] {
        entries(in: rejectedDirectory, suffix: ".json")
    }

    /// One file per line, named by its time so that names sort in the order the lines were spoken.
    @discardableResult
    private func write(_ entry: Entry, to directory: URL, suffix: String, permissions: Int) throws -> URL {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: permissions])
        let session = String(entry.session.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.prefix(32))
        // To the microsecond, so two lines of one session never share a name.
        let name = String(format: "%017.0f-%@%@", entry.date * 1_000_000, session, suffix)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let url = directory.appendingPathComponent(name)
        try encoder.encode(entry).write(to: url, options: .atomic)
        return url
    }

    private func entries(in directory: URL, suffix: String) -> [Entry] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(suffix) }.sorted()
        return names.compactMap { name in
            (try? Data(contentsOf: directory.appendingPathComponent(name)))
                .flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
        }
    }
}

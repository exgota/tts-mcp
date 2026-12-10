import CryptoKit
import Darwin
import Foundation

/// What the hooks remember between events of one session: when the current turn began, when the
/// agent last called `speak`, when an approval and when anything at all was last announced. One small
/// file per session and kind, in the per-user temporary folder; entries older than two days are
/// removed.
public struct TurnLedger {
    public enum Entry: String {
        /// Written when the person submits a prompt.
        case turn
        /// Written when the agent calls the `speak` tool.
        case spoke
        /// Written when an approval request is announced.
        case approval
        /// Written with the turn when its prompt is a session command; holds the command.
        case command
        /// Written with the turn when another agent asked for it (see `DelegatedTurn`).
        case delegated
        /// Written whenever an event is announced; holds how loudly and the event, as "speech Stop".
        case announced
        /// Written when the agent leaves a line for the end of the turn; holds the line.
        case note
    }

    static let lockName = "ledger.lock"
    /// A hook that holds the lock for longer has stalled; the others go on without it.
    static let lockPatience: TimeInterval = 0.5

    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory()
    }

    /// `TTS_MCP_STATE_DIRECTORY`, else `tts-mcp-turns` in the per-user temporary folder, which
    /// macOS also cleans by itself.
    public static func defaultDirectory() -> URL {
        if let configured = ProcessInfo.processInfo.environment["TTS_MCP_STATE_DIRECTORY"], !configured.isEmpty {
            return URL(fileURLWithPath: configured)
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        let temporary = length > 0
            ? String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            : NSTemporaryDirectory()
        return URL(fileURLWithPath: temporary).appendingPathComponent("tts-mcp-turns")
    }

    private func url(_ entry: Entry, session: String) -> URL {
        let safe = String(session.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_"
        }.prefix(128))
        return directory.appendingPathComponent("\(safe).\(entry.rawValue)")
    }

    /// Records the time and, for a turn, the session's title. Never throws: a hook must not fail.
    public func record(_ entry: Entry, session: String, at date: Date, title: String? = nil) {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var line = String(date.timeIntervalSince1970)
        if let title, !title.isEmpty { line += "\n" + title.replacingOccurrences(of: "\n", with: " ") }
        try? Data(line.utf8).write(to: url(entry, session: session), options: .atomic)
    }

    public func read(_ entry: Entry, session: String) -> (date: Date, title: String?)? {
        guard let contents = try? String(contentsOf: url(entry, session: session), encoding: .utf8) else { return nil }
        let lines = contents.split(separator: "\n", maxSplits: 1).map(String.init)
        guard let first = lines.first, let seconds = Double(first) else { return nil }
        return (Date(timeIntervalSince1970: seconds), lines.count > 1 ? lines[1] : nil)
    }

    // A line for the end of the turn passes from the MCP server, which does not know its session, to
    // the PostToolUse hook, which does. The server leaves a marker; the hook that removes it owns the
    // line, and a marker nobody removes tells the server that no hook will speak it.

    private func pendingNoteURL(_ text: String) -> URL {
        let digest = SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(digest).pending-note")
    }

    public func recordPendingNote(_ text: String, at date: Date) {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data(String(date.timeIntervalSince1970).utf8).write(to: pendingNoteURL(text), options: .atomic)
    }

    /// True for the one caller that removes the marker.
    public func claimPendingNote(_ text: String) -> Bool {
        unlink(pendingNoteURL(text).path) == 0
    }

    public func remove(_ entry: Entry, session: String) {
        try? FileManager.default.removeItem(at: url(entry, session: session))
    }

    /// Runs `body` while holding the ledger's lock, so hooks that fire together (a Notification a few
    /// milliseconds before a Stop) read and record one after the other. Runs it unlocked if the lock
    /// cannot be had within `lockPatience`: a hook must not fail or hang.
    public func exclusively<Result>(_ body: () throws -> Result) rethrows -> Result {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent(Self.lockName).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        var locked = false
        if descriptor >= 0 {
            let deadline = Date().addingTimeInterval(Self.lockPatience)
            while !locked {
                locked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
                if !locked, Date() >= deadline { break }
                if !locked { usleep(2_000) }
            }
        }
        defer {
            if locked { flock(descriptor, LOCK_UN) }
            if descriptor >= 0 { close(descriptor) }
        }
        return try body()
    }

    /// The titles of the other sessions the person prompted since `date`. A session whose last
    /// turn was for another agent is left out: it does not speak (see `DelegatedTurn`).
    public func titlesOfSessions(promptedSince date: Date, except session: String) -> [String] {
        let own = url(.turn, session: session).lastPathComponent
        let suffix = ".\(Entry.turn.rawValue)"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(suffix) && $0 != own }.compactMap { name in
            let other = String(name.dropLast(suffix.count))
            guard let turn = read(.turn, session: other), turn.date >= date, let title = turn.title else { return nil }
            if let delegated = read(.delegated, session: other), delegated.date >= turn.date { return nil }
            return title
        }
    }

    public func removeEntries(olderThan age: TimeInterval, now: Date) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name != Self.lockName {
            let entry = directory.appendingPathComponent(name)
            let modified = (try? FileManager.default.attributesOfItem(atPath: entry.path))?[.modificationDate] as? Date
            if let modified, now.timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: entry) }
        }
    }
}

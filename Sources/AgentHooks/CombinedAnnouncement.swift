import Foundation

/// What is said for finished turns that land while the person is still taking in another
/// thread's line. The first line after a quiet spell is spoken in full. Until it has been quiet
/// again, a finished turn is told by who finished and what it asks, and the ones waiting together
/// are told in one line: a full report of each, back to back, is what makes a busy minute tiresome.
public enum CombinedAnnouncement {
    /// A finished turn as the daemon holds it.
    public struct Item: Equatable {
        /// The thread's spoken name, if it has one.
        public var name: String?
        /// What its final message asks of the person; empty when it asks nothing.
        public var request: String

        public init(name: String?, request: String) {
            self.name = name
            self.request = request
        }
    }

    /// A finished turn is told briefly when another thread's line ended less than this long ago.
    public static let quietSeconds: TimeInterval = 20
    /// Requests beyond this many are counted, not spoken.
    public static let requestLimit = 2

    /// Whether a finished turn of `session` is told briefly: another speaker's words ended moments ago.
    public static func applies(to session: String?, after previous: SpeakerName.Spoken?, now: Date) -> Bool {
        guard let previous, now.timeIntervalSince(previous.date) < quietSeconds else { return false }
        return previous.session == nil || previous.session != session
    }

    /// One line for the turns that finished, in the order they did. A thread that finished twice
    /// is told once, by its later turn.
    public static func line(for items: [Item]) -> String {
        let items = items.enumerated().filter { index, item in
            item.name == nil || !items.dropFirst(index + 1).contains { $0.name == item.name }
        }.map(\.element)
        guard let first = items.first else { return "" }
        if items.count == 1 {
            let opening = "\(first.name ?? "Another thread") finished too."
            return first.request.isEmpty ? opening : opening + " " + first.request
        }
        let names = items.compactMap(\.name)
        let unnamed = items.count - names.count
        var parts = names
        if unnamed > 0 { parts.append(names.isEmpty ? "\(unnamed) threads" : unnamed == 1 ? "one more" : "\(unnamed) more") }
        var line = "Also finished: " + listed(parts) + "."
        let asking = items.filter { !$0.request.isEmpty }
        for item in asking.prefix(requestLimit) {
            line += " From \(item.name ?? "another thread"): \(item.request)"
        }
        if asking.count > requestLimit {
            let more = asking.count - requestLimit
            line += more == 1 ? " One more needs you." : " \(more) more need you."
        }
        return line
    }

    private static func listed(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    }
}

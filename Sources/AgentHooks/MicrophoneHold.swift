import Foundation

/// How long the microphone has been in use and how long ago it was released, from readings the
/// daemon takes a few times a second. Words are spoken only while it is `free`; until then a line
/// is held (`HeldLines`).
public struct MicrophoneActivity {
    /// A use shorter than this is a probe, an app that only looks at the microphone, and is ignored.
    public static let probeSeconds: TimeInterval = 1
    /// Words wait this long after a use has ended: a dictation app turns the speech into text after
    /// the microphone is already off and only then sends it, and that prompt may make them stale.
    public static let releaseDelaySeconds: TimeInterval = 5

    public enum State: Equatable {
        /// Words may be spoken.
        case free
        /// In use for less than `probeSeconds`: not yet known whether this is a probe.
        case probing
        case inUse
        /// Released less than `releaseDelaySeconds` ago.
        case recentlyReleased
    }

    /// The apps that count and are recording, or recorded last.
    public private(set) var users: [String] = []
    private var usedSince: Date?
    private var releasedAt: Date?

    public init() {}

    /// One reading: the apps recording now. The apps in `exemptions` do not count.
    public mutating func record(users recording: [String], exemptions: [String], at now: Date) {
        let counted = SilenceGuards.countedMicrophoneUsers(recording, exemptions: exemptions)
        guard counted.isEmpty else {
            users = counted
            usedSince = usedSince ?? now
            return
        }
        if let usedSince, now.timeIntervalSince(usedSince) >= Self.probeSeconds { releasedAt = now }
        usedSince = nil
    }

    public func state(at now: Date) -> State {
        if let usedSince { return now.timeIntervalSince(usedSince) >= Self.probeSeconds ? .inUse : .probing }
        if let releasedAt, now.timeIntervalSince(releasedAt) < Self.releaseDelaySeconds { return .recentlyReleased }
        return .free
    }
}

/// The lines whose words wait for the microphone, in the order they were held. Each is kept until
/// the microphone is free, a prompt in its own thread makes it stale
/// (`PromptInterruption.cancelsHeldLine`), or its deadline passes and the microphone is still in use.
public struct HeldLines<Line> {
    /// A line's deadline is this long after it was first held.
    public static var limitSeconds: TimeInterval { 120 }

    private struct Held {
        var line: Line
        var session: String?
        var permissionRequest: Bool
        var deadline: Date
    }

    private var held: [Held] = []

    public init() {}

    public var lines: [Line] { held.map(\.line) }
    public var count: Int { held.count }

    public mutating func add(_ line: Line, session: String?, permissionRequest: Bool, deadline: Date) {
        held.append(Held(line: line, session: session, permissionRequest: permissionRequest, deadline: deadline))
    }

    /// What the microphone's state means for the lines now, and removes those it decides. All are
    /// ready when it is free. A line past its deadline is given up while the microphone is in use,
    /// and also when it is so late that the Mac must have slept through its time. One whose deadline
    /// passes during the wait after a release is still spoken.
    public mutating func resolve(
        _ state: MicrophoneActivity.State, at now: Date
    ) -> (ready: [Line], expired: [Line]) {
        let longestWait = MicrophoneActivity.releaseDelaySeconds + MicrophoneActivity.probeSeconds
        func isExpired(_ entry: Held) -> Bool {
            now >= entry.deadline && (state == .inUse || now >= entry.deadline.addingTimeInterval(longestWait))
        }
        let expired = held.filter(isExpired).map(\.line)
        held.removeAll(where: isExpired)
        guard state == .free else { return ([], expired) }
        let ready = lines
        held.removeAll()
        return (ready, expired)
    }

    /// Removes and returns the lines a prompt in `promptSession` makes stale.
    public mutating func cancel(promptSession: String) -> [Line] {
        func isStale(_ entry: Held) -> Bool {
            PromptInterruption.cancelsHeldLine(
                alertSession: entry.session, permissionRequest: entry.permissionRequest,
                promptSession: promptSession)
        }
        let stale = held.filter(isStale).map(\.line)
        held.removeAll(where: isStale)
        return stale
    }
}

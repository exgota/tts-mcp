import Foundation

/// What the Mac is doing when an alert is about to play. The daemon reads it only then, and only the
/// parts an enabled guard needs; the microphone it also reads in between (`MicrophoneActivity`).
public struct ListeningContext: Equatable {
    /// Nil when the Focus state could not be read; treated as off.
    public var focusActive: Bool?
    public var microphone: MicrophoneActivity.State
    /// Apps recording from the microphone, by bundle identifier or process name.
    public var microphoneUsers: [String]
    /// Whether the default output is headphones; nil when it was not needed or not known.
    public var headphones: Bool?
    /// Whether a call app is among those recording (`SilenceGuards.includesCallApplication`).
    public var callOnMicrophone: Bool

    public init(
        focusActive: Bool? = nil, microphone: MicrophoneActivity.State = .free, microphoneUsers: [String] = [],
        headphones: Bool? = nil, callOnMicrophone: Bool = false
    ) {
        self.focusActive = focusActive
        self.microphone = microphone
        self.microphoneUsers = microphoneUsers
        self.headphones = headphones
        self.callOnMicrophone = callOnMicrophone
    }
}

/// Lowers or delays an alert for what is going on around the person. Pure: the daemon supplies the
/// context.
public enum SilenceGuards {
    public struct Decision: Equatable {
        public var loudness: Loudness
        /// Why it is quieter or later than asked, for `tts-mcp status`; nil when nothing applied.
        public var reason: String?
        /// The chime plays now and the words are held until the microphone is free.
        public var waitsForMicrophone = false
        /// False while a call is on speakers, which would carry a chime to the people on it.
        public var chimeAllowed = true
    }

    /// The microphone users that count, without `exemptions` (compared without case).
    public static func countedMicrophoneUsers(_ users: [String], exemptions: [String]) -> [String] {
        users.filter { user in !exemptions.contains { $0.caseInsensitiveCompare(user) == .orderedSame } }
    }

    /// Whether a call app is among the recording processes whose use counts.
    public static func includesCallApplication(_ recording: [AudioProcess], countedUsers: [String]) -> Bool {
        recording.contains { countedUsers.contains($0.identifier) && AudioDucking.isCallApplication($0) }
    }

    public static func apply(
        _ requested: Loudness, settings: NotificationSettings, context: ListeningContext
    ) -> Decision {
        var loudness = requested
        var reasons: [String] = []
        if settings.respectFocus, context.focusActive == true, loudness > .silent {
            loudness = loudness.quieter
            reasons.append("Focus is on")
        }
        if settings.headphonesOnly, context.headphones == false, loudness > .chime {
            loudness = .chime
            reasons.append("not on headphones")
        }
        // With no known output, it counts as speakers.
        let callOnSpeakers = settings.microphoneGuard && context.callOnMicrophone && context.headphones != true
        if callOnSpeakers, loudness > .silent {
            reasons.append("a call is on speakers, no chime")
            if loudness == .chime { loudness = .silent }
        }
        // Last, so only words that would otherwise be spoken now are held.
        let waits = settings.microphoneGuard && loudness == .speech && context.microphone != .free
        if waits {
            reasons.append(context.microphone == .recentlyReleased
                ? "microphone released moments ago"
                : "microphone in use by \(context.microphoneUsers.joined(separator: ", "))")
        }
        return Decision(
            loudness: loudness, reason: reasons.isEmpty ? nil : reasons.joined(separator: "; "),
            waitsForMicrophone: waits, chimeAllowed: !callOnSpeakers)
    }
}

/// macOS writes every Focus that is switched on to `~/Library/DoNotDisturb/DB/Assertions.json`, as a
/// record under `storeAssertionRecords`; switching it off moves the record to
/// `storeInvalidationRecords`. The same signal PeonPing reads. The folder is privacy-protected: a
/// process that launchd starts gets "Operation not permitted", while processes under an app that
/// runs agents (T3 Code, a terminal) can read it, so the clients read it and tell the daemon.
public enum FocusState {
    public static var assertionsURL: URL {
        if let configured = ProcessInfo.processInfo.environment["TTS_MCP_FOCUS_ASSERTIONS"], !configured.isEmpty {
            return URL(fileURLWithPath: configured)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json")
    }

    /// Nil when the file is missing or not in the expected shape.
    public static func isActive(assertions data: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["data"] as? [[String: Any]]
        else { return nil }
        return entries.contains { ($0["storeAssertionRecords"] as? [Any])?.isEmpty == false }
    }

    public static func isActive() -> Bool? {
        FileManager.default.contents(atPath: assertionsURL.path).flatMap { isActive(assertions: $0) }
    }
}

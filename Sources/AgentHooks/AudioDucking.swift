import Foundation

/// A process Core Audio lists as playing or recording.
public struct AudioProcess: Equatable {
    /// Its bundle identifier, else its process name.
    public var identifier: String
    /// Its executable, which for a helper lies inside the app it belongs to; empty when unknown.
    public var executablePath: String

    public init(identifier: String, executablePath: String = "") {
        self.identifier = identifier
        self.executablePath = executablePath
    }
}

/// Whether other apps are turned down while a line is spoken. Pure: the daemon supplies the context.
public enum AudioDucking {
    /// Other apps play at this fraction of their own level while a line is spoken.
    public static let level: Float = 0.3
    /// The way down starts with the chime; the way back starts when the line has ended.
    public static let fadeDownSeconds: Float = 0.15
    public static let fadeUpSeconds: Float = 0.8

    /// Call apps, whose sound is never turned down, by how their bundle identifiers start. FaceTime's
    /// sound comes from `avconferenced`, and a phone call's from `callservicesd`
    /// (`com.apple.TelephonyUtilities`).
    private static let callIdentifiers = [
        "us.zoom.", "com.microsoft.teams", "com.apple.facetime", "com.apple.avconferenced",
        "com.apple.telephonyutilities", "com.cisco.webex", "com.webex.", "cisco-systems.spark",
    ]
    /// The same apps by bundle name, which finds a helper whose own identifier does not say whose it is.
    private static let callBundles = [
        "/zoom.us.app/", "/microsoft teams", "/facetime.app/", "/webex.app/", "/cisco webex meetings.app/",
    ]

    public static func isCallApplication(_ process: AudioProcess) -> Bool {
        let identifier = process.identifier.lowercased()
        let path = process.executablePath.lowercased()
        return callIdentifiers.contains { identifier.hasPrefix($0) } || callBundles.contains { path.contains($0) }
    }

    public enum Decision: Equatable, CustomStringConvertible {
        case duck
        /// Other audio is left as it is, and why.
        case leave(String)

        public var description: String {
            switch self {
            case .duck: "ducked"
            case .leave(let reason): "not ducked: \(reason)"
            }
        }
    }

    /// `microphoneUsers` are the other processes recording, `playing` the other processes with sound
    /// output running. Each is read only when nothing before it has decided.
    public static func decide(
        settings: NotificationSettings, volume: Float,
        microphoneUsers: @autoclosure () -> [String], playing: @autoclosure () -> [AudioProcess]
    ) -> Decision {
        guard settings.duckOtherAudio else { return .leave("duck_other_audio is off") }
        // A line at volume 0 is not heard, so nothing makes way for it.
        guard volume > 0 else { return .leave("the alert is at volume 0") }
        // Also with the microphone guard off: a line may then be spoken during a call, but the call
        // itself is not turned down.
        let recording = SilenceGuards.countedMicrophoneUsers(
            microphoneUsers(), exemptions: settings.microphoneGuardExemptions)
        guard recording.isEmpty else { return .leave("microphone in use by \(recording.joined(separator: ", "))") }
        let others = playing()
        guard !others.isEmpty else { return .leave("nothing else is playing") }
        if let call = others.first(where: isCallApplication) { return .leave("\(call.identifier) is playing") }
        return .duck
    }
}

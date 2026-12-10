import Foundation

/// `~/.config/tts-mcp/notifications.json`, read on every hook event and by the daemon before every
/// alert, so edits apply at once. Every key is optional:
///
///     {
///       "voice": "af_heart",
///       "volume": 1,
///       "chime_only": false,
///       "quiet_hours": { "start": "22:00", "end": "07:30" },
///       "silent_under_seconds": 5,
///       "summary_over_seconds": 20,
///       "interrupt_on_prompt": true,
///       "duplicate_cooldown_seconds": 3,
///       "announce_speaker": "on_change",
///       "respect_focus": true,
///       "microphone_guard": true,
///       "microphone_guard_exemptions": [],
///       "headphones_only": false,
///       "duck_other_audio": true,
///       "project_voices": { "tts-mcp": "am_michael", "~/Projects/site": "bf_emma" }
///     }
public struct NotificationSettings: Equatable {
    public enum SpeakerAnnouncement: String {
        /// A finished turn names its thread or project only when another one spoke last, or after
        /// a pause (`SpeakerName.repeatAfterSeconds`).
        case onChange = "on_change"
        /// Every finished turn names its thread or project.
        case always
    }

    /// Local times in minutes after midnight. A start after the end spans midnight.
    public struct QuietHours: Equatable {
        public var start: Int
        public var end: Int

        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }
    }

    /// The voice of every alert that names none and whose project has none. Nil for the built-in one.
    public var voice: String?
    /// The loudness of every alert whose client sets none, from 0 to 1. Nil for full volume.
    public var volume: Double?
    /// Nothing is spoken: alerts that would speak play only their chime.
    public var chimeOnly = false
    /// Everything is one step quieter: speech becomes a chime and a chime becomes silence.
    public var quietHours: QuietHours?
    /// Finished turns shorter than this are silent: the person is watching.
    public var silentUnderSeconds = 5.0
    /// Finished turns at least this long are summarized aloud; shorter ones only chime.
    public var summaryOverSeconds = 20.0
    /// A new prompt stops the alert that is playing and clears the waiting ones, except urgent
    /// alerts of other sessions. Off, a prompt still drops its own session's line that waits for the
    /// microphone.
    public var interruptOnPrompt = true
    /// Within this many seconds of an announcement of the same turn, another one plays only when it
    /// is louder, so a Notification that fires with a Stop is not heard twice. 0 turns it off.
    public var duplicateCooldownSeconds = 3.0
    public var announceSpeaker = SpeakerAnnouncement.onChange
    /// While a Focus (Do Not Disturb, Work, Sleep and so on) is on, every alert is one step quieter.
    public var respectFocus = true
    /// While another app records from the microphone (a call, a dictation), an alert plays its chime
    /// and its words are held until the microphone is free (`HeldLines`).
    public var microphoneGuard = true
    /// Apps whose microphone use does not count, by bundle identifier or process name.
    public var microphoneGuardExemptions: [String] = []
    /// Words only through headphones; through anything else an alert plays its chime only.
    public var headphonesOnly = false
    /// While a line is spoken, the sound of other apps is turned down (`AudioDucking`).
    public var duckOtherAudio = true
    /// A voice per project. A key is a project name (the main checkout's folder) or a path that
    /// starts with `/` or `~` and covers the project's folder or its main checkout.
    public var projectVoices: [String: String] = [:]

    public init() {}

    /// `TTS_MCP_NOTIFICATION_SETTINGS`, else `~/.config/tts-mcp/notifications.json`.
    public static var defaultURL: URL {
        if let configured = ProcessInfo.processInfo.environment["TTS_MCP_NOTIFICATION_SETTINGS"], !configured.isEmpty {
            return URL(fileURLWithPath: configured)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/tts-mcp/notifications.json")
    }

    /// The defaults when the file is missing. A malformed file also gives the defaults, plus a
    /// description of what was wrong.
    public static func load(from url: URL = defaultURL) -> (settings: NotificationSettings, problem: String?) {
        guard let data = FileManager.default.contents(atPath: url.path) else { return (NotificationSettings(), nil) }
        do {
            return (try parse(data), nil)
        } catch {
            return (NotificationSettings(), "\(url.path): \(error)")
        }
    }

    struct Malformed: Error, CustomStringConvertible {
        let description: String
    }

    static func parse(_ data: Data) throws -> NotificationSettings {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Malformed(description: "not a JSON object")
        }
        var settings = NotificationSettings()
        func number(_ key: String) throws -> Double? {
            guard let value = object[key] else { return nil }
            guard let number = value as? NSNumber, number.doubleValue >= 0 else {
                throw Malformed(description: "\(key) must be a number of seconds")
            }
            return number.doubleValue
        }
        func flag(_ key: String) throws -> Bool? {
            guard let value = object[key] else { return nil }
            // Also accepts 0 and 1, as chime_only always has.
            guard let flag = value as? Bool else { throw Malformed(description: "\(key) must be true or false") }
            return flag
        }
        if let value = object["voice"], !(value is NSNull) {
            guard let name = value as? String, !name.isEmpty else {
                throw Malformed(description: "voice must be the name of a voice")
            }
            settings.voice = name
        }
        if let value = object["volume"], !(value is NSNull) {
            // A JSON true would otherwise read as 1.
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...1).contains(number.doubleValue)
            else {
                throw Malformed(description: "volume must be a number from 0 to 1")
            }
            settings.volume = number.doubleValue
        }
        settings.chimeOnly = try flag("chime_only") ?? settings.chimeOnly
        settings.interruptOnPrompt = try flag("interrupt_on_prompt") ?? settings.interruptOnPrompt
        settings.respectFocus = try flag("respect_focus") ?? settings.respectFocus
        settings.microphoneGuard = try flag("microphone_guard") ?? settings.microphoneGuard
        settings.headphonesOnly = try flag("headphones_only") ?? settings.headphonesOnly
        settings.duckOtherAudio = try flag("duck_other_audio") ?? settings.duckOtherAudio
        if let value = object["microphone_guard_exemptions"] {
            guard let names = value as? [String] else {
                throw Malformed(description: "microphone_guard_exemptions must be a list of app identifiers")
            }
            settings.microphoneGuardExemptions = names
        }
        if let value = object["project_voices"] {
            guard let voices = value as? [String: String], !voices.contains(where: { $0.key.isEmpty || $0.value.isEmpty })
            else { throw Malformed(description: "project_voices must map project names or paths to voice names") }
            settings.projectVoices = voices
        }
        if let value = object["announce_speaker"] {
            guard let name = value as? String, let announcement = SpeakerAnnouncement(rawValue: name) else {
                throw Malformed(description: "announce_speaker must be on_change or always")
            }
            settings.announceSpeaker = announcement
        }
        if let value = object["quiet_hours"], !(value is NSNull) {
            guard let hours = value as? [String: Any], let start = minutes(hours["start"]), let end = minutes(hours["end"])
            else { throw Malformed(description: "quiet_hours needs start and end as \"HH:MM\"") }
            settings.quietHours = QuietHours(start: start, end: end)
        }
        settings.silentUnderSeconds = try number("silent_under_seconds") ?? settings.silentUnderSeconds
        settings.summaryOverSeconds = try number("summary_over_seconds") ?? settings.summaryOverSeconds
        settings.duplicateCooldownSeconds = try number("duplicate_cooldown_seconds") ?? settings.duplicateCooldownSeconds
        return settings
    }

    /// Sets keys of the settings file and leaves the others as they are; a nil value removes its key.
    /// Nothing is written unless the result is a file `parse` accepts, so a change never leaves
    /// settings that would be ignored. The file is rewritten with sorted keys and keeps its
    /// permissions; a symbolic link is written through; a file that cannot be read or written is
    /// left alone. Two changes at once are made one after the other.
    public static func update(_ changes: [String: Any?], at url: URL = defaultURL) throws {
        let manager = FileManager.default
        var url = url
        if let destination = try? manager.destinationOfSymbolicLink(atPath: url.path) {
            url = URL(fileURLWithPath: destination, relativeTo: url.deletingLastPathComponent()).standardizedFileURL
        }
        let folder = url.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = open(folder.path, O_RDONLY)
        if lock >= 0 { flock(lock, LOCK_EX) }
        defer { if lock >= 0 { flock(lock, LOCK_UN); close(lock) } }

        var object: [String: Any] = [:]
        var permissions: Any = 0o644
        if manager.fileExists(atPath: url.path) {
            guard manager.isWritableFile(atPath: url.path), let data = manager.contents(atPath: url.path) else {
                throw Malformed(description: "\(url.path) cannot be read and written; nothing changed")
            }
            guard let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Malformed(description: "\(url.path) is not a JSON object; correct or remove it first")
            }
            object = existing
            permissions = (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] ?? permissions
        }
        for (key, value) in changes { object[key] = value }
        let data = try JSONSerialization.data(
            withJSONObject: decimals(object), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        do {
            _ = try parse(data)
        } catch {
            throw Malformed(description: "\(url.path): \(error); nothing changed")
        }
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
        try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    /// The same values with every fraction as a decimal number, so that 0.3 is written as 0.3 and
    /// not as the nearest binary fraction, 0.29999999999999999.
    private static func decimals(_ value: Any) -> Any {
        if let object = value as? [String: Any] { return object.mapValues(decimals) }
        if let list = value as? [Any] { return list.map(decimals) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), CFNumberIsFloatType(number),
           number.doubleValue.isFinite {
            return NSDecimalNumber(string: "\(number.doubleValue)")
        }
        return value
    }

    private static func minutes(_ value: Any?) -> Int? {
        guard let text = value as? String else { return nil }
        let parts = text.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute)
        else { return nil }
        return hour * 60 + minute
    }

    /// The calendar is only built when quiet hours are set; building the current one costs
    /// milliseconds, which the hook would otherwise pay on every event.
    public func isQuiet(at date: Date, calendar: Calendar? = nil) -> Bool {
        guard let quietHours, quietHours.start != quietHours.end else { return false }
        let parts = (calendar ?? .current).dateComponents([.hour, .minute], from: date)
        let now = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        if quietHours.start < quietHours.end { return now >= quietHours.start && now < quietHours.end }
        return now >= quietHours.start || now < quietHours.end
    }
}

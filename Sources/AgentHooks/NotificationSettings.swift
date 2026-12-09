import Foundation

/// `~/.config/tts-mcp/notifications.json`, read on every hook event and by the daemon before every
/// alert, so edits apply at once. Every key is optional:
///
///     {
///       "chime_only": false,
///       "quiet_hours": { "start": "22:00", "end": "07:30" },
///       "summarizer": "first_sentence",
///       "silent_under_seconds": 5,
///       "summary_over_seconds": 20,
///       "summary_timeout_seconds": 2.5,
///       "interrupt_on_prompt": true,
///       "duplicate_cooldown_seconds": 3,
///       "respect_focus": true,
///       "microphone_guard": true,
///       "microphone_guard_exemptions": [],
///       "headphones_only": false,
///       "project_voices": { "tts-mcp": "am_michael", "~/Projects/site": "bf_emma" }
///     }
public struct NotificationSettings: Equatable {
    public enum Summarizer: String {
        /// The opening sentence of the agent's final message, cleaned for speech. No model.
        case firstSentence = "first_sentence"
        /// Apple's on-device language model, falling back to `firstSentence` when it is
        /// unavailable, slower than `summary_timeout_seconds` or returns something unusable.
        case foundationModels = "foundation_models"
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

    /// Nothing is spoken: alerts that would speak play only their chime.
    public var chimeOnly = false
    /// Everything is one step quieter: speech becomes a chime and a chime becomes silence.
    public var quietHours: QuietHours?
    public var summarizer = Summarizer.firstSentence
    /// Finished turns shorter than this are silent: the person is watching.
    public var silentUnderSeconds = 5.0
    /// Finished turns at least this long are summarized aloud; shorter ones only chime.
    public var summaryOverSeconds = 20.0
    public var summaryTimeoutSeconds = 2.5
    /// A new prompt stops the alert that is playing and clears the waiting ones, except urgent
    /// alerts of other sessions.
    public var interruptOnPrompt = true
    /// Within this many seconds of an announcement of the same turn, another one plays only when it
    /// is louder, so a Notification that fires with a Stop is not heard twice. 0 turns it off.
    public var duplicateCooldownSeconds = 3.0
    /// While a Focus (Do Not Disturb, Work, Sleep and so on) is on, every alert is one step quieter.
    public var respectFocus = true
    /// While another app records from the microphone (a call, a dictation), nothing plays through
    /// speakers, where the microphone would pick it up, and headphones get the chime only.
    public var microphoneGuard = true
    /// Apps whose microphone use does not count, by bundle identifier or process name.
    public var microphoneGuardExemptions: [String] = []
    /// Words only through headphones; through anything else an alert plays its chime only.
    public var headphonesOnly = false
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
        settings.chimeOnly = try flag("chime_only") ?? settings.chimeOnly
        settings.interruptOnPrompt = try flag("interrupt_on_prompt") ?? settings.interruptOnPrompt
        settings.respectFocus = try flag("respect_focus") ?? settings.respectFocus
        settings.microphoneGuard = try flag("microphone_guard") ?? settings.microphoneGuard
        settings.headphonesOnly = try flag("headphones_only") ?? settings.headphonesOnly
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
        if let value = object["summarizer"] {
            guard let name = value as? String, let summarizer = Summarizer(rawValue: name) else {
                throw Malformed(description: "summarizer must be first_sentence or foundation_models")
            }
            settings.summarizer = summarizer
        }
        if let value = object["quiet_hours"], !(value is NSNull) {
            guard let hours = value as? [String: Any], let start = minutes(hours["start"]), let end = minutes(hours["end"])
            else { throw Malformed(description: "quiet_hours needs start and end as \"HH:MM\"") }
            settings.quietHours = QuietHours(start: start, end: end)
        }
        settings.silentUnderSeconds = try number("silent_under_seconds") ?? settings.silentUnderSeconds
        settings.summaryOverSeconds = try number("summary_over_seconds") ?? settings.summaryOverSeconds
        settings.summaryTimeoutSeconds = try number("summary_timeout_seconds") ?? settings.summaryTimeoutSeconds
        settings.duplicateCooldownSeconds = try number("duplicate_cooldown_seconds") ?? settings.duplicateCooldownSeconds
        return settings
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

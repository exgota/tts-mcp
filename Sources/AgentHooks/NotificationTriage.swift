import Foundation

public enum Loudness: Int, Comparable, CustomStringConvertible {
    case silent, chime, speech

    public static func < (left: Loudness, right: Loudness) -> Bool { left.rawValue < right.rawValue }

    public var description: String {
        switch self {
        case .silent: "silent"
        case .chime: "chime"
        case .speech: "speech"
        }
    }

    /// One step down: speech to a chime, a chime to silence.
    var quieter: Loudness { Loudness(rawValue: max(0, rawValue - 1)) ?? .silent }

    /// The inverse of `description`.
    public init?(name: String) {
        switch name {
        case "silent": self = .silent
        case "chime": self = .chime
        case "speech": self = .speech
        default: return nil
        }
    }
}

public struct NotificationPlan: Equatable {
    public enum Message: Equatable {
        case none
        /// The turn finished: a summary of the agent's final message.
        case completion
        case approval(tool: String?)
        case input
        case failure(error: String?)
    }

    public var loudness: Loudness
    public var urgent: Bool
    public var message: Message
    /// Why, for `tts-mcp hook --dry-run`.
    public var reason: String

    public init(_ loudness: Loudness, urgent: Bool = false, message: Message = .none, reason: String) {
        self.loudness = loudness
        self.urgent = urgent
        self.message = message
        self.reason = reason
    }
}

/// What the hook knows about the session besides the event itself.
public struct TurnFacts: Equatable {
    /// Since the person's prompt; nil when no prompt was recorded (hooks installed mid-session).
    public var turnSeconds: Double?
    /// The agent called `speak` during this turn, so the person has heard from it already.
    public var spokeDuringTurn: Bool
    /// An approval request of this session was announced moments ago.
    public var approvalAnnouncedRecently: Bool
    /// The turn's prompt was a session command such as `/compact` (see `SessionCommand`).
    public var sessionCommand: String?
    /// Another agent asked for the turn and takes its result (see `DelegatedTurn`).
    public var delegated: Bool
    /// The last announcement of this turn.
    public var previousAnnouncement: Announcement?

    public struct Announcement: Equatable {
        public var seconds: Double
        public var loudness: Loudness
        public var event: String

        public init(seconds: Double, loudness: Loudness, event: String) {
            self.seconds = seconds
            self.loudness = loudness
            self.event = event
        }
    }

    public init(
        turnSeconds: Double?, spokeDuringTurn: Bool = false, approvalAnnouncedRecently: Bool = false,
        sessionCommand: String? = nil, delegated: Bool = false, previousAnnouncement: Announcement? = nil
    ) {
        self.turnSeconds = turnSeconds
        self.spokeDuringTurn = spokeDuringTurn
        self.approvalAnnouncedRecently = approvalAnnouncedRecently
        self.sessionCommand = sessionCommand
        self.delegated = delegated
        self.previousAnnouncement = previousAnnouncement
    }
}

/// Decides how loudly to announce a hook event. Pure and deterministic: no model, no I/O.
public enum NotificationTriage {
    /// Events that can fire twice for one moment: a Stop and a Notification, in either order, or
    /// two Notifications. An approval request is never a repeat; each names its own tool.
    static let repeatableEvents: Set<String> = ["Stop", "StopFailure", "Notification"]

    /// Notification types that mean the agent is blocked on the person.
    static let inputNotifications: Set<String> = [
        "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input",
    ]

    public static func plan(
        for event: HookEvent, facts: TurnFacts, settings: NotificationSettings, now: Date,
        calendar: Calendar? = nil
    ) -> NotificationPlan {
        var plan = basePlan(for: event, facts: facts, settings: settings)
        if settings.chimeOnly, plan.loudness == .speech {
            plan.loudness = .chime
            plan.reason += "; chime only"
        }
        if plan.loudness > .silent, settings.isQuiet(at: now, calendar: calendar) {
            plan.loudness = plan.loudness.quieter
            plan.reason += "; quiet hours"
        }
        // A Stop and a Notification can fire for the same moment, in either order. Within the
        // cooldown only a louder follow-up plays: a chime then "waiting for your input" both play,
        // a summary then "waiting for your input" plays once.
        if plan.loudness > .silent, let previous = facts.previousAnnouncement,
           repeatableEvents.contains(previous.event), repeatableEvents.contains(event.name),
           previous.seconds < settings.duplicateCooldownSeconds, plan.loudness <= previous.loudness {
            plan.loudness = .silent
            plan.reason += "; follows a \(previous.loudness) \(String(format: "%.1f", previous.seconds)) s ago"
        }
        return plan
    }

    private static func basePlan(
        for event: HookEvent, facts: TurnFacts, settings: NotificationSettings
    ) -> NotificationPlan {
        switch event.name {
        case "PermissionRequest":
            if event.toolName == "AskUserQuestion" {
                return NotificationPlan(.speech, urgent: true, message: .input, reason: "question for the person")
            }
            return NotificationPlan(.speech, urgent: true, message: .approval(tool: event.toolName), reason: "approval request")
        case "Notification":
            switch event.notificationType ?? "" {
            case "permission_prompt":
                if facts.approvalAnnouncedRecently {
                    return NotificationPlan(.silent, reason: "approval already announced")
                }
                return NotificationPlan(.speech, urgent: true, message: .approval(tool: nil), reason: "approval request")
            case let type where inputNotifications.contains(type):
                if facts.delegated {
                    return NotificationPlan(.silent, reason: "turn for another agent")
                }
                return NotificationPlan(.speech, urgent: true, message: .input, reason: "waiting for input")
            default:
                return NotificationPlan(.silent, reason: "notification \(event.notificationType ?? "without a type")")
            }
        case "StopFailure":
            return NotificationPlan(.speech, urgent: true, message: .failure(error: event.errorType), reason: "turn ended on an error")
        case "Stop":
            if let command = facts.sessionCommand {
                return NotificationPlan(.silent, reason: "after /\(command)")
            }
            // An approval or a failure still needs the person; a result goes to the other agent.
            if facts.delegated {
                return NotificationPlan(.silent, reason: "turn for another agent")
            }
            if event.pendingWork > 0 {
                return NotificationPlan(.silent, reason: "paused for background work")
            }
            if facts.spokeDuringTurn {
                return NotificationPlan(.silent, reason: "the agent already spoke this turn")
            }
            guard let seconds = facts.turnSeconds else {
                return NotificationPlan(.chime, message: .completion, reason: "turn length unknown")
            }
            let length = "\((seconds * 10).rounded() / 10) s turn"
            if seconds < settings.silentUnderSeconds {
                return NotificationPlan(.silent, reason: "\(length): the person is watching")
            }
            if seconds < settings.summaryOverSeconds {
                return NotificationPlan(.chime, message: .completion, reason: "\(length): routine")
            }
            return NotificationPlan(.speech, message: .completion, reason: "\(length): long run")
        default:
            return NotificationPlan(.silent, reason: "event \(event.name) is not announced")
        }
    }
}

/// The words of an announcement. The daemon's normalizer turns names and numbers into speech.
public enum NotificationText {
    /// A summary is returned as it is: the daemon says the speaker's name before it when that is
    /// news (`SpeakerName`). Every other announcement needs the name as its subject.
    public static func compose(_ message: NotificationPlan.Message, speaker: String?, summary: String?) -> String? {
        // Which agent program sent the event is not known here, and does not need to be.
        let subject = speaker ?? "An agent"
        switch message {
        case .none:
            return nil
        case .approval(let tool):
            guard let action = tool.map(action) else { return "\(subject) needs your approval." }
            return "\(subject) needs your approval to \(action)."
        case .input:
            return "\(subject) is waiting for your input."
        case .failure(let error):
            return "\(subject) stopped on \(failure(error))."
        case .completion:
            guard let summary, !summary.isEmpty else { return "\(subject) finished." }
            return summary
        }
    }

    static func action(_ tool: String) -> String {
        switch tool {
        case "Bash", "PowerShell", "Monitor": return "run a command"
        case "Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch": return "edit a file"
        case "Read": return "read a file"
        case "WebFetch": return "open a web page"
        case "WebSearch": return "search the web"
        case "Agent", "Task": return "start a subagent"
        case "ExitPlanMode": return "start on its plan"
        default:
            // mcp__server__tool: the server says more than the tool.
            let parts = tool.components(separatedBy: "__")
            if parts.count >= 3, parts[0] == "mcp" { return "use \(parts[1])" }
            return "use \(tool)"
        }
    }

    static func failure(_ error: String?) -> String {
        switch error ?? "" {
        case "rate_limit": "a rate limit"
        case "authentication_failed", "oauth_org_not_allowed", "cloud_credential_error": "a sign-in error"
        case "billing_error", "account_on_hold": "a billing problem"
        case "server_error": "a server error"
        case "max_output_tokens": "the output limit"
        case "model_not_found": "a missing model"
        case "invalid_request": "an invalid request"
        default: "an error"
        }
    }
}

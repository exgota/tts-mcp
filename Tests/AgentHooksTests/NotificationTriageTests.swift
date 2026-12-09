import Foundation
import Testing
@testable import AgentHooks

@Suite struct NotificationTriageTests {
    let noon = Date(timeIntervalSince1970: 1_800_000_000)
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func plan(
        _ event: HookEvent, seconds: Double? = nil, spoke: Bool = false, approvalRecently: Bool = false,
        settings: NotificationSettings = NotificationSettings(), at date: Date? = nil
    ) -> NotificationPlan {
        NotificationTriage.plan(
            for: event,
            facts: TurnFacts(turnSeconds: seconds, spokeDuringTurn: spoke, approvalAnnouncedRecently: approvalRecently),
            settings: settings, now: date ?? noon, calendar: calendar)
    }

    @Test func stopIsSilentChimeOrSpeechByTurnLength() {
        let stop = HookEvent(name: "Stop")
        #expect(plan(stop, seconds: 3).loudness == .silent)
        #expect(plan(stop, seconds: 10).loudness == .chime)
        #expect(plan(stop, seconds: 25).loudness == .speech)
        #expect(plan(stop, seconds: 25).message == .completion)
        #expect(plan(stop, seconds: 25).urgent == false)
        #expect(plan(stop, seconds: nil).loudness == .chime)
    }

    @Test func stopStaysSilentWhenPausedOrAlreadySpoken() {
        #expect(plan(HookEvent(name: "Stop", pendingWork: 1), seconds: 90).loudness == .silent)
        #expect(plan(HookEvent(name: "Stop"), seconds: 90, spoke: true).loudness == .silent)
    }

    @Test func approvalsAndErrorsAlwaysSpeakUrgently() {
        let approval = plan(HookEvent(name: "PermissionRequest", toolName: "Bash"), seconds: 1)
        #expect(approval == NotificationPlan(.speech, urgent: true, message: .approval(tool: "Bash"), reason: "approval request"))
        let failure = plan(HookEvent(name: "StopFailure", errorType: "rate_limit"), seconds: 1)
        #expect(failure.loudness == .speech && failure.urgent && failure.message == .failure(error: "rate_limit"))
        #expect(plan(HookEvent(name: "PermissionRequest", toolName: "AskUserQuestion")).message == .input)
    }

    @Test func permissionNotificationIsDeduplicated() {
        let prompt = HookEvent(name: "Notification", notificationType: "permission_prompt")
        #expect(plan(prompt).loudness == .speech)
        #expect(plan(prompt, approvalRecently: true).loudness == .silent)
        #expect(plan(HookEvent(name: "Notification", notificationType: "idle_prompt")).loudness == .silent)
        #expect(plan(HookEvent(name: "Notification", notificationType: "elicitation_dialog")).message == .input)
    }

    @Test func chimeOnlyNeverSpeaks() {
        var settings = NotificationSettings()
        settings.chimeOnly = true
        #expect(plan(HookEvent(name: "Stop"), seconds: 25, settings: settings).loudness == .chime)
        #expect(plan(HookEvent(name: "PermissionRequest"), settings: settings).loudness == .chime)
        #expect(plan(HookEvent(name: "Stop"), seconds: 3, settings: settings).loudness == .silent)
    }

    @Test func quietHoursMakeEverythingOneStepQuieter() throws {
        let settings = try NotificationSettings.parse(Data(#"{"quiet_hours": {"start": "22:00", "end": "07:00"}}"#.utf8))
        let lateNight = calendar.date(bySettingHour: 23, minute: 30, second: 0, of: noon)!
        let earlyMorning = calendar.date(bySettingHour: 6, minute: 59, second: 0, of: noon)!
        let midday = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: noon)!
        #expect(plan(HookEvent(name: "PermissionRequest"), settings: settings, at: lateNight).loudness == .chime)
        #expect(plan(HookEvent(name: "Stop"), seconds: 25, settings: settings, at: earlyMorning).loudness == .chime)
        #expect(plan(HookEvent(name: "Stop"), seconds: 10, settings: settings, at: lateNight).loudness == .silent)
        #expect(plan(HookEvent(name: "Stop"), seconds: 25, settings: settings, at: midday).loudness == .speech)
    }

    @Test func settingsParseAndReject() throws {
        let settings = try NotificationSettings.parse(Data("""
            {"chime_only": true, "summarizer": "foundation_models", "silent_under_seconds": 8,
             "summary_over_seconds": 30, "summary_timeout_seconds": 1.5}
            """.utf8))
        #expect(settings.chimeOnly && settings.summarizer == .foundationModels)
        #expect(settings.silentUnderSeconds == 8 && settings.summaryOverSeconds == 30 && settings.summaryTimeoutSeconds == 1.5)
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"summarizer": "gpt"}"#.utf8)) }
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"quiet_hours": {"start": "25:00", "end": "07:00"}}"#.utf8)) }
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"chime_only": "yes"}"#.utf8)) }
    }

    @Test func aRepeatWithinTheCooldownPlaysOnlyWhenLouder() {
        let input = HookEvent(name: "Notification", notificationType: "agent_needs_input")
        let afterSummary = TurnFacts(turnSeconds: 40, previousAnnouncement: .init(seconds: 0.4, loudness: .speech, event: "Stop"))
        let repeated = NotificationTriage.plan(for: input, facts: afterSummary, settings: NotificationSettings(), now: noon)
        #expect(repeated.loudness == .silent)
        #expect(repeated.reason == "waiting for input; follows a speech 0.4 s ago")
        let afterChime = TurnFacts(turnSeconds: 12, previousAnnouncement: .init(seconds: 0.4, loudness: .chime, event: "Stop"))
        #expect(NotificationTriage.plan(for: input, facts: afterChime, settings: NotificationSettings(), now: noon).loudness == .speech)
        let later = TurnFacts(turnSeconds: 40, previousAnnouncement: .init(seconds: 3.5, loudness: .speech, event: "Stop"))
        #expect(NotificationTriage.plan(for: input, facts: later, settings: NotificationSettings(), now: noon).loudness == .speech)
        // The Stop can come second, too.
        let stopAfterInput = TurnFacts(turnSeconds: 40, previousAnnouncement: .init(seconds: 0.1, loudness: .speech, event: "Notification"))
        #expect(NotificationTriage.plan(for: HookEvent(name: "Stop"), facts: stopAfterInput, settings: NotificationSettings(), now: noon)
            .loudness == .silent)
        // An approval is not a repeat: the summary of a Stop 2.5 s after it still plays, and so does
        // a second approval for another tool.
        let afterApproval = TurnFacts(turnSeconds: 40, previousAnnouncement: .init(seconds: 2.5, loudness: .speech, event: "PermissionRequest"))
        #expect(NotificationTriage.plan(for: HookEvent(name: "Stop"), facts: afterApproval, settings: NotificationSettings(), now: noon)
            .loudness == .speech)
        #expect(NotificationTriage.plan(for: HookEvent(name: "PermissionRequest", toolName: "Edit"), facts: afterApproval,
                                        settings: NotificationSettings(), now: noon).loudness == .speech)
        var off = NotificationSettings()
        off.duplicateCooldownSeconds = 0
        #expect(NotificationTriage.plan(for: input, facts: afterSummary, settings: off, now: noon).loudness == .speech)
    }

    @Test func aStopAfterASessionCommandIsSilent() {
        let facts = TurnFacts(turnSeconds: 45, sessionCommand: "compact")
        let plan = NotificationTriage.plan(for: HookEvent(name: "Stop"), facts: facts, settings: NotificationSettings(), now: noon)
        #expect(plan == NotificationPlan(.silent, reason: "after /compact"))
    }

    @Test func announcementsNameTheProject() {
        #expect(NotificationText.compose(.approval(tool: "Bash"), project: "tts-mcp", summary: nil)
            == "tts-mcp needs your approval to run a command.")
        #expect(NotificationText.compose(.approval(tool: "mcp__exa__web_search_exa"), project: "tts-mcp", summary: nil)
            == "tts-mcp needs your approval to use exa.")
        #expect(NotificationText.compose(.approval(tool: nil), project: nil, summary: nil) == "Claude needs your approval.")
        #expect(NotificationText.compose(.failure(error: "rate_limit"), project: "site", summary: nil)
            == "site stopped on a rate limit.")
        #expect(NotificationText.compose(.completion, project: "site", summary: "The build passed.")
            == "site: The build passed.")
        #expect(NotificationText.compose(.completion, project: "site", summary: "") == "site finished.")
    }
}

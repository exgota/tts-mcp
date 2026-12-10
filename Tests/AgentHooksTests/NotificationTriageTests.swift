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
        // A setting this version no longer has, left in the file by an older one, is passed over.
        let settings = try NotificationSettings.parse(Data("""
            {"chime_only": true, "summarizer": "foundation_models", "silent_under_seconds": 8,
             "summary_over_seconds": 30, "summary_timeout_seconds": 1.5}
            """.utf8))
        #expect(settings.chimeOnly && settings.silentUnderSeconds == 8 && settings.summaryOverSeconds == 30)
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

    @Test func aTurnForAnotherAgentIsNotAnnounced() {
        let facts = TurnFacts(turnSeconds: 600, delegated: true)
        let settings = NotificationSettings()
        #expect(NotificationTriage.plan(for: HookEvent(name: "Stop"), facts: facts, settings: settings, now: noon)
            == NotificationPlan(.silent, reason: "turn for another agent"))
        #expect(NotificationTriage.plan(for: HookEvent(name: "Notification", notificationType: "idle_prompt"), facts: facts,
                                        settings: settings, now: noon).loudness == .silent)
        // It still needs the person for an approval, and they should hear that it broke.
        #expect(NotificationTriage.plan(for: HookEvent(name: "PermissionRequest", toolName: "Bash"), facts: facts,
                                        settings: settings, now: noon).loudness == .speech)
        #expect(NotificationTriage.plan(for: HookEvent(name: "StopFailure", errorType: "rate_limit"), facts: facts,
                                        settings: settings, now: noon).loudness == .speech)
    }

    @Test func delegatedTurnsAreRecognised() {
        let fromAnAgent = "[T3 Code: the agent in T3 thread \"1a2b3c4d\" sent this message, not the user.]\n\nAct as the research sub-agent."
        let throughTools = "[T3 Code: this message came through T3 Code's tools, not from the user typing in this chat.]\n\nReview the diff."
        #expect(DelegatedTurn.isDelegated(prompt: fromAnAgent, thread: "mcp:0f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b"))
        #expect(DelegatedTurn.isDelegated(prompt: throughTools, thread: "mcp:0f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b"))
        #expect(DelegatedTurn.isDelegated(prompt: "<task-notification>\n<task-id>b1</task-id>", thread: "mcp:0f1e2d3c"))
        // The person typed into the delegate's thread.
        #expect(!DelegatedTurn.isDelegated(prompt: "what did you find?", thread: "mcp:0f1e2d3c"))
        // An agent's message in a thread the person opened, or one launched for them, starts their turn.
        #expect(!DelegatedTurn.isDelegated(prompt: fromAnAgent, thread: "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"))
        #expect(!DelegatedTurn.isDelegated(prompt: fromAnAgent, thread: "mcp:launch:0a1b2c3d4e5f"))
        // Every other name T3 Code gives a thread is an agent's, whatever its form.
        #expect(DelegatedTurn.isDelegated(prompt: fromAnAgent, thread: "thread:delegated-task:command%3Amcp%3A0a1b2c3d%3Adelegate-task%3A4e5f6a7b"))
        // Codex does not pass the thread to its hooks: T3 Code's note is taken at its word, while
        // background work that finished in a plain terminal session is the person's own.
        #expect(DelegatedTurn.isDelegated(prompt: fromAnAgent, thread: nil))
        #expect(!DelegatedTurn.isDelegated(prompt: "<task-notification>\n<task-id>b1</task-id>", thread: nil))
        #expect(!DelegatedTurn.isDelegated(prompt: "<task-notification>\n<task-id>b1</task-id>", thread: "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"))
    }

    @Test func aSubagentsEventAndAFailedSpeakCallAreMarked() throws {
        let child = try #require(HookEvent(json: Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"P","agent_id":"a1","agent_type":"worker","prompt":"x"}"#.utf8)))
        #expect(child.isSubagent)
        let parent = try #require(HookEvent(json: Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"P","prompt":"x"}"#.utf8)))
        #expect(!parent.isSubagent && !parent.toolFailed)
        let failed = try #require(HookEvent(json: Data(#"{"hook_event_name":"PostToolUse","session_id":"P","tool_name":"mcp__tts_mcp__speak","tool_response":{"isError":true,"content":[{"type":"text","text":"unknown voice"}]}}"#.utf8)))
        #expect(failed.toolFailed)
        #expect(NotificationText.compose(.approval(tool: "apply_patch"), speaker: "site", summary: nil) == "site needs your approval to edit a file.")
    }

    @Test func announcementsNameTheSpeaker() {
        #expect(NotificationText.compose(.approval(tool: "Bash"), speaker: "tts-mcp", summary: nil)
            == "tts-mcp needs your approval to run a command.")
        #expect(NotificationText.compose(.approval(tool: "mcp__exa__web_search_exa"), speaker: "tts-mcp", summary: nil)
            == "tts-mcp needs your approval to use exa.")
        #expect(NotificationText.compose(.approval(tool: nil), speaker: nil, summary: nil) == "An agent needs your approval.")
        #expect(NotificationText.compose(.failure(error: "rate_limit"), speaker: "site", summary: nil)
            == "site stopped on a rate limit.")
        // A summary is spoken alone; the daemon names its speaker when that is news.
        #expect(NotificationText.compose(.completion, speaker: "site", summary: "The build passed.") == "The build passed.")
        #expect(NotificationText.compose(.completion, speaker: "site", summary: "") == "site finished.")
    }

    @Test func theSpeakerIsTheThreadTitleOrTheProject() {
        #expect(SpeakerName.of(project: "site", title: "Fix the login") == "Fix the login")
        #expect(SpeakerName.of(project: "site", title: nil) == "site")
        #expect(SpeakerName.of(project: "site", title: "  ") == "site")
        // A folder that would be spelled out letter by letter is not a name.
        #expect(SpeakerName.of(project: "tts-mcp", title: nil) == nil)
        #expect(SpeakerName.of(project: "harbor_tide_charts", title: nil) == "harbor_tide_charts")
        #expect(SpeakerName.of(project: "mcp-server", title: nil) == "mcp-server")
        #expect(SpeakerName.of(project: nil, title: "") == nil)
    }

    @Test func aLongTitleIsSaidByItsOpeningClause() {
        func callSign(_ title: String, among others: [String] = []) -> String? { SpeakerName.callSign(for: title, among: others) }
        #expect(callSign("Megastructure design language and procedural generation")
            == "Megastructure design language and procedural generation")
        #expect(callSign("Auto-Research: M4 Kokoro-82M Post-Idle, RAM, Warm Speed & Streaming Pass") == "Auto-Research")
        #expect(callSign("Release audit - the full list of open items by owner") == "Release audit")
        #expect(callSign("Checkout redesign (second pass after the review on Friday)") == "Checkout redesign")
        // Without punctuation to stop at, it stops where a phrase ends.
        #expect(callSign("Kokoro-82M M4 Physics Ceiling & Streaming Mog Pass") == "Kokoro-82M M4 Physics Ceiling")
        #expect(callSign("Update Installs on Mac Mini and MacBook") == "Update Installs on Mac Mini")
        #expect(callSign("Compare the three vendors and the cost of each one") == "Compare the three vendors")
        #expect(callSign("Please look into why the nightly export keeps failing") == "Please look into why")
        #expect(callSign("Nightly export pipeline failure triage notes draft") == "Nightly export pipeline failure")
    }

    @Test func threadsThatOpenAlikeAreToldApart() {
        let prep = "Design Review Board: tts-mcp Prep & Concepts"
        let lab = "Design Review Board: Plain-Language Lease Lab"
        #expect(SpeakerName.callSign(for: prep, among: []) == "Design Review Board")
        #expect(SpeakerName.callSign(for: prep, among: [lab, "Disk usage and backup check"]) == "tts-mcp Prep & Concepts")
        // A short title is said whole, so it already differs.
        #expect(SpeakerName.callSign(for: lab, among: [prep]) == lab)
        // The same title twice cannot be told apart by its words.
        #expect(SpeakerName.callSign(for: prep, among: [prep]) == "Design Review Board")
        let first = "Auto-Research: M4 Kokoro-82M post-idle, memory and warm speed pass"
        let second = "Auto-Research: M4 Kokoro-82M streaming and first sound pass"
        #expect(SpeakerName.callSign(for: first, among: [second]) == "post-idle, memory and warm speed pass")
        let wake = "Research: M4 Post-Idle (60s Quiet) Wake & RAM Frontier"
        let warm = "Research: M4 Warm Speed (<=40ms) & True Streaming (<=25ms) Frontier"
        #expect(SpeakerName.callSign(for: wake, among: [warm]) == "Post-Idle Wake & RAM Frontier")
        #expect(SpeakerName.callSign(for: warm, among: [wake]) == "Warm Speed")
        #expect(SpeakerName.callSign(for: second, among: [first]) == "streaming and first sound pass")
    }

    @Test func theLedgerListsTheOtherActiveThreads() {
        let ledger = TurnLedger(directory: FileManager.default.temporaryDirectory.appendingPathComponent("tts-mcp-ledger-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: ledger.directory) }
        ledger.record(.turn, session: "mine", at: noon, title: "Mine")
        ledger.record(.turn, session: "active", at: noon.addingTimeInterval(-600), title: "Active thread")
        ledger.record(.turn, session: "idle", at: noon.addingTimeInterval(-7200), title: "Idle thread")
        ledger.record(.turn, session: "untitled", at: noon)
        ledger.record(.turn, session: "delegate", at: noon, title: "Research delegate")
        ledger.record(.delegated, session: "delegate", at: noon)
        #expect(ledger.titlesOfSessions(promptedSince: noon.addingTimeInterval(-3600), except: "mine") == ["Active thread"])
    }

    @Test func theSpeakerIsNamedWhenItChanges() {
        let spoken = SpeakerName.Spoken(session: "a", date: noon)
        func isSaid(_ session: String?, after seconds: TimeInterval, _ setting: NotificationSettings.SpeakerAnnouncement = .onChange) -> Bool {
            SpeakerName.isSaid(for: session, after: spoken, now: noon.addingTimeInterval(seconds), setting: setting)
        }
        #expect(!isSaid("a", after: 30))
        #expect(isSaid("b", after: 30))
        #expect(isSaid("a", after: SpeakerName.repeatAfterSeconds + 1))
        #expect(isSaid("a", after: 30, .always))
        #expect(isSaid(nil, after: 30))
        #expect(SpeakerName.isSaid(for: "a", after: nil, now: noon, setting: .onChange))
        // An alert without a session, such as a speak call, is another speaker.
        let speakCall = SpeakerName.Spoken(session: nil, date: noon)
        #expect(SpeakerName.isSaid(for: "a", after: speakCall, now: noon, setting: .onChange))
    }

    @Test func aFinishedTurnIsToldBrieflyWhileOthersSpeak() {
        let spoken = SpeakerName.Spoken(session: "a", date: noon)
        #expect(CombinedAnnouncement.applies(to: "b", after: spoken, now: noon.addingTimeInterval(5)))
        #expect(!CombinedAnnouncement.applies(to: "b", after: spoken, now: noon.addingTimeInterval(CombinedAnnouncement.quietSeconds + 1)))
        // The thread the person is following reports in full, and so does the first after a quiet spell.
        #expect(!CombinedAnnouncement.applies(to: "a", after: spoken, now: noon.addingTimeInterval(5)))
        #expect(!CombinedAnnouncement.applies(to: "b", after: nil, now: noon))
        #expect(CombinedAnnouncement.applies(to: "b", after: .init(session: nil, date: noon), now: noon.addingTimeInterval(5)))
    }

    @Test func finishedTurnsAreToldInOneLine() {
        typealias Item = CombinedAnnouncement.Item
        #expect(CombinedAnnouncement.line(for: [Item(name: "Warm Speed", request: "")]) == "Warm Speed finished too.")
        #expect(CombinedAnnouncement.line(for: [Item(name: "Warm Speed", request: "Should I run the streaming pass?")])
            == "Warm Speed finished too. Should I run the streaming pass?")
        #expect(CombinedAnnouncement.line(for: [Item(name: nil, request: "")]) == "Another thread finished too.")
        #expect(CombinedAnnouncement.line(for: [
            Item(name: "Auto-Research", request: ""), Item(name: "Warm Speed", request: "Should I run the streaming pass?"),
            Item(name: "Demo Launch", request: ""),
        ]) == "Also finished: Auto-Research, Warm Speed and Demo Launch. From Warm Speed: Should I run the streaming pass?")
        // A thread that finished twice is told once, by its later turn.
        #expect(CombinedAnnouncement.line(for: [
            Item(name: "Demo Launch", request: "Push it?"), Item(name: "Warm Speed", request: ""), Item(name: "Demo Launch", request: ""),
        ]) == "Also finished: Warm Speed and Demo Launch.")
        #expect(CombinedAnnouncement.line(for: [Item(name: "A", request: "One?"), Item(name: nil, request: "Two?"), Item(name: "C", request: "Three?"), Item(name: nil, request: "Four?")])
            == "Also finished: A, C and 2 more. From A: One? From another thread: Two? 2 more need you.")
        #expect(CombinedAnnouncement.line(for: [Item(name: nil, request: ""), Item(name: nil, request: "")]) == "Also finished: 2 threads.")
        #expect(CombinedAnnouncement.line(for: []) == "")
    }

    @Test func theSpeakerSettingParses() throws {
        #expect(NotificationSettings().announceSpeaker == .onChange)
        #expect(try NotificationSettings.parse(Data(#"{"announce_speaker": "always"}"#.utf8)).announceSpeaker == .always)
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"announce_speaker": "never"}"#.utf8)) }
    }
}

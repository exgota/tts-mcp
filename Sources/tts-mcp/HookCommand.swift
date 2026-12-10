import AgentHooks
import Darwin
import Foundation
import SpeechEngine

/// `tts-mcp hook`: one hook event of Claude Code or Codex on standard input, announced through the
/// daemon.
/// Triage is deterministic and runs in this short-lived process, so it costs the daemon nothing.
/// A prompt (`UserPromptSubmit`) is also reported to a running daemon, which stops and drops what it
/// makes stale.
/// Prints nothing and exits 0 whatever happens, so it never blocks or alters the agent.
/// `--dry-run` prints the decision as one JSON line and sends nothing to the daemon. It still keeps
/// the turn ledger, so a sequence of dry runs behaves like a session.
///
/// Hooks run in the foreground, because Claude Code kills background hooks when it exits, which
/// would lose the last announcement of a session. The whole hook takes about 30 ms.
enum HookCommand {
    /// The Notification hook fires about six seconds after a PermissionRequest that was not answered.
    /// The first such repeat is silenced; a later prompt (a network request, say) is announced.
    static let approvalRepeatWindow: TimeInterval = 30
    static let ledgerRetention: TimeInterval = 2 * 24 * 3600

    static func run(_ arguments: [String]) -> Never {
        let dryRun = arguments.contains("--dry-run")
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let event = HookEvent(json: input) else {
            if dryRun { report(["error": "not a hook event"]) }
            exit(0)
        }
        let now = Date()
        let ledger = TurnLedger()
        let session = event.sessionIdentifier
        var fields: [String: Any] = ["event": event.name]
        // A subagent's prompt, tool call or end is its parent's business. Only its request for an
        // approval reaches the person.
        if event.isSubagent, event.name != "PermissionRequest", event.name != "Notification" {
            finish(dryRun, fields.merging(["ignored": "a subagent's event"]) { $1 })
        }

        switch event.name {
        case "UserPromptSubmit":
            // Claude Code sends the title only with some prompts; keep the last one it sent.
            let title = event.sessionTitle ?? ledger.read(.turn, session: session)?.title
            let command = SessionCommand.name(in: event.prompt)
            if let command { fields["command"] = command }
            let delegated = DelegatedTurn.isDelegated(
                prompt: event.prompt, thread: ProcessInfo.processInfo.environment["T3CODE_THREAD_ID"])
            if delegated { fields["delegated"] = true }
            let joined = ledger.recordPrompt(
                session: session, turnIdentifier: event.turnIdentifier, at: now, title: title, command: command,
                delegated: delegated)
            ledger.removeEntries(olderThan: ledgerRetention, now: now)
            fields["recorded"] = joined ? "message in the running turn" : "turn start"
            // Another agent's prompt does not mean the person is back at the keyboard.
            if !delegated {
                let command = promptCommand(interruptOnPrompt: loadSettings(&fields).interruptOnPrompt)
                fields[command == .interrupt ? "interrupt" : "cancel_held"] =
                    dryRun ? "not sent in a dry run" : reportPrompt(command, session: session)
            }
            finish(dryRun, fields)
        case "PostToolUse":
            if event.toolFailed { finish(dryRun, fields.merging(["ignored": "the speak call failed"]) { $1 }) }
            // A line for the end of the turn is this hook's to keep once it removes the server's
            // marker. Without the marker the server spoke the line itself. A dry run has no server.
            if let note = event.turnEndNote, dryRun || ledger.claimPendingNote(note) {
                ledger.record(.note, session: session, at: now, title: note)
                finish(dryRun, fields.merging(["recorded": "note for the end of the turn"]) { $1 })
            }
            ledger.record(.spoke, session: session, at: now)
            finish(dryRun, fields.merging(["recorded": "speak call"]) { $1 })
        default:
            break
        }

        let settings = loadSettings(&fields)
        var triageNanoseconds: UInt64 = 0
        // Under the ledger's lock, so a Notification and a Stop that fire together see each other.
        let (turn, note, facts, plan) = ledger.exclusively { () -> ((date: Date, title: String?)?, String?, TurnFacts, NotificationPlan) in
            let turn = ledger.read(.turn, session: session)
            func sinceTurn(_ entry: TurnLedger.Entry) -> (date: Date, title: String?)? {
                guard let value = ledger.read(entry, session: session), let turn, value.date >= turn.date else { return nil }
                return value
            }
            let spoke = ledger.read(.spoke, session: session)
            let approval = ledger.read(.approval, session: session)
            let previous = sinceTurn(.announced).flatMap { entry -> TurnFacts.Announcement? in
                let parts = (entry.title ?? "").split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2, let loudness = Loudness(name: parts[0]) else { return nil }
                return TurnFacts.Announcement(seconds: now.timeIntervalSince(entry.date), loudness: loudness, event: parts[1])
            }
            let facts = TurnFacts(
                turnSeconds: turn.map { now.timeIntervalSince($0.date) },
                spokeDuringTurn: spoke.map { spoken in turn.map { spoken.date >= $0.date } ?? false } ?? false,
                approvalAnnouncedRecently: approval.map { now.timeIntervalSince($0.date) < approvalRepeatWindow } ?? false,
                sessionCommand: sinceTurn(.command)?.title, delegated: sinceTurn(.delegated) != nil,
                previousAnnouncement: previous)
            let triageBegan = DispatchTime.now().uptimeNanoseconds
            let plan = NotificationTriage.plan(for: event, facts: facts, settings: settings, now: now)
            triageNanoseconds = DispatchTime.now().uptimeNanoseconds - triageBegan
            if plan.loudness > .silent {
                if event.name == "PermissionRequest" { ledger.record(.approval, session: session, at: now) }
                ledger.record(.announced, session: session, at: now, title: "\(plan.loudness) \(event.name)")
            } else if event.name == "Notification", facts.approvalAnnouncedRecently, plan.loudness == .silent {
                ledger.remove(.approval, session: session)
            }
            if event.name == "Stop" || event.name == "StopFailure" {
                ledger.record(.turnEnd, session: session, at: now)
            }
            return (turn, sinceTurn(.note)?.title, facts, plan)
        }
        fields["triage_microseconds"] = tenths(Double(triageNanoseconds) / 1000)

        var text: String?
        var voice: String?
        // Set for a summary, which the daemon names only when its speaker is news, and tells briefly
        // while other threads are speaking.
        var speaker: String?
        var requestToPerson: String?
        var spoken: SpokenLineHistory.Entry?
        if plan.loudness == .speech {
            let name = SpeakerName.of(
                project: ProjectName.of(directory: event.workingDirectory), title: turn?.title,
                otherTitles: ledger.titlesOfSessions(
                    promptedSince: now.addingTimeInterval(-SpeakerName.activeSeconds), except: session))
            var summary: String?
            if plan.message == .completion {
                let result = TurnSummary.make(from: event.lastAssistantMessage, note: note)
                summary = result.line
                fields["line_source"] = result.source
                fields["summary_milliseconds"] = tenths(result.milliseconds)
                if let stretches = result.stretches { fields["stretches"] = stretches }
                if let withheld = result.withheld { fields["withheld"] = withheld }
                if !result.line.isEmpty { speaker = name }
                requestToPerson = result.request
                if !result.line.isEmpty || result.withheld != nil {
                    spoken = SpokenLineHistory.Entry(
                        date: now.timeIntervalSince1970, session: session, speaker: name, source: result.source,
                        line: result.line, withheld: result.withheld, stretches: result.stretches,
                        message: result.source == "agent_note" ? "" : event.lastAssistantMessage ?? "")
                }
            }
            text = NotificationText.compose(plan.message, speaker: name, summary: summary)
            let resolved = ProjectVoice.resolve(settings, directory: event.workingDirectory)
            voice = resolved.voice
            if let problem = resolved.problem {
                FileHandle.standardError.write(Data("tts-mcp hook: \(problem)\n".utf8))
                fields["voice_problem"] = problem
            }
        }

        fields["loudness"] = plan.loudness.description
        fields["urgent"] = plan.urgent
        fields["reason"] = plan.reason
        if let seconds = facts.turnSeconds { fields["turn_seconds"] = tenths(seconds) }
        if let text { fields["text"] = text }
        if let speaker { fields["speaker"] = speaker }
        if let requestToPerson { fields["request"] = requestToPerson }
        if let voice { fields["voice"] = voice }
        if dryRun { finish(true, fields) }

        var request: ServiceRequest
        switch plan.loudness {
        case .silent:
            exit(0)
        case .chime:
            request = ServiceRequest(command: .chime)
        case .speech:
            request = ServiceRequest(command: .speak, text: text, voice: voice)
            request.speaker = speaker
            request.requestToPerson = requestToPerson
            request.recordedInHistory = spoken != nil
            if case .approval = plan.message { request.permissionRequest = true }
        }
        request.priority = plan.urgent ? .urgent : .normal
        request.volume = ProcessInfo.processInfo.environment["TTS_MCP_VOLUME"].flatMap(Float.init)
        request.session = session
        do {
            // The hook runs in the foreground, so a stopped daemon may delay the agent only briefly.
            let reply = try ServiceClient.send(request, patience: 1)
            if !reply.ok { FileHandle.standardError.write(Data("tts-mcp hook: \(reply.error ?? "refused")\n".utf8)) }
            // Only a line the daemon took is one that could be heard.
            if reply.ok, let spoken { SpokenLineHistory().record(spoken) }
        } catch {
            FileHandle.standardError.write(Data("tts-mcp hook: \(error.localizedDescription)\n".utf8))
        }
        exit(0)
    }

    private static func loadSettings(_ fields: inout [String: Any]) -> NotificationSettings {
        let (settings, problem) = NotificationSettings.load()
        if let problem {
            FileHandle.standardError.write(Data("tts-mcp hook: settings ignored, \(problem)\n".utf8))
            fields["settings_problem"] = problem
        }
        return settings
    }

    /// What the daemon is told of the person's prompt. With `interrupt_on_prompt` off it still
    /// hears of it, since a reply makes its thread's held line stale either way.
    static func promptCommand(interruptOnPrompt: Bool) -> ServiceRequest.Command {
        interruptOnPrompt ? .interrupt : .cancelHeld
    }

    /// Tells a running daemon of a prompt. Never starts one: with no daemon nothing is playing or
    /// held.
    private static func reportPrompt(_ command: ServiceRequest.Command, session: String) -> String {
        var request = ServiceRequest(command: command)
        request.session = session
        do {
            guard let reply = try ServiceClient.sendIfRunning(request, patience: 1) else { return "no daemon running" }
            guard reply.ok else { return reply.error ?? "refused" }
            return "stopped \(reply.stopped ?? 0)"
        } catch {
            return error.localizedDescription
        }
    }

    /// A decimal value, so the JSON reads `7.5` rather than `7.4589999999999996`.
    private static func tenths(_ value: Double) -> Decimal { Decimal((value * 10).rounded()) / 10 }

    private static func finish(_ dryRun: Bool, _ fields: [String: Any]) -> Never {
        if dryRun { report(fields) }
        exit(0)
    }

    private static func report(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}

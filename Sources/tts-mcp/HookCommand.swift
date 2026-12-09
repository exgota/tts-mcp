import AgentHooks
import Darwin
import Foundation
import SpeechEngine

/// `tts-mcp hook`: one Claude Code hook event on standard input, announced through the daemon.
/// Triage is deterministic and runs in this short-lived process, so it costs the daemon nothing.
/// A prompt (`UserPromptSubmit`) also stops the alert that is playing, when a daemon is running.
/// Prints nothing and exits 0 whatever happens, so it never blocks or alters the agent.
/// `--dry-run` prints the decision as one JSON line and sends nothing to the daemon. It still keeps
/// the turn ledger, so a sequence of dry runs behaves like a session.
///
/// Hooks run in the foreground, because Claude Code kills background hooks when it exits, which
/// would lose the last announcement of a session. The whole hook takes about 30 ms. A summary from
/// the language model takes most of a second, so that one continues in a detached copy of this
/// process (`--detached`, in its own session) and the hook returns at once.
enum HookCommand {
    /// The Notification hook fires about six seconds after a PermissionRequest that was not answered.
    /// The first such repeat is silenced; a later prompt (a network request, say) is announced.
    static let approvalRepeatWindow: TimeInterval = 30
    static let ledgerRetention: TimeInterval = 2 * 24 * 3600

    static func run(_ arguments: [String]) -> Never {
        let dryRun = arguments.contains("--dry-run")
        let detached = arguments.contains("--detached")
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let event = HookEvent(json: input) else {
            if dryRun { report(["error": "not a hook event"]) }
            exit(0)
        }
        let now = Date()
        let ledger = TurnLedger()
        let session = event.sessionIdentifier
        var fields: [String: Any] = ["event": event.name]

        switch event.name {
        case "UserPromptSubmit":
            // Claude Code sends the title only with some prompts; keep the last one it sent.
            let title = event.sessionTitle ?? ledger.read(.turn, session: session)?.title
            ledger.record(.turn, session: session, at: now, title: title)
            if let command = SessionCommand.name(in: event.prompt) {
                ledger.record(.command, session: session, at: now, title: command)
                fields["command"] = command
            }
            ledger.removeEntries(olderThan: ledgerRetention, now: now)
            fields["recorded"] = "turn start"
            if loadSettings(&fields).interruptOnPrompt {
                fields["interrupt"] = dryRun ? "not sent in a dry run" : interrupt(session: session)
            }
            finish(dryRun, fields)
        case "PostToolUse":
            ledger.record(.spoke, session: session, at: now)
            finish(dryRun, fields.merging(["recorded": "speak call"]) { $1 })
        default:
            break
        }

        let settings = loadSettings(&fields)
        var triageNanoseconds: UInt64 = 0
        // Under the ledger's lock, so a Notification and a Stop that fire together see each other.
        let (turn, facts, plan) = ledger.exclusively { () -> ((date: Date, title: String?)?, TurnFacts, NotificationPlan) in
            let turn = ledger.read(.turn, session: session)
            func sinceTurn(_ entry: TurnLedger.Entry) -> (date: Date, title: String?)? {
                guard let value = ledger.read(entry, session: session), let turn, value.date >= turn.date else { return nil }
                return value
            }
            let spoke = ledger.read(.spoke, session: session)
            let approval = ledger.read(.approval, session: session)
            // The detached copy repeats a decision its parent already made and recorded.
            let previous = detached ? nil : sinceTurn(.announced).flatMap { entry -> TurnFacts.Announcement? in
                let parts = (entry.title ?? "").split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2, let loudness = Loudness(name: parts[0]) else { return nil }
                return TurnFacts.Announcement(seconds: now.timeIntervalSince(entry.date), loudness: loudness, event: parts[1])
            }
            let facts = TurnFacts(
                turnSeconds: turn.map { now.timeIntervalSince($0.date) },
                spokeDuringTurn: spoke.map { spoken in turn.map { spoken.date >= $0.date } ?? false } ?? false,
                approvalAnnouncedRecently: approval.map { now.timeIntervalSince($0.date) < approvalRepeatWindow } ?? false,
                sessionCommand: sinceTurn(.command)?.title, previousAnnouncement: previous)
            let triageBegan = DispatchTime.now().uptimeNanoseconds
            let plan = NotificationTriage.plan(for: event, facts: facts, settings: settings, now: now)
            triageNanoseconds = DispatchTime.now().uptimeNanoseconds - triageBegan
            if !detached, plan.loudness > .silent {
                if event.name == "PermissionRequest" { ledger.record(.approval, session: session, at: now) }
                ledger.record(.announced, session: session, at: now, title: "\(plan.loudness) \(event.name)")
            } else if event.name == "Notification", facts.approvalAnnouncedRecently, plan.loudness == .silent {
                ledger.remove(.approval, session: session)
            }
            return (turn, facts, plan)
        }
        fields["triage_microseconds"] = tenths(Double(triageNanoseconds) / 1000)

        if plan.loudness == .speech, plan.message == .completion, settings.summarizer == .foundationModels,
           !dryRun, !detached, continueDetached(input) {
            exit(0)
        }

        var text: String?
        var voice: String?
        if plan.loudness == .speech {
            var project = ProjectName.of(directory: event.workingDirectory)
            if let title = turn?.title, title.split(separator: " ").count <= 6 {
                project = project.map { "\($0), \(title)" } ?? title
            }
            var summary: String?
            if plan.message == .completion {
                let result = TurnSummary.make(from: event.lastAssistantMessage, settings: settings)
                summary = result.line
                fields["summarizer"] = result.source
                fields["summary_milliseconds"] = tenths(result.milliseconds)
            }
            text = NotificationText.compose(plan.message, project: project, summary: summary)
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
        }
        request.priority = plan.urgent ? .urgent : .normal
        request.volume = ProcessInfo.processInfo.environment["TTS_MCP_VOLUME"].flatMap(Float.init)
        request.session = session
        // The detached summary took about a second; a prompt in that time makes it stale.
        if detached, let latest = ledger.read(.turn, session: session), latest.date > (turn?.date ?? .distantPast) {
            exit(0)
        }
        do {
            // The hook runs in the foreground, so a stopped daemon may delay the agent only briefly.
            let reply = try ServiceClient.send(request, patience: 1)
            if !reply.ok { FileHandle.standardError.write(Data("tts-mcp hook: \(reply.error ?? "refused")\n".utf8)) }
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

    /// Asks a running daemon to stop what this prompt makes obsolete. Never starts one: with no
    /// daemon nothing is playing.
    private static func interrupt(session: String) -> String {
        var request = ServiceRequest(command: .interrupt)
        request.session = session
        do {
            guard let reply = try ServiceClient.sendIfRunning(request, patience: 1) else { return "no daemon running" }
            guard reply.ok else { return reply.error ?? "refused" }
            return "stopped \(reply.stopped ?? 0)"
        } catch {
            return error.localizedDescription
        }
    }

    /// Starts `tts-mcp hook --detached` in a new session with the same event on its standard input.
    private static func continueDetached(_ input: Data) -> Bool {
        guard let executable = Bundle.main.executablePath else { return false }
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { return false }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, descriptors[0], 0)
        if descriptors[0] != 0 { posix_spawn_file_actions_addclose(&actions, descriptors[0]) }
        posix_spawn_file_actions_addclose(&actions, descriptors[1])
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let arguments = [executable, "hook", "--detached"].map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        var child: pid_t = 0
        let status = posix_spawn(&child, executable, &actions, &attributes, arguments, environ)
        close(descriptors[0])
        defer { close(descriptors[1]) }
        guard status == 0 else { return false }
        signal(SIGPIPE, SIG_IGN)
        return input.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptors[1], buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else { return false }
                offset += written
            }
            return true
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

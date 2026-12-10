import AgentHooks
import Foundation
import SpeechEngine

/// The stdio half that each agent runs: newline-delimited JSON-RPC that forwards to the daemon.
struct ModelContextProtocolServer {
    private static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let instructions =
        "Spoken notifications on this Mac. Call speak for short updates the person wants to hear "
        + "away from the screen: a finished task, a failure, or a blocking question. "
        + "Lead with the project or task name (\"In billing API, tests passed.\") so parallel agents are easy to tell apart. "
        + "For the result of a long turn, pass when \"turn_end\" instead and leave the name out."

    /// How long a PostToolUse hook has to take a line left for the end of the turn. The hook runs
    /// within milliseconds of the tool's result; with no hook installed nobody takes it.
    private static let noteClaimSeconds = 3.0

    private static let tools: [[String: Any]] = [
        [
            "name": "speak",
            "title": "Speak a notification",
            "description":
                "Say a short alert aloud on this Mac's current headphones or speakers. Returns at once; "
                + "alerts from parallel agents are queued and played one at a time. "
                + "Write 1–2 short sentences of plain spoken English starting with the project or task name "
                + "(\"In billing API, tests passed.\"). Spell out identifiers the way you say them "
                + "(\"pull request twelve\", \"version one point two\"). Leave out code, URLs, file paths, hashes, and markdown.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string", "minLength": 1, "maxLength": SpeechSynthesizer.characterLimit,
                        "description": "What to say, in natural spoken English.",
                    ],
                    "priority": [
                        "type": "string", "enum": ["normal", "urgent"], "default": "normal",
                        "description": "urgent only when the person must act now: it jumps the queue and sounds sharper.",
                    ],
                    "voice": [
                        "type": "string",
                        "description": "Optional. Default: the project's voice from the person's settings, else their chosen voice. "
                            + "A blend is written like af_heart:0.6+af_bella:0.4.",
                    ],
                    "speed": [
                        "type": "number", "minimum": 0.5, "maximum": 2.0,
                        "description": "Optional speaking rate. Default 1.05.",
                    ],
                    "when": [
                        "type": "string", "enum": ["now", "turn_end"], "default": "now",
                        "description": "now speaks at once. turn_end leaves the line for when this turn ends: it is "
                            + "spoken in place of the automatic summary, and only if the turn ran long enough to be "
                            + "announced, so a short turn stays quiet. Use turn_end for the result of the turn, in "
                            + "one or two short sentences without the project name, which is added when needed.",
                    ],
                ],
                "required": ["text"],
                "additionalProperties": false,
            ],
            "annotations": ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": false],
        ],
        [
            "name": "tts_status",
            "title": "Speech service status",
            "description": "Report whether the speech service is ready, how many alerts are waiting, "
                + "the current output device and the installed voices.",
            "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false],
            "annotations": ["readOnlyHint": true, "openWorldHint": false],
        ],
    ]

    func run() {
        signal(SIGPIPE, SIG_IGN)
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty else { continue }
            guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "parse error"]])
                continue
            }
            // Notifications and responses carry nothing to answer.
            guard let identifier = message["id"], let method = message["method"] as? String else { continue }
            let parameters = message["params"] as? [String: Any] ?? [:]
            var response: [String: Any] = ["jsonrpc": "2.0", "id": identifier]
            switch method {
            case "initialize":
                let requested = parameters["protocolVersion"] as? String ?? ""
                response["result"] = [
                    "protocolVersion": Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0],
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "tts-mcp", "version": ServiceConfiguration.version],
                    "instructions": Self.instructions,
                ]
            case "ping":
                response["result"] = [String: Any]()
            case "tools/list":
                response["result"] = ["tools": Self.tools]
            case "tools/call":
                let name = parameters["name"] as? String ?? ""
                let arguments = parameters["arguments"] as? [String: Any] ?? [:]
                let outcome = call(name, arguments)
                response["result"] = [
                    "content": [["type": "text", "text": outcome.text]], "isError": outcome.failed,
                ]
            default:
                response["error"] = ["code": -32601, "message": "method not found: \(method)"]
            }
            send(response)
        }
    }

    private func call(_ name: String, _ arguments: [String: Any]) -> (text: String, failed: Bool) {
        do {
            switch name {
            case "speak":
                guard let text = arguments["text"] as? String else { return ("text is required", true) }
                var request = ServiceRequest(command: .speak, text: text)
                // Playback gain set by whoever launches this server, not by the calling agent.
                request.volume = ProcessInfo.processInfo.environment["TTS_MCP_VOLUME"].flatMap(Float.init)
                request.voice = arguments["voice"] as? String
                if request.voice == nil {
                    // Claude Code starts this server in the session's folder, so the project's voice
                    // tells the person which project spoke.
                    request.voice = ProjectVoice.resolve(
                        NotificationSettings.load().settings, directory: FileManager.default.currentDirectoryPath).voice
                }
                request.speed = (arguments["speed"] as? NSNumber)?.floatValue
                if let priority = arguments["priority"] as? String {
                    guard let value = AlertPriority(rawValue: priority) else {
                        return ("priority must be normal or urgent", true)
                    }
                    request.priority = value
                }
                switch arguments["when"] as? String ?? "now" {
                case "now":
                    break
                case "turn_end":
                    return leaveForTurnEnd(text, otherwise: request)
                default:
                    return ("when must be now or turn_end", true)
                }
                let reply = try ServiceClient.send(request)
                guard reply.ok, let ahead = reply.ahead else { return (reply.error ?? "refused", true) }
                return (ahead == 0 ? "Speaking now." : "Queued behind \(ahead) alert\(ahead == 1 ? "" : "s").", false)
            case "tts_status":
                let reply = try ServiceClient.send(ServiceRequest(command: .status))
                guard var status = reply.status else { return (reply.error ?? "no status", true) }
                status.recent = Array(status.recent.suffix(5))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                return (String(decoding: try encoder.encode(status), as: UTF8.self), false)
            default:
                return ("unknown tool: \(name)", true)
            }
        } catch {
            return ("speech service unavailable: \(error.localizedDescription)", true)
        }
    }

    /// Leaves `text` for the Stop hook, which decides whether the turn is announced. This server
    /// cannot tell which session called it or whether the hooks are installed, so the PostToolUse
    /// hook takes the line by removing a marker. If the marker is still there after
    /// `noteClaimSeconds`, no hook will speak the line and it is spoken now.
    private func leaveForTurnEnd(_ text: String, otherwise request: ServiceRequest) -> (text: String, failed: Bool) {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return ("text has nothing to say", true) }
        let ledger = TurnLedger()
        ledger.recordPendingNote(text, at: Date())
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.noteClaimSeconds) {
            if ledger.claimPendingNote(text) { _ = try? ServiceClient.send(request) }
        }
        return ("Noted. It is spoken when this turn ends, if the turn ran long enough to be announced.", false)
    }

    private func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        else { return }
        data.append(0x0A)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
}

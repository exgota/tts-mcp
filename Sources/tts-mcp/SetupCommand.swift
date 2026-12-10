import AgentHooks
import Darwin
import Foundation
import SpeechEngine

/// `tts-mcp setup`: choose the voice and the volume by ear, and connect the agents found on this Mac.
///
///     tts-mcp setup                         asks, in a terminal
///     tts-mcp setup --voice NAME --volume N  sets without asking, for a script or an agent
///
/// Both values go to the settings file (`voice`, `volume`), which the daemon reads for every alert.
enum SetupCommand {
    static let sample = "This is how a finished turn will sound."
    static let usage = """
        tts-mcp setup                          choose the voice and the volume by ear, in a terminal,
                                               then connect the agents found on this Mac
        tts-mcp setup --voice NAME --volume N  set either without asking (volume from 0 to 1)

        """

    static func run(_ arguments: [String]) {
        if arguments.contains("--help") || arguments.contains("-h") { return print(usage, terminator: "") }
        // A settings file with a mistake is ignored whole, so nothing here would mean what it shows.
        let (settings, problem) = NotificationSettings.load()
        if let problem { fail("the settings file is not in use: \(problem). Correct it and run setup again.") }

        var remaining = arguments[...]
        var changes: [String: Any?] = [:]
        while let argument = remaining.popFirst() {
            guard argument == "--voice" || argument == "--volume" else { fail("unknown setup argument '\(argument)'\n\(usage)") }
            guard let value = remaining.popFirst() else { fail("\(argument) needs a value") }
            if argument == "--voice" { changes["voice"] = checkedVoice(value) } else { changes["volume"] = checkedVolume(value) }
        }
        if !changes.isEmpty {
            save(changes)
        } else if isatty(STDIN_FILENO) == 1 {
            ask(settings)
        } else {
            print("voice: \(settings.voice ?? SpeechSynthesizer.defaultVoice)")
            print("volume: \(number(settings.volume ?? 1))")
            print("Change them with: tts-mcp setup --voice NAME --volume N  (voices: \(voices().joined(separator: ", ")))")
        }
    }

    private static func ask(_ settings: NotificationSettings) {
        let names = voices()
        var voice = settings.voice ?? SpeechSynthesizer.defaultVoice
        if !SpeechSynthesizer.isValid(voice: voice, among: names) {
            print("The voice in the settings, \(voice), is not installed; \(SpeechSynthesizer.defaultVoice) is used instead.")
            voice = SpeechSynthesizer.defaultVoice
        }
        var volume = settings.volume ?? 1

        print("Voice. Type a number to hear one, or press Return to keep \(voice).")
        print(names.enumerated().map { "  \($0.offset + 1) \($0.element)" }.joined())
        while let answer = answer(), !answer.isEmpty {
            guard let choice = Int(answer), names.indices.contains(choice - 1) else {
                print("Type a number from 1 to \(names.count).")
                continue
            }
            voice = names[choice - 1]
            play(voice: voice, volume: volume)
            print("\(voice). Another number to compare, or Return to keep it.")
        }

        print("Volume. Type a number from 0 to 1 to hear it, or press Return to keep \(number(volume)).")
        while let answer = answer(), !answer.isEmpty {
            guard let value = Double(answer), (0...1).contains(value) else {
                print("Type a number from 0 to 1, such as 0.6.")
                continue
            }
            volume = value
            play(voice: voice, volume: volume)
            print("\(number(volume)). Another number to compare, or Return to keep it.")
        }
        save(["voice": voice, "volume": decimal(volume)])

        print("\nAgents on this Mac:")
        let present = AgentConnection.all.filter(\.isPresent)
        if present.isEmpty { print("  None found. Run setup again after installing Claude Code or Codex.") }
        for agent in present { connect(agent) }
    }

    private static func connect(_ agent: AgentConnection) {
        if agent.hasHooks {
            print("  \(agent.name): the hooks are in \(agent.hooksFile.path).")
        } else {
            print("  \(agent.name): no hooks yet. Add them to \(agent.hooksFile.path)? [y/N]")
            guard let answer = answer(), answer.lowercased().hasPrefix("y") else { return }
            guard agent.addHooks() else {
                return print("  Could not add them. From the source folder, run: Scripts/install_hooks.py --agent \(agent.identifier)")
            }
        }
        if let approval = agent.approval { print("  \(approval)") }
        print("  The speak tool, if it is not added yet: \(agent.speakToolCommand)")
    }

    private static func save(_ changes: [String: Any?]) {
        do {
            try NotificationSettings.update(changes)
            let names = changes.keys.sorted().joined(separator: " and ")
            print("Saved \(names) to \(NotificationSettings.defaultURL.path)")
        } catch {
            fail("\(error)")
        }
    }

    /// Plays the sample and says so when it was not heard as words: the guards that keep alerts
    /// quiet during a call, a Focus or quiet hours apply to it too.
    private static func play(voice: String, volume: Double) {
        var request = ServiceRequest(command: .speak, text: sample, voice: voice)
        request.volume = Float(volume)
        do {
            let reply = try ServiceClient.send(request)
            guard reply.ok, let identifier = reply.identifier else {
                return print("That was not played: \(reply.error ?? "the service refused").")
            }
            guard let record = outcome(of: identifier) else { return }
            if record.finishedAt == nil {
                print("The words are waiting: \(record.guardReason ?? "the microphone is in use"). "
                    + "They play if the microphone is free within 2 minutes. The choice is still kept.")
            } else if let error = record.error {
                print("That was not played: \(error).")
            } else if record.loudness != "speech" {
                let heard = record.loudness == "chime" ? "Only the chime played" : "Nothing played"
                print("\(heard): \(record.guardReason ?? "an alert guard is on"). The choice is still kept.")
            }
        } catch {
            print("That was not played: \(error.localizedDescription).")
        }
    }

    /// The record of an alert once it has finished or its words are held for the microphone, or nil
    /// when the daemon does not say in time.
    private static func outcome(of identifier: Int) -> AlertRecord? {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let status = (try? ServiceClient.send(ServiceRequest(command: .status)))?.status
            if let record = status?.held.last(where: { $0.identifier == identifier }) { return record }
            if let record = status?.recent.last(where: { $0.identifier == identifier }), record.finishedAt != nil {
                return record
            }
            usleep(150_000)
        }
        return nil
    }

    /// One typed line. At the end of input (Control-D) setup stops and saves nothing more.
    private static func answer() -> String? {
        print("> ", terminator: "")
        fflush(stdout)
        guard let line = readLine() else {
            print("\nStopped. Nothing more was changed.")
            exit(0)
        }
        return line.trimmingCharacters(in: .whitespaces)
    }

    private static func voices() -> [String] {
        let folder = ServiceConfiguration.modelDirectory.appendingPathComponent("voices").path
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }.sorted()
    }

    private static func checkedVoice(_ voice: String) -> String {
        let names = voices()
        guard SpeechSynthesizer.isValid(voice: voice, among: names) else {
            fail("voice '\(voice)' is not installed; installed: \(names.joined(separator: ", "))")
        }
        return voice
    }

    private static func checkedVolume(_ text: String) -> NSDecimalNumber {
        guard let value = Double(text), (0...1).contains(value) else { fail("volume must be a number from 0 to 1") }
        return decimal(value)
    }

    private static func decimal(_ value: Double) -> NSDecimalNumber { NSDecimalNumber(string: number(value)) }

    private static func number(_ value: Double) -> String { String(format: "%g", value) }
}

/// An agent program whose lifecycle hooks `tts-mcp hook` can read, and where it keeps them.
struct AgentConnection {
    var name: String
    /// What `Scripts/install_hooks.py --agent` calls it.
    var identifier: String
    var hooksFile: URL
    var speakToolCommand: String
    /// What the agent asks of the person before it runs a hook, when it asks anything.
    var approval: String?

    static var all: [AgentConnection] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        let claude = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
        let codex = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
        return [
            AgentConnection(
                name: "Claude Code", identifier: "claude", hooksFile: claude.appendingPathComponent("settings.json"),
                speakToolCommand: #"claude mcp add --scope user tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp"#),
            AgentConnection(
                name: "Codex", identifier: "codex", hooksFile: codex.appendingPathComponent("hooks.json"),
                speakToolCommand: #"codex mcp add tts-mcp -- "$HOME/.local/bin/tts-mcp" mcp"#,
                approval: "Codex runs a hook only after you approve it: open Codex and type /hooks."),
        ]
    }

    var isPresent: Bool { FileManager.default.fileExists(atPath: hooksFile.deletingLastPathComponent().path) }

    /// Whether the hooks file runs `tts-mcp hook` when a turn ends, by the rule
    /// `Scripts/install_hooks.py` knows its own entries by: a program named tts-mcp with `hook`
    /// as its first argument.
    var hasHooks: Bool {
        guard let data = FileManager.default.contents(atPath: hooksFile.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = object["hooks"] as? [String: Any], let groups = events["Stop"] as? [[String: Any]]
        else { return false }
        return groups.contains { group in
            ((group["hooks"] as? [[String: Any]]) ?? []).contains { handler in
                let words = (handler["command"] as? String ?? "").replacingOccurrences(of: "\"", with: "")
                    .split(separator: " ")
                return words.count >= 2 && words[0].split(separator: "/").last == "tts-mcp" && words[1] == "hook"
            }
        }
    }

    /// Runs the installer the service install left beside the models. It edits the file in place,
    /// keeps everything else in it and saves the previous file beside it.
    func addHooks() -> Bool {
        let script = ServiceConfiguration.dataDirectory.appendingPathComponent("install_hooks.py")
        guard FileManager.default.fileExists(atPath: script.path) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script.path, "--agent", identifier, "--settings", hooksFile.path]
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

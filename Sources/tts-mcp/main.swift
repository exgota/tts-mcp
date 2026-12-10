import Foundation
import SpeechEngine

let usage = """
    tts-mcp \(ServiceConfiguration.version): spoken notifications with Kokoro-82M

      tts-mcp [mcp]     serve the Model Context Protocol on stdio
      tts-mcp daemon    run the speech service (normally started by launchd)
      tts-mcp say [--urgent] [--voice NAME] [--speed N] [--output FILE.wav] TEXT
      tts-mcp status    print the service state
      tts-mcp setup [--voice NAME] [--volume N]
                        choose the voice and the volume (0 to 1) by ear and connect the
                        agents on this Mac; with a value, set it without asking
      tts-mcp history [COUNT] | --reject [NAME] [--because TEXT] | --replay
                        the lines finished turns sent to be spoken, and those given
                        up while the microphone was in use, newest first; --reject
                        keeps one (the latest finished turn's, or by the name the
                        list shows) as wrong with its message, --replay shows what
                        the rules say for the rejected ones today
      tts-mcp hook [--dry-run]
                        announce one hook event of Claude Code or Codex read from
                        standard input (see Scripts/install_hooks.py); --dry-run prints
                        the decision and plays nothing (the turn ledger is still kept)

    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("tts-mcp: \(message)\n".utf8))
    exit(1)
}

func say(_ arguments: [String]) throws {
    var request = ServiceRequest(command: .speak)
    var output: String?
    var words: [String] = []
    var remaining = arguments[...]
    func value(for flag: String) -> String {
        guard let next = remaining.popFirst() else { fail("\(flag) needs a value") }
        return next
    }
    while let argument = remaining.popFirst() {
        switch argument {
        case "--urgent": request.priority = .urgent
        case "--voice": request.voice = value(for: argument)
        case "--speed": request.speed = Float(value(for: argument))
        case "--output": output = value(for: argument)
        default: words.append(argument)
        }
    }
    guard !words.isEmpty else { fail("nothing to say; pass text after 'say'") }
    request.text = words.joined(separator: " ")
    request.volume = ProcessInfo.processInfo.environment["TTS_MCP_VOLUME"].flatMap(Float.init)

    if let output {
        // Renders in this process, without the daemon, and plays nothing.
        let synthesizer = try SpeechSynthesizer(
            modelDirectory: ServiceConfiguration.modelDirectory, lexiconURL: ServiceConfiguration.lexiconURL)
        let rendered = try synthesizer.render(
            SpeechRequest(
                text: request.text!, voice: request.voice, speed: request.speed,
                priority: request.priority ?? .normal))
        try WaveFile.write(rendered.samples, to: URL(fileURLWithPath: output))
        return
    }
    let reply = try ServiceClient.send(request)
    guard reply.ok else { fail(reply.error ?? "daemon refused request") }
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first ?? "mcp" {
    case "mcp":
        ModelContextProtocolServer().run()
    case "daemon":
        try Daemon().run()
    case "say":
        try say(Array(arguments.dropFirst()))
    case "hook":
        HookCommand.run(Array(arguments.dropFirst()))
    case "setup":
        SetupCommand.run(Array(arguments.dropFirst()))
    case "history":
        HistoryCommand.run(Array(arguments.dropFirst()))
    case "status":
        let reply = try ServiceClient.send(ServiceRequest(command: .status))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(reply.status), as: UTF8.self))
    case "version", "--version":
        print(ServiceConfiguration.version)
    case "help", "--help", "-h":
        print(usage, terminator: "")
    default:
        fail("unknown command '\(arguments[0])'\n\(usage)")
    }
} catch {
    fail(error.localizedDescription)
}

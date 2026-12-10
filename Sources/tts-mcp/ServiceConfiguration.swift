import Foundation
import SpeechEngine

enum ServiceConfiguration {
    static let version = "1.4.1"
    static let agentLabel = "local.tts_mcp.daemon"
    /// Alerts waiting to play. A request beyond this is refused, never silently discarded.
    static let queueLimit = 100

    private static let home = FileManager.default.homeDirectoryForCurrentUser

    static let dataDirectory: URL =
        ProcessInfo.processInfo.environment["TTS_MCP_DATA_DIRECTORY"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent(".local/share/tts-mcp")
    static let modelDirectory = dataDirectory.appendingPathComponent("models")
    static let socketPath = dataDirectory.appendingPathComponent("tts.sock").path
    static let lockPath = dataDirectory.appendingPathComponent("daemon.lock").path
    static let logURL = dataDirectory.appendingPathComponent("daemon.log")
    static let lexiconURL = home.appendingPathComponent(".config/tts-mcp/lexicon.json")
    /// Where Core ML keeps the programs it compiles for this process, one folder per macOS build.
    static let compileCacheDirectory = home.appendingPathComponent(
        "Library/Caches/tts-mcp/com.apple.e5rt.e5bundlecache")
}

struct ServiceRequest: Codable {
    /// `chime` plays the priority's chime with no words after it. `interrupt` is a new prompt in
    /// `session`: it stops and clears the alerts that prompt makes obsolete (`PromptInterruption`).
    /// `cancelHeld` is the same prompt with `interrupt_on_prompt` off: it drops only that session's
    /// lines whose words wait for the microphone.
    enum Command: String, Codable { case speak, chime, status, interrupt, cancelHeld }
    var command: Command
    var text: String?
    var voice: String?
    var speed: Float?
    var priority: AlertPriority?
    /// Playback gain from 0 to 1. Not exposed to agents; the benchmark uses 0 to stay silent.
    var volume: Float?
    /// The Claude Code session an alert belongs to, from the hooks; nil for `speak` and `say`.
    var session: String?
    /// The thread or project a summary is from. The daemon says it before the text when the
    /// speaker changed since the last spoken alert (`SpeakerName`).
    var speaker: String?
    /// Set for a finished turn's summary: what it asks of the person, empty when it asks nothing.
    /// With it the daemon can tell the turn briefly while other threads are speaking
    /// (`CombinedAnnouncement`).
    var requestToPerson: String?
    /// An approval request, which stays true after a reply: a prompt does not remove it while its
    /// words are held for the microphone.
    var permissionRequest: Bool?
    /// The hook records this line in the history itself, so the daemon does not when it gives it up.
    var recordedInHistory: Bool?
    /// Whether a Focus is on, as the client read it. macOS keeps the Focus state where a launchd
    /// agent may not read it ("Operation not permitted"), while the agent processes that run the
    /// clients may; `ServiceClient` fills it in.
    var focusActive: Bool?
}

struct ServiceReply: Codable {
    var ok: Bool
    var error: String?
    var identifier: Int?
    var ahead: Int?
    var status: ServiceStatus?
    /// `interrupt`: alerts stopped while playing or removed while waiting.
    var stopped: Int?
}

struct AlertRecord: Codable {
    var identifier: Int
    var priority: AlertPriority
    var characters: Int
    var enqueuedAt: Double
    var startedAt: Double?
    var finishedAt: Double?
    var synthesisMilliseconds: Double?
    var stages: String?
    var audioSeconds: Double?
    var playbackAttempts: Int?
    var outputDevice: String?
    var error: String?
    var session: String?
    var voice: String?
    /// What was played after the silence guards: speech, chime or silent.
    var loudness: String?
    /// Why the guards made it quieter than asked.
    var guardReason: String?
    /// For spoken words: whether other audio was turned down for them, or why not.
    var ducking: String?
    /// A new prompt stopped it while it played or removed it while it waited.
    var interrupted: Bool?
    /// When its words were held because the microphone was in use.
    var heldAt: Double?
    /// It was told in one line with other finished turns; this is the alert that spoke the line.
    var combinedInto: Int?
}

struct ServiceStatus: Codable {
    var version: String
    var processIdentifier: Int32
    var state: String
    var uptimeSeconds: Double
    var queued: Int
    /// Alerts whose chime has played and whose words wait for the microphone.
    var held: [AlertRecord]
    var speaking: Bool
    var completed: Int
    var failed: Int
    var interrupted: Int
    var footprintBytes: UInt64
    var peakFootprintBytes: UInt64
    var outputDevice: String?
    var voices: [String]
    var listening: ListeningSnapshot
    var recent: [AlertRecord]
}

/// What the silence guards would see now, read for every status request.
struct ListeningSnapshot: Codable {
    /// on, off, or unknown when neither the asking client nor the daemon can read the Focus state.
    var focus: String
    /// Apps recording from the microphone, exempt or not.
    var microphoneInUseBy: [String]
    var headphones: Bool?
}

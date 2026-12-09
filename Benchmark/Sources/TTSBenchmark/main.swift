import Foundation

let usage = """
    usage: TTSBenchmark <command>

      render <prompts.json> <wav-directory> [--voice NAME] [--speed N] [--no-chime]
      score <prompts.json> <wav-directory> [report.json]     word error rate (G3)
      transcribe <wav>...
      phonemes <text>...                                     how a text will be said
      latency [runs]                                         warm synthesis in process (G1)
      residency [idle-seconds]                               memory by step, larger bucket reload cost
      idle [seconds...]                                      first alert after each quiet spell
      churn [renders]                                        larger bucket loading and unloading under load
      capture <prompts.json> <directory> [count]             inputs for the FP32 reference (G3)
      calls [runs] [idle-seconds]                            installed service timing (G1, G2)
      burst [agents]                                         simultaneous agents (G4)
      recovery [rounds]                                      kill -9 (G5)
      devices                                                output device changes (G5)
      soak [minutes]                                         (G5)
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}
func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}
let voice = option("--voice")
let speed = option("--speed").flatMap(Float.init)
let noChime = flag("--no-chime")

func positional(_ index: Int, default fallback: Double) -> Double {
    index < arguments.count ? Double(arguments[index]) ?? fallback : fallback
}
func url(_ index: Int) -> URL {
    guard index < arguments.count else { fail(usage) }
    return URL(fileURLWithPath: arguments[index])
}

switch arguments.first {
case "render":
    try EngineChecks.render(
        prompts: try Prompt.load(url(1)), directory: url(2), voice: voice, speed: speed, chime: !noChime)
case "score":
    let prompts = try Prompt.load(url(1))
    let oracle = try TranscriptionOracle(modelDirectory: try await TranscriptionOracle.modelDirectory())
    let result = try await scoreSuite(prompts: prompts, directory: url(2), oracle: oracle)
    printSuite(result, prompts: prompts)
    if arguments.count > 3 { try JSONEncoder().encode(result).write(to: url(3)) }
case "transcribe":
    let oracle = try TranscriptionOracle(modelDirectory: try await TranscriptionOracle.modelDirectory())
    for path in arguments.dropFirst() {
        print("\(path): \(try await oracle.transcribe(URL(fileURLWithPath: path)))")
    }
case "phonemes":
    try EngineChecks.phonemes(Array(arguments.dropFirst()))
case "latency":
    try EngineChecks.latency(runs: Int(positional(1, default: 20)))
case "residency":
    try EngineChecks.residency(idleSeconds: positional(1, default: 70))
case "churn":
    try EngineChecks.churn(rounds: Int(positional(1, default: 150)))
case "idle":
    try EngineChecks.afterIdle(gaps: arguments.dropFirst().compactMap(Double.init))
case "capture":
    try EngineChecks.capture(prompts: try Prompt.load(url(1)), directory: url(2), limit: Int(positional(3, default: 8)))
case "calls":
    try ServiceChecks.calls(runs: Int(positional(1, default: 20)), idleSeconds: Int(positional(2, default: 0)))
case "burst":
    try ServiceChecks.burst(agents: Int(positional(1, default: 10)))
case "recovery":
    try ServiceChecks.recovery(rounds: Int(positional(1, default: 6)))
case "devices":
    try ServiceChecks.devices()
case "soak":
    try ServiceChecks.soak(minutes: positional(1, default: 10))
default:
    fail(usage)
}

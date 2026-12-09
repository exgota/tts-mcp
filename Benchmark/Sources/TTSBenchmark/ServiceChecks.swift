import CoreAudio
import Darwin
import Foundation

/// Checks against the installed service through its public surfaces: the MCP server over stdio,
/// the socket and launchd. Every alert sent from here plays at volume zero. `TTS_BENCHMARK_BINARY`
/// and `TTS_MCP_DATA_DIRECTORY` point the calls and burst checks at another build and its daemon.
enum ServiceChecks {
    static let environment = ProcessInfo.processInfo.environment
    static let binary = environment["TTS_BENCHMARK_BINARY"].map { URL(fileURLWithPath: $0) }
        ?? EngineChecks.home.appendingPathComponent(".local/bin/tts-mcp")
    static let dataDirectory = environment["TTS_MCP_DATA_DIRECTORY"]
        ?? EngineChecks.home.appendingPathComponent(".local/share/tts-mcp").path
    static let socketPath = URL(fileURLWithPath: dataDirectory).appendingPathComponent("tts.sock").path

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// One agent's connection: a `tts-mcp` child process speaking JSON-RPC on stdio.
    final class Session {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private var buffer = Data()
        private var nextIdentifier = 1

        init() throws {
            process.executableURL = ServiceChecks.binary
            process.environment = [
                "HOME": EngineChecks.home.path, "TTS_MCP_VOLUME": "0", "TTS_MCP_DATA_DIRECTORY": dataDirectory,
            ]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            _ = try request("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any]])
        }

        deinit {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }

        func request(_ method: String, _ parameters: [String: Any]) throws -> (result: [String: Any], milliseconds: Double) {
            let message: [String: Any] = [
                "jsonrpc": "2.0", "id": nextIdentifier, "method": method, "params": parameters,
            ]
            nextIdentifier += 1
            var data = try JSONSerialization.data(withJSONObject: message)
            data.append(0x0A)
            let began = DispatchTime.now()
            try input.fileHandleForWriting.write(contentsOf: data)
            while !buffer.contains(0x0A) {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { throw Failure("server closed its output") }
                buffer.append(chunk)
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e6
            let end = buffer.firstIndex(of: 0x0A)!
            let line = buffer[buffer.startIndex..<end]
            let response = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            buffer = Data(buffer[(end + 1)...])
            guard let result = response?["result"] as? [String: Any] else {
                throw Failure("no result: \(String(describing: response))")
            }
            return (result, elapsed)
        }

        func speak(_ text: String, priority: String = "normal") throws -> Double {
            let reply = try request("tools/call", ["name": "speak", "arguments": ["text": text, "priority": priority]])
            guard reply.result["isError"] as? Bool == false else { throw Failure("speak refused: \(reply.result)") }
            return reply.milliseconds
        }
    }

    // MARK: - Daemon state

    /// Asks the socket directly, so nothing here can start the daemon on its behalf.
    static func status() -> [String: Any]? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let message = Array("{\"command\":\"status\"}\n".utf8)
        guard write(descriptor, message, message.count) == message.count else { return nil }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while data.last != 0x0A {
            let count = read(descriptor, &chunk, chunk.count)
            guard count > 0 else { return nil }
            data.append(contentsOf: chunk[..<count])
        }
        let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return reply?["status"] as? [String: Any]
    }

    struct Record {
        let identifier: Int
        let priority: String
        let enqueuedAt, startedAt, finishedAt, synthesisMilliseconds: Double
        let playbackAttempts: Int
        let outputDevice: String
        let error: String?
    }

    static func records(after identifier: Int) -> [Record] {
        let recent = status()?["recent"] as? [[String: Any]] ?? []
        return recent.compactMap { entry in
            guard let found = entry["identifier"] as? Int, found > identifier else { return nil }
            return Record(
                identifier: found, priority: entry["priority"] as? String ?? "",
                enqueuedAt: entry["enqueuedAt"] as? Double ?? 0, startedAt: entry["startedAt"] as? Double ?? 0,
                finishedAt: entry["finishedAt"] as? Double ?? 0,
                synthesisMilliseconds: entry["synthesisMilliseconds"] as? Double ?? .nan,
                playbackAttempts: entry["playbackAttempts"] as? Int ?? 0,
                outputDevice: entry["outputDevice"] as? String ?? "", error: entry["error"] as? String)
        }
    }

    static func lastIdentifier() -> Int {
        (status()?["recent"] as? [[String: Any]])?.compactMap { $0["identifier"] as? Int }.max() ?? 0
    }

    static func waitUntilIdle(timeout: Double = 300) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let status = status(), status["state"] as? String == "ready",
                status["queued"] as? Int == 0, status["speaking"] as? Bool == false {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw Failure("service did not become idle")
    }

    static func footprint() -> String {
        guard let status = status(), let current = status["footprintBytes"] as? Double,
              let peak = status["peakFootprintBytes"] as? Double else { return "unavailable" }
        return String(format: "%.0f MB now, %.0f MB peak", current / 1_048_576, peak / 1_048_576)
    }

    private static func summary(_ values: [Double]) -> String {
        String(
            format: "p50 %.1f ms, p95 %.1f ms, max %.1f ms", EngineChecks.percentile(values, 0.5),
            EngineChecks.percentile(values, 0.95), values.max() ?? .nan)
    }

    // MARK: - G1: tool call and warm synthesis in the running service

    static func calls(runs: Int, idleSeconds: Int) throws {
        try waitUntilIdle()
        let session = try Session()
        let before = lastIdentifier()
        var times: [Double] = []
        for index in 0..<runs {
            times.append(try session.speak(EngineChecks.typicalAlerts[index % EngineChecks.typicalAlerts.count]))
        }
        try waitUntilIdle()
        let done = records(after: before)
        print("tool call returns (\(runs) calls): \(summary(times))")
        print("service synthesis (\(done.count) alerts): \(summary(done.map(\.synthesisMilliseconds)))")
        // One alert at a time, with a quiet gap, as they arrive in practice.
        var spaced: [Double] = []
        for index in 0..<runs {
            let mark = lastIdentifier()
            _ = try session.speak(EngineChecks.typicalAlerts[index % EngineChecks.typicalAlerts.count])
            try waitUntilIdle()
            spaced += records(after: mark).map { ($0.startedAt - $0.enqueuedAt) * 1000 }
            Thread.sleep(forTimeInterval: 1)
        }
        print("request to first sound, spaced alerts (\(spaced.count)): \(summary(spaced))")
        if idleSeconds > 0 {
            Thread.sleep(forTimeInterval: Double(idleSeconds))
            let mark = lastIdentifier()
            _ = try session.speak(EngineChecks.typicalAlerts[0])
            try waitUntilIdle()
            if let record = records(after: mark).first {
                print(String(
                    format: "after %d s idle: synthesis %.1f ms, request to first sound %.1f ms", idleSeconds,
                    record.synthesisMilliseconds, (record.startedAt - record.enqueuedAt) * 1000))
            }
        }
        print("service footprint: \(footprint())")
    }

    // MARK: - G4: simultaneous agents

    static func burst(agents: Int) throws {
        try waitUntilIdle()
        let sessions = try (0..<agents).map { _ in try Session() }
        let before = lastIdentifier()
        let gate = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let lock = NSLock()
        var times: [Double] = []
        var errors: [String] = []
        for (index, session) in sessions.enumerated() {
            group.enter()
            Thread.detachNewThread {
                gate.wait()
                do {
                    let milliseconds = try session.speak(
                        "Agent \(index + 1) finished its task and is waiting for review.",
                        priority: index >= agents - 2 ? "urgent" : "normal")
                    lock.lock()
                    times.append(milliseconds)
                    lock.unlock()
                } catch {
                    lock.lock()
                    errors.append("\(error)")
                    lock.unlock()
                }
                group.leave()
            }
        }
        for _ in sessions { gate.signal() }
        group.wait()
        try waitUntilIdle()
        let done = records(after: before).sorted { $0.startedAt < $1.startedAt }
        let overlaps = zip(done, done.dropFirst()).count { $1.startedAt < $0.finishedAt }
        let gap = zip(done, done.dropFirst()).map { $1.startedAt - $0.finishedAt }.min() ?? 0
        print("\(agents) simultaneous calls: \(times.count) accepted, \(errors.count) refused; returns \(summary(times))")
        print(String(
            format: "%d spoken, %d failed, %d dropped, %d overlapping pairs, shortest gap %.0f ms",
            done.count { $0.error == nil }, done.count { $0.error != nil }, agents - done.count, overlaps, gap * 1000))
        print("playback order by priority: \(done.map { $0.priority == "urgent" ? "U" : "n" }.joined())")
        print("service footprint: \(footprint())")
    }

    // MARK: - G5: crash recovery

    static func recovery(rounds: Int) throws {
        for round in 1...rounds {
            try waitUntilIdle()
            let session = try Session()
            // Odd rounds kill the daemon while it is speaking.
            if round % 2 == 1 {
                _ = try session.speak("This alert is interrupted on purpose by a crash test of the service.")
                Thread.sleep(forTimeInterval: 1)
            }
            guard let old = status()?["processIdentifier"] as? Int else { throw Failure("no daemon") }
            let began = DispatchTime.now()
            func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e9 }
            kill(pid_t(old), SIGKILL)
            var accepting: Double?
            var ready: Double?
            while ready == nil, elapsed() < 60 {
                if let status = status(), let current = status["processIdentifier"] as? Int, current != old {
                    if accepting == nil { accepting = elapsed() }
                    if status["state"] as? String == "ready" { ready = elapsed() }
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard let accepting, let ready else { throw Failure("round \(round): no recovery within 60 s") }
            _ = try session.speak("The speech service recovered.")
            try waitUntilIdle()
            let spoken = records(after: 0).last.map { $0.error == nil } ?? false
            print(String(
                format: "kill -9 round %d (%@): accepting after %.2f s, ready after %.2f s, next alert %@",
                round, round % 2 == 1 ? "while speaking" : "while idle", accepting, ready,
                spoken ? "spoken" : "FAILED"))
        }
    }

    // MARK: - G5: output device changes

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultDevice() -> AudioDeviceID {
        var address = property(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return device
    }

    private static func setDefaultDevice(_ device: AudioDeviceID) {
        var address = property(kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value)
    }

    private static func string(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        return (value?.takeRetainedValue() as String?) ?? ""
    }

    /// Stands in for plugging headphones in and pulling them out. The temporary device is an
    /// aggregate over the current output, so other audio on this Mac stays where it is.
    static func devices() throws {
        try waitUntilIdle()
        let original = defaultDevice()
        let originalName = string(original, kAudioObjectPropertyName)
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Speech Service Test Device",
            kAudioAggregateDeviceUIDKey: "local.tts_mcp.test_device",
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: string(original, kAudioDevicePropertyDeviceUID)]
            ],
        ]
        var temporary = AudioDeviceID(0)
        var present = false
        func plugIn() throws {
            let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &temporary)
            guard status == noErr else { throw Failure("cannot create test device: \(status)") }
            present = true
            Thread.sleep(forTimeInterval: 0.5)
        }
        func unplug() {
            guard present else { return }
            AudioHardwareDestroyAggregateDevice(temporary)
            present = false
        }
        defer {
            unplug()
            setDefaultDevice(original)
        }
        let session = try Session()
        let text = "This is a long alert that keeps playing while the output device changes underneath it, "
            + "so the service has to carry on without dropping a single word of it."
        func run(_ name: String, change: () throws -> Void) throws {
            try waitUntilIdle()
            let mark = lastIdentifier()
            _ = try session.speak(text)
            Thread.sleep(forTimeInterval: 2)
            try change()
            try waitUntilIdle()
            guard let record = records(after: mark).first else { throw Failure("\(name): no record") }
            print(String(
                format: "%@: %@, %d attempt(s), played %.1f s, default now \"%@\"", name,
                record.error ?? "completed", record.playbackAttempts, record.finishedAt - record.startedAt,
                string(defaultDevice(), kAudioObjectPropertyName)))
        }
        print("original output: \(originalName)")
        try run("new device becomes default mid-alert") {
            try plugIn()
            setDefaultDevice(temporary)
        }
        try run("that device is removed mid-alert") { unplug() }
        try plugIn()
        setDefaultDevice(temporary)
        Thread.sleep(forTimeInterval: 0.5)
        try run("alert starting on the new device, removed mid-alert") { unplug() }
        try run("alert after removal") {}
        print("service footprint: \(footprint())")
    }

    // MARK: - G5: soak

    static func soak(minutes: Double) throws {
        try waitUntilIdle()
        let session = try Session()
        let before = status()?["completed"] as? Int ?? 0
        let failedBefore = status()?["failed"] as? Int ?? 0
        let processBefore = status()?["processIdentifier"] as? Int
        var sent = 0
        var footprints: [Double] = []
        let deadline = Date().addingTimeInterval(minutes * 60)
        var generator = SystemRandomNumberGenerator()
        let subjects = ["The build", "Your review", "The deploy", "Pull request \(Int.random(in: 1...900))", "The benchmark"]
        let events = ["passed.", "is ready.", "failed on step three, please take a look.", "needs your approval before I continue.",
                      "finished in \(Int.random(in: 2...59)) seconds with no warnings and every check green."]
        while Date() < deadline {
            _ = try session.speak(
                "\(subjects.randomElement(using: &generator)!) \(events.randomElement(using: &generator)!)",
                priority: Int.random(in: 0..<6) == 0 ? "urgent" : "normal")
            sent += 1
            Thread.sleep(forTimeInterval: Double.random(in: 0.5...5))
            if let bytes = status()?["footprintBytes"] as? Double { footprints.append(bytes / 1_048_576) }
        }
        try waitUntilIdle()
        let after = status() ?? [:]
        print(String(
            format: "soak %.0f min: %d sent, %d completed, %d failed, same process %@", minutes, sent,
            (after["completed"] as? Int ?? 0) - before, (after["failed"] as? Int ?? 0) - failedBefore,
            (after["processIdentifier"] as? Int) == processBefore ? "yes" : "NO"))
        print(String(
            format: "soak footprint %.0f to %.0f MB; %@", footprints.min() ?? 0, footprints.max() ?? 0, footprint()))
    }
}

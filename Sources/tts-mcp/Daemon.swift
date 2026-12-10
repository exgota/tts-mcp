import AgentHooks
import Darwin
import Foundation
import SpeechEngine

/// The long-lived process that holds the models, accepts requests and speaks them one at a time.
///
/// The socket is open before the models load, so requests sent during a restart are queued.
final class Daemon {
    private let queue = AlertQueue()
    private let startedAt = Date()
    private let stateLock = NSLock()
    private var state = "loading"
    private let voiceNames: [String]

    init() {
        let voices = ServiceConfiguration.modelDirectory.appendingPathComponent("voices").path
        voiceNames = ((try? FileManager.default.contentsOfDirectory(atPath: voices)) ?? [])
            .filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }.sorted()
    }

    func run() throws -> Never {
        signal(SIGPIPE, SIG_IGN)
        try FileManager.default.createDirectory(
            at: ServiceConfiguration.dataDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // One daemon only: the lock is held for the life of the process. A second one waits and
        // takes over when the first ends, rather than exiting into a launchd restart loop.
        let lock = open(ServiceConfiguration.lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw LocalSocket.Failure(operation: "open lock", code: errno) }
        if flock(lock, LOCK_EX | LOCK_NB) != 0 {
            log("another daemon holds the lock; waiting")
            flock(lock, LOCK_EX)
        }
        removeOutdatedCompileCaches()
        let listener = try LocalSocket.listen(at: ServiceConfiguration.socketPath)
        log("listening, version \(ServiceConfiguration.version), process \(getpid())")

        let speaker = Thread { self.speakAlerts() }
        speaker.qualityOfService = .userInteractive
        speaker.stackSize = 4 << 20
        speaker.start()

        let connections = DispatchQueue(label: "connections", qos: .userInteractive, attributes: .concurrent)
        while true {
            let connection = accept(listener, nil, nil)
            if connection < 0 {
                if errno != EINTR { Thread.sleep(forTimeInterval: 0.1) }
                continue
            }
            connections.async {
                self.serve(connection)
                close(connection)
            }
        }
    }

    /// Programs compiled under an earlier macOS build are never used again, and are large.
    private func removeOutdatedCompileCaches() {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return }
        let build = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let cache = ServiceConfiguration.compileCacheDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
        for entry in entries where entry != build {
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(entry))
            log("removed compile cache for macOS build \(entry)")
        }
    }

    private func setState(_ value: String) {
        stateLock.lock()
        state = value
        stateLock.unlock()
    }

    private func currentState() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state
    }

    private func serve(_ connection: Int32) {
        LocalSocket.setTimeout(connection, seconds: 2)
        do {
            let line = try LocalSocket.readLine(connection)
            let reply: ServiceReply
            do {
                reply = handle(try JSONDecoder().decode(ServiceRequest.self, from: line))
            } catch {
                reply = ServiceReply(ok: false, error: "malformed request")
            }
            try LocalSocket.writeLine(connection, try JSONEncoder().encode(reply))
        } catch {
            log("connection: \(error.localizedDescription)")
        }
    }

    private func handle(_ request: ServiceRequest) -> ServiceReply {
        switch request.command {
        case .status:
            return ServiceReply(ok: true, status: status(reportedFocus: request.focusActive))
        case .speak:
            let text = (request.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
                return ServiceReply(ok: false, error: "text has nothing to say")
            }
            let state = currentState()
            guard !state.hasPrefix("failed") else { return ServiceReply(ok: false, error: state) }
            let settings = NotificationSettings.load().settings
            let speech = SpeechRequest(
                text: String(text.prefix(SpeechSynthesizer.characterLimit)),
                voice: request.voice ?? preferredVoice(settings), speed: request.speed,
                priority: request.priority ?? .normal)
            guard SpeechSynthesizer.isValid(voice: speech.voice, among: voiceNames) else {
                return ServiceReply(
                    ok: false, error: "unknown voice '\(speech.voice)'; installed: \(voiceNames.joined(separator: ", "))")
            }
            guard let queued = queue.add(
                request: speech, volume: volume(request, settings), session: request.session,
                focusActive: request.focusActive, speaker: request.speaker, requestToPerson: request.requestToPerson)
            else {
                return ServiceReply(ok: false, error: "queue is full (\(ServiceConfiguration.queueLimit) alerts)")
            }
            return ServiceReply(ok: true, identifier: queued.identifier, ahead: queued.ahead)
        case .chime:
            let state = currentState()
            guard !state.hasPrefix("failed") else { return ServiceReply(ok: false, error: state) }
            let chime = SpeechRequest(text: "", priority: request.priority ?? .normal)
            guard let queued = queue.add(
                request: chime, volume: volume(request, NotificationSettings.load().settings),
                session: request.session,
                focusActive: request.focusActive)
            else {
                return ServiceReply(ok: false, error: "queue is full (\(ServiceConfiguration.queueLimit) alerts)")
            }
            return ServiceReply(ok: true, identifier: queued.identifier, ahead: queued.ahead)
        case .interrupt:
            let stopped = queue.interrupt(promptSession: request.session ?? "")
            if stopped > 0 { log("a new prompt stopped \(stopped) alert\(stopped == 1 ? "" : "s")") }
            return ServiceReply(ok: true, stopped: stopped)
        }
    }

    /// The client's volume, else the one in the settings, else full.
    private func volume(_ request: ServiceRequest, _ settings: NotificationSettings) -> Float {
        min(1, max(0, request.volume ?? settings.volume.map(Float.init) ?? 1))
    }

    /// The voice in the settings when it is installed; a voice that is not gives the built-in one,
    /// so a mistake in the file never silences an alert.
    private func preferredVoice(_ settings: NotificationSettings) -> String? {
        guard let voice = settings.voice else { return nil }
        if SpeechSynthesizer.isValid(voice: voice, among: voiceNames) { return voice }
        stateLock.lock()
        let news = reportedVoiceProblem != voice
        reportedVoiceProblem = voice
        stateLock.unlock()
        if news { log("settings voice '\(voice)' is not installed; using \(SpeechSynthesizer.defaultVoice)") }
        return nil
    }

    /// The uninstalled settings voice that was logged last, so each mistake is logged once.
    private var reportedVoiceProblem: String?

    private func status(reportedFocus: Bool?) -> ServiceStatus {
        let snapshot = queue.snapshot()
        let memory = ProcessFootprint.current()
        return ServiceStatus(
            version: ServiceConfiguration.version, processIdentifier: getpid(), state: currentState(),
            uptimeSeconds: Date().timeIntervalSince(startedAt), queued: snapshot.queued,
            speaking: snapshot.speaking, completed: snapshot.completed, failed: snapshot.failed,
            interrupted: snapshot.interrupted, footprintBytes: memory.current, peakFootprintBytes: memory.peak,
            outputDevice: AudioOutput.defaultDeviceName(), voices: voiceNames,
            listening: ListeningProbe.snapshot(reportedFocus: reportedFocus),
            recent: snapshot.recent)
    }

    /// Runs on the one speaking thread, which is the only user of the synthesizer and the device.
    private func speakAlerts() {
        let synthesizer = loadSynthesizer()
        ListeningProbe.warmUp()
        // The last alert whose words were played to the end; only this thread reads and writes it.
        var lastSpoken: SpeakerName.Spoken?
        while true {
            var alert = queue.take()
            let cancellation = alert.cancellation
            let stop = { cancellation.isCancelled }
            autoreleasepool {
                do {
                    // Playback supplies the chime itself, ahead of synthesis.
                    var request = alert.request
                    request.chime = false
                    let chime = SpeechSynthesizer.chime(request.priority)
                    alert.record.outputDevice = AudioOutput.defaultDeviceName()
                    let (decision, settings) = silenceGuards(
                        request.text.isEmpty ? .chime : .speech, reportedFocus: alert.focusActive)
                    alert.record.loudness = decision.loudness.description
                    alert.record.guardReason = decision.reason
                    if decision.loudness == .silent { return }
                    if stop() { throw AudioOutput.Interrupted() }
                    if decision.loudness == .chime {
                        let playback = try AudioOutput.playChime(chime, volume: alert.volume, log: log, stop: stop)
                        alert.record.audioSeconds = Double(chime.count) / Double(SpeechSynthesizer.sampleRate)
                        alert.record.playbackAttempts = playback.attempts
                        alert.record.startedAt = playback.began.timeIntervalSince1970
                        return
                    }
                    // The session the words are from; nil once they are from several.
                    var speakingSession = alert.record.session
                    if let asked = alert.requestToPerson, request.priority == .normal,
                       CombinedAnnouncement.applies(to: alert.record.session, after: lastSpoken, now: Date()) {
                        // Another thread has just spoken: this turn, and those waiting with it, in one line.
                        let others = queue.takeWaitingSummaries(combinedInto: alert.record.identifier)
                        let items = ([alert] + others).map {
                            CombinedAnnouncement.Item(name: $0.speaker, request: $0.requestToPerson ?? asked)
                        }
                        request.text = CombinedAnnouncement.line(for: items)
                        if !others.isEmpty { speakingSession = nil }
                        alert.record.characters = request.text.count
                    } else if let speaker = alert.speaker, SpeakerName.isSaid(
                        for: alert.record.session, after: lastSpoken, now: Date(), setting: settings.announceSpeaker) {
                        request.text = "\(speaker): \(request.text)"
                        alert.record.characters = request.text.count
                    }
                    alert.record.startedAt = Date().timeIntervalSince1970
                    let playback = try AudioOutput.play(chime: chime, volume: alert.volume, log: log, stop: stop) {
                        let rendered = try synthesizer.render(request)
                        alert.record.synthesisMilliseconds = rendered.synthesisSeconds * 1000
                        alert.record.stages = rendered.stages
                        alert.record.audioSeconds =
                            Double(chime.count + rendered.samples.count) / Double(SpeechSynthesizer.sampleRate)
                        return rendered.samples
                    }
                    alert.record.playbackAttempts = playback.attempts
                    alert.record.startedAt = playback.began.timeIntervalSince1970
                    lastSpoken = SpeakerName.Spoken(session: speakingSession, date: Date())
                } catch is AudioOutput.Interrupted {
                    alert.record.interrupted = true
                } catch {
                    alert.record.error = error.localizedDescription
                    log("alert \(alert.record.identifier) failed: \(error.localizedDescription)")
                }
            }
            alert.record.finishedAt = Date().timeIntervalSince1970
            queue.finish(alert.record)
        }
    }

    private var reportedSettingsProblem: String?

    /// The settings file is read for every alert, so edits apply at once; a problem is logged once.
    private func silenceGuards(
        _ requested: Loudness, reportedFocus: Bool?
    ) -> (decision: SilenceGuards.Decision, settings: NotificationSettings) {
        let (settings, problem) = NotificationSettings.load()
        if problem != reportedSettingsProblem {
            if let problem { log("settings ignored, \(problem)") }
            reportedSettingsProblem = problem
        }
        let context = ListeningProbe.context(for: settings, reportedFocus: reportedFocus)
        return (SilenceGuards.apply(requested, settings: settings, context: context), settings)
    }

    private func loadSynthesizer() -> SpeechSynthesizer {
        while true {
            do {
                let began = Date()
                let synthesizer = try SpeechSynthesizer(
                    modelDirectory: ServiceConfiguration.modelDirectory, lexiconURL: ServiceConfiguration.lexiconURL)
                try synthesizer.warmUp()
                setState("ready")
                log(String(format: "ready in %.2f s", Date().timeIntervalSince(began)))
                return synthesizer
            } catch {
                setState("failed: \(error.localizedDescription)")
                log("model load failed: \(error.localizedDescription); retrying in 30 s")
                Thread.sleep(forTimeInterval: 30)
            }
        }
    }

    private let logLock = NSLock()

    private func log(_ message: String) {
        logLock.lock()
        defer { logLock.unlock() }
        let url = ServiceConfiguration.logURL
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        if size > 1 << 20 {
            let previous = url.appendingPathExtension("previous")
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: url, to: previous)
        }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

enum ProcessFootprint {
    /// `phys_footprint`, the number Activity Monitor shows, and its lifetime peak.
    static func current() -> (current: UInt64, peak: UInt64) {
        var information = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &information) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (information.phys_footprint, UInt64(max(0, information.ledger_phys_footprint_peak)))
    }
}

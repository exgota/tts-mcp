import AgentHooks
import CoreAudio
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
    private let ducker = AudioDucker()
    private let microphone = MicrophoneMonitor()
    private var terminationSources: [DispatchSourceSignal] = []

    init() {
        let voices = ServiceConfiguration.modelDirectory.appendingPathComponent("voices").path
        voiceNames = ((try? FileManager.default.contentsOfDirectory(atPath: voices)) ?? [])
            .filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }.sorted()
    }

    func run() throws -> Never {
        signal(SIGPIPE, SIG_IGN)
        restoreOtherAudioOnTermination()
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
        let expired = SpokenLineHistory().removeExpired()
        if expired > 0 { log("removed \(expired) spoken line\(expired == 1 ? "" : "s") older than two days") }
        let listener = try LocalSocket.listen(at: ServiceConfiguration.socketPath)
        log("listening, version \(ServiceConfiguration.version), process \(getpid())")
        if !ducker.isAvailable { log("this macOS has no AudioDeviceDuck; other audio is not turned down") }

        microphone.start { [weak self] state in self?.resolveHeldLines(state) }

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

    /// launchd stops the daemon with SIGTERM, a terminal with SIGINT or SIGHUP: other audio gets its
    /// level back before the process ends. A crash or SIGKILL runs none of this and relies on Core
    /// Audio dropping a process's ducking with the process.
    private func restoreOtherAudioOnTermination() {
        terminationSources = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInteractive))
            source.setEventHandler { [ducker] in
                ducker.shutDown()
                _exit(0)
            }
            source.resume()
            return source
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
                focusActive: request.focusActive, speaker: request.speaker, requestToPerson: request.requestToPerson,
                permissionRequest: request.permissionRequest ?? false,
                recordedInHistory: request.recordedInHistory ?? false)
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
        case .cancelHeld:
            let dropped = queue.cancelHeldLines(
                promptSession: request.session ?? "", wouldBeHeld: heldIfTakenNow())
            if dropped > 0 { log("a new prompt dropped \(dropped) held alert\(dropped == 1 ? "" : "s")") }
            return ServiceReply(ok: true, stopped: dropped)
        }
    }

    /// Whether the words of a waiting alert would be held were it taken now, by the same guards that
    /// decide it then.
    private func heldIfTakenNow() -> (Alert) -> Bool {
        let settings = NotificationSettings.load().settings
        guard settings.microphoneGuard else { return { _ in false } }
        // A probe has held nothing yet, and may be over before it could.
        let read = microphone.read().state
        let state = read == .probing ? .free : read
        return { alert in
            var context = ListeningProbe.context(for: settings, reportedFocus: alert.focusActive)
            context.microphone = state
            return SilenceGuards.apply(.speech, settings: settings, context: context).waitsForMicrophone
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
            uptimeSeconds: Date().timeIntervalSince(startedAt), queued: snapshot.queued, held: snapshot.held,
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
            var parked = false
            autoreleasepool {
                do {
                    // Playback supplies the chime itself, ahead of synthesis.
                    var request = alert.request
                    request.chime = false
                    let chime = SpeechSynthesizer.chime(request.priority)
                    alert.record.outputDevice = AudioOutput.defaultDeviceName()
                    let (decision, settings) = silenceGuards(
                        request.text.isEmpty ? .chime : .speech, reportedFocus: alert.focusActive, stop: stop)
                    alert.record.loudness = decision.loudness.description
                    alert.record.guardReason = decision.reason
                    if decision.loudness == .silent { return }
                    if stop() { throw AudioOutput.Interrupted() }
                    if decision.waitsForMicrophone {
                        try hold(
                            &alert, chime: decision.chimeAllowed ? chime : nil, reason: decision.reason, stop: stop)
                        parked = true
                        return
                    }
                    // From here a prompt no longer finds this alert waiting for the microphone.
                    guard queue.beginPlayback() else { throw AudioOutput.Interrupted() }
                    if decision.loudness == .chime {
                        // A line that was held has had its chime.
                        if alert.heldUntil != nil { return }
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
                    let deviceToDuck = { () -> AudioDeviceID? in
                        let decision = self.duckingDecision(volume: alert.volume, settings: settings)
                        alert.record.ducking = decision.description
                        return decision == .duck ? AudioOutput.defaultDevice() : nil
                    }
                    let playback = try AudioOutput.play(
                        chime: chime, volume: alert.volume, ducker: ducker, deviceToDuck: deviceToDuck,
                        log: log, stop: stop
                    ) {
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
            // It is finished when it comes back and is played, or is given up.
            if parked { continue }
            alert.record.finishedAt = Date().timeIntervalSince1970
            queue.finish(alert.record)
        }
    }

    /// Puts an alert whose words wait for the microphone aside, after its chime the first time; nil
    /// when no chime may play. A prompt that makes it stale in the meantime throws `Interrupted`.
    private func hold(_ alert: inout Alert, chime: [Float]?, reason: String?, stop: @escaping () -> Bool) throws {
        queue.holdCurrentWords()
        if alert.heldUntil == nil {
            let now = Date()
            alert.heldUntil = now.addingTimeInterval(HeldLines<Alert>.limitSeconds)
            alert.record.heldAt = now.timeIntervalSince1970
            do {
                if let chime {
                    let playback = try AudioOutput.playChime(chime, volume: alert.volume, log: log, stop: stop)
                    alert.record.playbackAttempts = playback.attempts
                }
            } catch let failure as AudioOutput.Failure {
                // The words are still wanted when the device is back.
                log("alert \(alert.record.identifier): chime failed: \(failure.description)")
            }
        }
        guard queue.park(alert) else { throw AudioOutput.Interrupted() }
        log("alert \(alert.record.identifier) held: \(reason ?? "microphone in use")")
    }

    /// Runs after every reading of the microphone.
    private func resolveHeldLines(_ state: MicrophoneActivity.State) {
        guard queue.holdsLines else { return }
        // With the guard switched off meanwhile, nothing waits for the microphone.
        let guarded = NotificationSettings.load().settings.microphoneGuard
        let outcome = queue.resolveHeld(guarded ? state : .free, at: Date())
        if outcome.released > 0 { log("released \(outcome.released) held alert\(outcome.released == 1 ? "" : "s")") }
        for alert in outcome.dropped {
            log("alert \(alert.record.identifier) dropped: the microphone was not free in time")
            if let entry = alert.historyEntryWhenGivenUp { SpokenLineHistory().record(entry) }
        }
    }

    /// Read as the line starts, not when it was queued, so it holds for a line that plays late.
    private func duckingDecision(volume: Float, settings: NotificationSettings) -> AudioDucking.Decision {
        guard ducker.isAvailable else { return .leave("this macOS has no AudioDeviceDuck") }
        return AudioDucking.decide(
            settings: settings, volume: volume, microphoneUsers: ListeningProbe.microphoneUsers(),
            playing: ListeningProbe.playingProcesses())
    }

    private var reportedSettingsProblem: String?

    /// The settings file is read for every alert, so edits apply at once; a problem is logged once.
    private func silenceGuards(
        _ requested: Loudness, reportedFocus: Bool?, stop: () -> Bool
    ) -> (decision: SilenceGuards.Decision, settings: NotificationSettings) {
        let (settings, problem) = NotificationSettings.load()
        if problem != reportedSettingsProblem {
            if let problem { log("settings ignored, \(problem)") }
            reportedSettingsProblem = problem
        }
        var context = ListeningProbe.context(for: settings, reportedFocus: reportedFocus)
        // A chime waits for no microphone, but a call keeps it off speakers.
        if settings.microphoneGuard {
            var reading = microphone.read()
            // A use that has only just begun may be a probe, which shows within a second.
            while reading.state == .probing, !stop() {
                Thread.sleep(forTimeInterval: 0.05)
                reading = microphone.read()
            }
            context.microphone = reading.state
            context.microphoneUsers = reading.users
            if reading.state == .inUse, SilenceGuards.includesCallApplication(
                ListeningProbe.recordingProcesses(), countedUsers: reading.users) {
                context.callOnMicrophone = true
                context.headphones = ListeningProbe.outputIsHeadphones()
            }
        }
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

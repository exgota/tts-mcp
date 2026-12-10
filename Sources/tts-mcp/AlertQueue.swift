import AgentHooks
import Foundation
import SpeechEngine

/// Set by an interrupt, read by the speaking thread every 10 ms while it plays.
final class PlaybackCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

struct Alert {
    var record: AlertRecord
    var request: SpeechRequest
    var volume: Float
    /// The Focus state the client reported, if it could read it.
    var focusActive: Bool?
    /// The name to say before the text when the speaker is news.
    var speaker: String?
    /// Set for a finished turn's summary: what it asks of the person.
    var requestToPerson: String?
    /// An approval request: a prompt does not remove it while it is held for the microphone.
    var permissionRequest = false
    /// Set when its words are first held for the microphone: when they are given up.
    var heldUntil: Date?
    /// The hook has recorded this line in the history.
    var recordedInHistory = false
    let cancellation = PlaybackCancellation()

    /// What the history gets when these words are given up: nothing for a chime, or for a line the
    /// hook has recorded already.
    var historyEntryWhenGivenUp: SpokenLineHistory.Entry? {
        guard !recordedInHistory, !request.text.isEmpty else { return nil }
        return SpokenLineHistory.Entry(
            date: record.enqueuedAt, session: record.session ?? "", speaker: speaker,
            source: SpokenLineHistory.givenUpSource, line: request.text, message: "")
    }
}

/// First in, first out, except that urgent alerts go ahead of waiting normal ones. One consumer.
/// An alert whose words wait for the microphone is put aside and comes back when it is free.
/// Also keeps the counters and recent history that `status` reports.
final class AlertQueue {
    private let condition = NSCondition()
    private var waiting: [Alert] = []
    private var held = HeldLines<Alert>()
    private var current: Alert?
    /// The current alert's words are about to be held.
    private var currentWaitsForMicrophone = false
    /// The current alert is past waiting for the microphone and has begun to play.
    private var currentHasBegun = false
    private var history: [AlertRecord] = []
    private var nextIdentifier = 1
    private var completed = 0
    private var failed = 0
    private var interrupted = 0

    /// Returns the identifier and the number of alerts ahead, or nil when the queue is full.
    func add(
        request: SpeechRequest, volume: Float, session: String?, focusActive: Bool?, speaker: String? = nil,
        requestToPerson: String? = nil, permissionRequest: Bool = false, recordedInHistory: Bool = false
    ) -> (identifier: Int, ahead: Int)? {
        condition.lock()
        defer { condition.unlock() }
        guard waiting.count + held.count < ServiceConfiguration.queueLimit else { return nil }
        var record = AlertRecord(
            identifier: nextIdentifier, priority: request.priority, characters: request.text.count,
            enqueuedAt: Date().timeIntervalSince1970)
        record.session = session
        record.voice = request.text.isEmpty ? nil : request.voice
        nextIdentifier += 1
        var position = waiting.endIndex
        if request.priority == .urgent {
            position = waiting.firstIndex { $0.request.priority == .normal } ?? waiting.endIndex
        }
        waiting.insert(
            Alert(
                record: record, request: request, volume: volume, focusActive: focusActive, speaker: speaker,
                requestToPerson: requestToPerson, permissionRequest: permissionRequest,
                recordedInHistory: recordedInHistory),
            at: position)
        condition.signal()
        return (record.identifier, position + (current == nil ? 0 : 1))
    }

    /// Blocks until an alert is available.
    func take() -> Alert {
        condition.lock()
        defer { condition.unlock() }
        while waiting.isEmpty { condition.wait() }
        let alert = waiting.removeFirst()
        current = alert
        currentWaitsForMicrophone = false
        currentHasBegun = false
        return alert
    }

    /// The current alert is about to play. False when a prompt stopped it first.
    func beginPlayback() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard current?.cancellation.isCancelled != true else { return false }
        currentHasBegun = true
        return true
    }

    /// The current alert's words are going to be held: from here a prompt treats it as a held line,
    /// also while its chime plays.
    func holdCurrentWords() {
        condition.lock()
        defer { condition.unlock() }
        currentWaitsForMicrophone = true
    }

    /// Puts the current alert aside until the microphone is free. False when a prompt stopped it
    /// first; the caller then finishes it as interrupted.
    func park(_ alert: Alert) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !alert.cancellation.isCancelled, let deadline = alert.heldUntil else { return false }
        held.add(
            alert, session: alert.record.session, permissionRequest: alert.permissionRequest, deadline: deadline)
        current = nil
        return true
    }

    var holdsLines: Bool {
        condition.lock()
        defer { condition.unlock() }
        return held.count > 0
    }

    /// Puts the held alerts back when the microphone is free, each in the place its arrival gives it
    /// among those of its priority, and records those whose time ran out. Returns how many went back
    /// and which were given up.
    func resolveHeld(_ state: MicrophoneActivity.State, at now: Date) -> (released: Int, dropped: [Alert]) {
        condition.lock()
        defer { condition.unlock() }
        let (ready, expired) = held.resolve(state, at: now)
        for alert in expired {
            var record = alert.record
            record.loudness = Loudness.chime.description
            record.guardReason =
                "dropped: the microphone was not free within \(Int(HeldLines<Alert>.limitSeconds)) s"
            record.finishedAt = now.timeIntervalSince1970
            completed += 1
            remember(record)
        }
        if !ready.isEmpty {
            // Identifiers rise with arrival.
            let merged = (ready + waiting).sorted { $0.record.identifier < $1.record.identifier }
            waiting = merged.filter { $0.request.priority == .urgent } + merged.filter { $0.request.priority == .normal }
            condition.signal()
        }
        return (ready.count, expired)
    }

    /// Removes the finished turns' summaries that are waiting, to be told in one line with the one
    /// being spoken. Each is recorded as done under that alert.
    func takeWaitingSummaries(combinedInto identifier: Int) -> [Alert] {
        condition.lock()
        defer { condition.unlock() }
        let isSummary = { (alert: Alert) in alert.requestToPerson != nil && alert.request.priority == .normal }
        let summaries = waiting.filter(isSummary)
        waiting.removeAll(where: isSummary)
        let now = Date().timeIntervalSince1970
        for alert in summaries {
            var record = alert.record
            record.combinedInto = identifier
            record.startedAt = now
            record.finishedAt = now
            completed += 1
            remember(record)
        }
        return summaries
    }

    /// A new prompt in `promptSession`: removes the waiting and held alerts it makes obsolete and
    /// asks the one playing to stop if it is obsolete too. Returns how many alerts that was.
    func interrupt(promptSession: String) -> Int {
        condition.lock()
        defer { condition.unlock() }
        func obsolete(_ alert: Alert, forMicrophone: Bool) -> Bool {
            if forMicrophone {
                return PromptInterruption.cancelsHeldLine(
                    alertSession: alert.record.session, permissionRequest: alert.permissionRequest,
                    promptSession: promptSession)
            }
            return PromptInterruption.makesObsolete(
                alertSession: alert.record.session, urgent: alert.request.priority == .urgent,
                promptSession: promptSession)
        }
        var stopped = 0
        for alert in held.cancel(promptSession: promptSession) {
            discard(alert)
            stopped += 1
        }
        waiting.removeAll { alert in
            // One that was held and is back in the queue has still not been heard.
            guard obsolete(alert, forMicrophone: alert.heldUntil != nil) else { return false }
            discard(alert)
            stopped += 1
            return true
        }
        if let current, obsolete(current, forMicrophone: currentWaitsForMicrophone), !current.cancellation.isCancelled {
            current.cancellation.cancel()
            stopped += 1
        }
        return stopped
    }

    /// A new prompt in `promptSession` while `interrupt_on_prompt` is off. Nothing that plays or
    /// waits its turn is touched, except that session's lines whose words wait for the microphone:
    /// held, back in the queue and not yet begun, or about to be held (`wouldBeHeld` says whether
    /// one would be, were it taken now). Permission requests stay. Returns how many were dropped.
    func cancelHeldLines(promptSession: String, wouldBeHeld: (Alert) -> Bool) -> Int {
        condition.lock()
        defer { condition.unlock() }
        func stale(_ alert: Alert) -> Bool {
            PromptInterruption.cancelsHeldLine(
                alertSession: alert.record.session, permissionRequest: alert.permissionRequest,
                promptSession: promptSession)
        }
        func waitsForMicrophone(_ alert: Alert) -> Bool {
            !alert.request.text.isEmpty && (alert.heldUntil != nil || wouldBeHeld(alert))
        }
        var dropped = 0
        for alert in held.cancel(promptSession: promptSession) {
            discard(alert)
            dropped += 1
        }
        waiting.removeAll { alert in
            guard stale(alert), waitsForMicrophone(alert) else { return false }
            discard(alert)
            dropped += 1
            return true
        }
        if let current, !currentHasBegun, !current.cancellation.isCancelled, stale(current),
           currentWaitsForMicrophone || waitsForMicrophone(current) {
            current.cancellation.cancel()
            dropped += 1
        }
        return dropped
    }

    /// Records an alert that a prompt removed before it was played. Called with the lock held.
    private func discard(_ alert: Alert) {
        var record = alert.record
        record.interrupted = true
        record.finishedAt = Date().timeIntervalSince1970
        remember(record)
        interrupted += 1
    }

    func finish(_ record: AlertRecord) {
        condition.lock()
        defer { condition.unlock() }
        current = nil
        if record.interrupted == true {
            interrupted += 1
        } else if record.error == nil {
            completed += 1
        } else {
            failed += 1
        }
        remember(record)
    }

    /// Called with the lock held.
    private func remember(_ record: AlertRecord) {
        history.append(record)
        if history.count > ServiceConfiguration.queueLimit { history.removeFirst() }
    }

    func snapshot() -> (
        queued: Int, held: [AlertRecord], speaking: Bool, completed: Int, failed: Int, interrupted: Int,
        recent: [AlertRecord]
    ) {
        condition.lock()
        defer { condition.unlock() }
        return (waiting.count, held.lines.map(\.record), current != nil, completed, failed, interrupted, history)
    }
}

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
    let cancellation = PlaybackCancellation()
}

/// First in, first out, except that urgent alerts go ahead of waiting normal ones. One consumer.
/// Also keeps the counters and recent history that `status` reports.
final class AlertQueue {
    private let condition = NSCondition()
    private var waiting: [Alert] = []
    private var current: Alert?
    private var history: [AlertRecord] = []
    private var nextIdentifier = 1
    private var completed = 0
    private var failed = 0
    private var interrupted = 0

    /// Returns the identifier and the number of alerts ahead, or nil when the queue is full.
    func add(
        request: SpeechRequest, volume: Float, session: String?, focusActive: Bool?
    ) -> (identifier: Int, ahead: Int)? {
        condition.lock()
        defer { condition.unlock() }
        guard waiting.count < ServiceConfiguration.queueLimit else { return nil }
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
        waiting.insert(Alert(record: record, request: request, volume: volume, focusActive: focusActive), at: position)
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
        return alert
    }

    /// A new prompt in `promptSession`: removes the waiting alerts it makes obsolete and asks the one
    /// playing to stop if it is obsolete too. Returns how many alerts that was.
    func interrupt(promptSession: String) -> Int {
        condition.lock()
        defer { condition.unlock() }
        func obsolete(_ alert: Alert) -> Bool {
            PromptInterruption.makesObsolete(
                alertSession: alert.record.session, urgent: alert.request.priority == .urgent,
                promptSession: promptSession)
        }
        let now = Date().timeIntervalSince1970
        var stopped = 0
        waiting.removeAll { alert in
            guard obsolete(alert) else { return false }
            var record = alert.record
            record.interrupted = true
            record.finishedAt = now
            remember(record)
            interrupted += 1
            stopped += 1
            return true
        }
        if let current, obsolete(current), !current.cancellation.isCancelled {
            current.cancellation.cancel()
            stopped += 1
        }
        return stopped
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

    func snapshot() -> (queued: Int, speaking: Bool, completed: Int, failed: Int, interrupted: Int, recent: [AlertRecord]) {
        condition.lock()
        defer { condition.unlock() }
        return (waiting.count, current != nil, completed, failed, interrupted, history)
    }
}

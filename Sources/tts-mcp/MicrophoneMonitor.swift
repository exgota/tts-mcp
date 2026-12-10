import AgentHooks
import Foundation

/// Reads who is recording every quarter second, so the daemon knows how long the microphone has been
/// in use and when it was released, also for the time when no alert was around. With no input device
/// running, one reading costs about 0.02 ms of processor time.
final class MicrophoneMonitor {
    static let readingInterval: TimeInterval = 0.25

    private let lock = NSLock()
    private var activity = MicrophoneActivity()
    private var timer: DispatchSourceTimer?

    /// Takes a fresh reading, and returns what it and the ones before say.
    @discardableResult
    func read() -> (state: MicrophoneActivity.State, users: [String]) {
        lock.lock()
        defer { lock.unlock() }
        let users = ListeningProbe.microphoneUsers()
        // The settings are read only while some app records.
        let exemptions = users.isEmpty ? [] : NotificationSettings.load().settings.microphoneGuardExemptions
        let now = Date()
        activity.record(users: users, exemptions: exemptions, at: now)
        return (activity.state(at: now), activity.users)
    }

    /// Reads from now on, and hands each reading's state to `afterReading`.
    func start(afterReading: @escaping (MicrophoneActivity.State) -> Void) {
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "microphone", qos: .userInitiated))
        source.schedule(deadline: .now(), repeating: Self.readingInterval, leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            afterReading(self.read().state)
        }
        source.resume()
        timer = source
    }
}

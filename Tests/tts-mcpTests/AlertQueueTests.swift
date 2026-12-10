import AgentHooks
import Foundation
import SpeechEngine
import Testing
@testable import tts_mcp

@Suite struct AlertQueueTests {
    /// Adds an alert whose text is also how the test knows it.
    func add(
        _ queue: AlertQueue, _ text: String, session: String?, priority: AlertPriority = .normal,
        permissionRequest: Bool = false, recordedInHistory: Bool = false
    ) {
        _ = queue.add(
            request: SpeechRequest(text: text, priority: priority), volume: 0, session: session, focusActive: nil,
            permissionRequest: permissionRequest, recordedInHistory: recordedInHistory)
    }

    /// Takes the next alert and holds its words, as the speaking thread does.
    @discardableResult
    func holdNext(_ queue: AlertQueue) -> Bool {
        var alert = queue.take()
        alert.heldUntil = Date().addingTimeInterval(HeldLines<Alert>.limitSeconds)
        queue.holdCurrentWords()
        return queue.park(alert)
    }

    /// The texts of the waiting alerts, in the order they would be played.
    func drain(_ queue: AlertQueue) -> [String] {
        (0..<queue.snapshot().queued).map { _ in
            let alert = queue.take()
            queue.finish(alert.record)
            return alert.request.text
        }
    }

    @Test func heldAlertsComeBackUrgentFirstAndInTheOrderTheyArrived() {
        let queue = AlertQueue()
        add(queue, "first summary", session: "a")
        holdNext(queue)
        add(queue, "approval", session: "b", priority: .urgent, permissionRequest: true)
        holdNext(queue)
        add(queue, "second summary", session: "c")
        holdNext(queue)
        add(queue, "arrived later", session: "d")
        #expect(queue.snapshot().held.count == 3)
        #expect(queue.resolveHeld(.recentlyReleased, at: Date()).released == 0)
        #expect(queue.resolveHeld(.free, at: Date()).released == 3)
        #expect(drain(queue) == ["approval", "first summary", "second summary", "arrived later"])
    }

    @Test func anotherThreadsPromptDropsWaitingNewsButNotWhatWaitsForTheMicrophone() {
        let queue = AlertQueue()
        add(queue, "held", session: "a")
        holdNext(queue)
        add(queue, "waiting", session: "b")
        #expect(queue.interrupt(promptSession: "c") == 1)
        #expect(queue.snapshot().held.count == 1)
        // Back in the queue and not yet played, it is still safe from another thread's prompt.
        _ = queue.resolveHeld(.free, at: Date())
        #expect(queue.interrupt(promptSession: "c") == 0)
        #expect(drain(queue) == ["held"])
    }

    @Test func aPromptInTheSameThreadDropsItsHeldLineAndKeepsItsPermissionRequest() {
        let queue = AlertQueue()
        add(queue, "approval", session: "a", priority: .urgent, permissionRequest: true)
        holdNext(queue)
        add(queue, "summary", session: "a")
        holdNext(queue)
        #expect(queue.interrupt(promptSession: "a") == 1)
        let snapshot = queue.snapshot()
        #expect(snapshot.held.count == 1)
        #expect(snapshot.recent.map(\.interrupted) == [true])
        _ = queue.resolveHeld(.free, at: Date())
        #expect(queue.interrupt(promptSession: "a") == 0)
        #expect(drain(queue) == ["approval"])
    }

    @Test func aPromptStopsTheChimeOfALineThatIsAboutToBeHeld() {
        let queue = AlertQueue()
        add(queue, "summary", session: "a")
        var alert = queue.take()
        alert.heldUntil = Date().addingTimeInterval(HeldLines<Alert>.limitSeconds)
        queue.holdCurrentWords()
        #expect(queue.interrupt(promptSession: "b") == 0)
        #expect(queue.interrupt(promptSession: "a") == 1)
        #expect(alert.cancellation.isCancelled)
        #expect(!queue.park(alert))
        #expect(queue.snapshot().held.isEmpty)
    }

    @Test func aLineNotSpokenInTimeIsRecordedAndNotPlayed() {
        let queue = AlertQueue()
        add(queue, "summary", session: "a")
        holdNext(queue)
        let outcome = queue.resolveHeld(.inUse, at: Date().addingTimeInterval(HeldLines<Alert>.limitSeconds + 1))
        #expect(outcome.dropped.map(\.record.identifier) == [1])
        let snapshot = queue.snapshot()
        #expect(snapshot.queued == 0 && snapshot.held.isEmpty && snapshot.completed == 1)
        #expect(snapshot.recent.first?.loudness == "chime")
        #expect(snapshot.recent.first?.guardReason == "dropped: the microphone was not free within 120 s")
    }

    @Test func withInterruptOffAPromptDropsItsThreadsHeldLineAndNothingElse() {
        let queue = AlertQueue()
        add(queue, "summary", session: "a")
        holdNext(queue)
        add(queue, "approval", session: "a", priority: .urgent, permissionRequest: true)
        holdNext(queue)
        add(queue, "other thread", session: "b")
        holdNext(queue)
        #expect(queue.cancelHeldLines(promptSession: "c") { _ in true } == 0)
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in false } == 1)
        #expect(queue.snapshot().held.map(\.session) == ["a", "b"])
        #expect(queue.snapshot().recent.map(\.interrupted) == [true])
    }

    @Test func withInterruptOffAReleasedLineIsDroppedAndAnOrdinaryWaitingOneStays() {
        let queue = AlertQueue()
        add(queue, "released", session: "a")
        holdNext(queue)
        add(queue, "released approval", session: "a", priority: .urgent, permissionRequest: true)
        holdNext(queue)
        _ = queue.resolveHeld(.free, at: Date())
        add(queue, "waiting its turn", session: "a")
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in false } == 1)
        #expect(drain(queue) == ["released approval", "waiting its turn"])
    }

    @Test func withInterruptOffALineAboutToBeHeldIsDropped() {
        let queue = AlertQueue()
        add(queue, "about to be held", session: "a")
        add(queue, "", session: "a")
        add(queue, "other thread", session: "b")
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in true } == 1)
        // The chime has no words, so it waits for nothing.
        #expect(drain(queue) == ["", "other thread"])
    }

    @Test func withInterruptOffTheCurrentLineIsStoppedOnlyBeforeItsWordsBegin() {
        let queue = AlertQueue()
        // Playing, then the microphone came on: left alone.
        add(queue, "playing", session: "a")
        let playing = queue.take()
        #expect(queue.beginPlayback())
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in true } == 0)
        #expect(!playing.cancellation.isCancelled)
        queue.finish(playing.record)
        // Not begun, with the microphone free: left alone.
        add(queue, "starting", session: "a")
        let starting = queue.take()
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in false } == 0)
        queue.finish(starting.record)
        // Chiming before it is held.
        add(queue, "being held", session: "a")
        var beingHeld = queue.take()
        beingHeld.heldUntil = Date().addingTimeInterval(HeldLines<Alert>.limitSeconds)
        queue.holdCurrentWords()
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in false } == 1)
        #expect(!queue.park(beingHeld))
        queue.finish(beingHeld.record)
        // Back from being held, not yet begun.
        add(queue, "released", session: "a")
        holdNext(queue)
        _ = queue.resolveHeld(.free, at: Date())
        let released = queue.take()
        #expect(queue.cancelHeldLines(promptSession: "a") { _ in false } == 1)
        #expect(released.cancellation.isCancelled)
        #expect(!queue.beginPlayback())
    }

    @Test func linesGivenUpThatNoHookRecordedGoIntoTheHistory() throws {
        let queue = AlertQueue()
        add(queue, "A speak call.", session: nil)
        holdNext(queue)
        add(queue, "Site needs your approval to run a command.", session: "a", priority: .urgent, permissionRequest: true)
        holdNext(queue)
        add(queue, "The build passed.", session: "b", recordedInHistory: true)
        holdNext(queue)
        let outcome = queue.resolveHeld(.inUse, at: Date().addingTimeInterval(HeldLines<Alert>.limitSeconds + 1))
        #expect(outcome.dropped.count == 3)
        let entries = outcome.dropped.compactMap(\.historyEntryWhenGivenUp)
        #expect(entries.map(\.line) == ["A speak call.", "Site needs your approval to run a command."])
        #expect(entries.map(\.session) == ["", "a"])
        #expect(entries.allSatisfy { $0.source == SpokenLineHistory.givenUpSource && $0.message.isEmpty })

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("given-up-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = SpokenLineHistory(recentDirectory: folder, rejectedDirectory: folder.appendingPathComponent("rejected"))
        entries.forEach { history.record($0) }
        #expect(history.recent(limit: 5).count == 2)
    }

    @Test func rejectWithoutANameMeansTheLatestFinishedTurnsLine() {
        func entry(_ date: Double, _ source: String) -> SpokenLineHistory.Entry {
            SpokenLineHistory.Entry(date: date, session: "s", speaker: nil, source: source, line: source, message: "")
        }
        let givenUp = entry(2_000, SpokenLineHistory.givenUpSource)
        let summary = entry(1_000, "first_sentence")
        #expect(HistoryCommand.lineToReject(named: nil, among: [givenUp, summary]) == summary)
        #expect(HistoryCommand.lineToReject(named: nil, among: [givenUp]) == nil)
        let name = SpokenLineHistory.identifier(of: givenUp)
        #expect(HistoryCommand.lineToReject(named: name, among: [givenUp, summary]) == givenUp)
        #expect(HistoryCommand.proof(givenUp) == "not spoken: the microphone was not free in time")
    }

    @Test func thePromptIsReportedWhetherOrNotItInterrupts() {
        #expect(HookCommand.promptCommand(interruptOnPrompt: true) == .interrupt)
        #expect(HookCommand.promptCommand(interruptOnPrompt: false) == .cancelHeld)
    }
}

import Foundation
import Testing
@testable import AgentHooks

@Suite struct MicrophoneActivityTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func after(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    /// Readings every quarter second, in use during `uses` (seconds from the start).
    func activity(uses: [ClosedRange<Double>], until end: Double, exemptions: [String] = []) -> MicrophoneActivity {
        var activity = MicrophoneActivity()
        for seconds in stride(from: 0.0, through: end, by: 0.25) {
            let users = uses.contains { $0.contains(seconds) } ? ["com.example.dictation"] : []
            activity.record(users: users, exemptions: exemptions, at: after(seconds))
        }
        return activity
    }

    @Test func aProbeShorterThanASecondIsIgnored() {
        #expect(activity(uses: [0...0.5], until: 0.5).state(at: after(0.5)) == .probing)
        #expect(activity(uses: [0...0.5], until: 0.75).state(at: after(0.75)) == .free)
    }

    @Test func aUseOfASecondCountsAndWordsWaitFiveSecondsAfterIt() {
        let held = activity(uses: [0...2.75], until: 1)
        #expect(held.state(at: after(1)) == .inUse)
        #expect(held.users == ["com.example.dictation"])
        // Released at the reading at 3 s.
        let released = activity(uses: [0...2.75], until: 3)
        #expect(released.state(at: after(3)) == .recentlyReleased)
        #expect(released.state(at: after(7.9)) == .recentlyReleased)
        #expect(released.state(at: after(8)) == .free)
    }

    @Test func aProbeDuringTheWaitDoesNotRestartIt() {
        let uses = [0...2.75, 5...5.5]
        #expect(activity(uses: uses, until: 5.25).state(at: after(5.25)) == .probing)
        #expect(activity(uses: uses, until: 6).state(at: after(6)) == .recentlyReleased)
        #expect(activity(uses: uses, until: 8).state(at: after(8)) == .free)
    }

    @Test func anotherUseDuringTheWaitRestartsIt() {
        let uses = [0...2.75, 5...6.75]
        #expect(activity(uses: uses, until: 8).state(at: after(8)) == .recentlyReleased)
        #expect(activity(uses: uses, until: 11.75).state(at: after(11.75)) == .recentlyReleased)
        #expect(activity(uses: uses, until: 12).state(at: after(12)) == .free)
    }

    @Test func anExemptAppDoesNotCount() {
        let exempt = activity(uses: [0...3], until: 3, exemptions: ["COM.EXAMPLE.DICTATION"])
        #expect(exempt.state(at: after(3)) == .free)
    }
}

@Suite struct HeldLinesTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func after(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func held(_ lines: [(String, session: String?, permissionRequest: Bool)]) -> HeldLines<String> {
        var held = HeldLines<String>()
        for line in lines {
            held.add(
                line.0, session: line.session, permissionRequest: line.permissionRequest,
                deadline: after(HeldLines<String>.limitSeconds))
        }
        return held
    }

    @Test func linesWaitAndThenAreAllReadyInOrder() {
        var lines = held([("first", "a", false), ("second", "b", false)])
        for state in [MicrophoneActivity.State.probing, .inUse, .recentlyReleased] {
            #expect(lines.resolve(state, at: after(60)) == (ready: [], expired: []))
        }
        #expect(lines.resolve(.free, at: after(65)) == (ready: ["first", "second"], expired: []))
        #expect(lines.count == 0)
    }

    @Test func aLineIsGivenUpWhenTheMicrophoneIsStillInUseAfterTwoMinutes() {
        var lines = held([("first", "a", false)])
        #expect(lines.resolve(.inUse, at: after(119.75)) == (ready: [], expired: []))
        #expect(lines.resolve(.inUse, at: after(120)) == (ready: [], expired: ["first"]))
        #expect(lines.count == 0)
    }

    @Test func aMicrophoneReleasedBeforeTheDeadlineStillLeadsToSpeech() {
        var lines = held([("first", "a", false)])
        #expect(lines.resolve(.recentlyReleased, at: after(120)) == (ready: [], expired: []))
        #expect(lines.resolve(.free, at: after(123)) == (ready: ["first"], expired: []))
    }

    @Test func aLineTheMacSleptThroughIsNotSpoken() {
        var lines = held([("first", "a", false)])
        #expect(lines.resolve(.free, at: after(3600)) == (ready: [], expired: ["first"]))
    }

    @Test func onlyAPromptInItsOwnThreadCancelsALineAndNeverAPermissionRequest() {
        var lines = held([("finished", "a", false), ("approval", "a", true), ("other", "b", false), ("spoken", nil, false)])
        #expect(lines.cancel(promptSession: "c") == [])
        #expect(lines.cancel(promptSession: "a") == ["finished"])
        #expect(lines.lines == ["approval", "other", "spoken"])
    }
}

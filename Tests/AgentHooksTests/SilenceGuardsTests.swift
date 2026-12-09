import Foundation
import Testing
@testable import AgentHooks

@Suite struct SilenceGuardsTests {
    func decide(
        _ loudness: Loudness, _ context: ListeningContext, _ configure: (inout NotificationSettings) -> Void = { _ in }
    ) -> SilenceGuards.Decision {
        var settings = NotificationSettings()
        configure(&settings)
        return SilenceGuards.apply(loudness, settings: settings, context: context)
    }

    @Test func nothingChangesInAQuietRoom() {
        let decision = decide(.speech, ListeningContext(focusActive: false, microphoneUsers: [], headphones: false))
        #expect(decision == SilenceGuards.Decision(loudness: .speech, reason: nil))
    }

    @Test func microphoneSilencesSpeakersAndLeavesHeadphonesTheChime() {
        let call = ["us.zoom.xos"]
        #expect(decide(.speech, ListeningContext(microphoneUsers: call, headphones: false)).loudness == .silent)
        #expect(decide(.chime, ListeningContext(microphoneUsers: call, headphones: nil)).loudness == .silent)
        let headphones = decide(.speech, ListeningContext(microphoneUsers: call, headphones: true))
        #expect(headphones.loudness == .chime)
        #expect(headphones.reason == "microphone in use by us.zoom.xos")
        #expect(decide(.speech, ListeningContext(microphoneUsers: call, headphones: false)) { $0.microphoneGuard = false }
            .loudness == .speech)
        #expect(decide(.speech, ListeningContext(microphoneUsers: call, headphones: false)) {
            $0.microphoneGuardExemptions = ["US.ZOOM.XOS"]
        }.loudness == .speech)
    }

    @Test func focusMakesEverythingOneStepQuieter() {
        #expect(decide(.speech, ListeningContext(focusActive: true)).loudness == .chime)
        #expect(decide(.chime, ListeningContext(focusActive: true)).loudness == .silent)
        #expect(decide(.speech, ListeningContext(focusActive: nil)).loudness == .speech)
        #expect(decide(.speech, ListeningContext(focusActive: true)) { $0.respectFocus = false }.loudness == .speech)
    }

    @Test func headphonesOnlyKeepsWordsOffSpeakers() {
        let speakers = ListeningContext(headphones: false)
        #expect(decide(.speech, speakers).loudness == .speech)
        #expect(decide(.speech, speakers) { $0.headphonesOnly = true } == .init(loudness: .chime, reason: "not on headphones"))
        #expect(decide(.chime, speakers) { $0.headphonesOnly = true }.loudness == .chime)
        #expect(decide(.speech, ListeningContext(headphones: true)) { $0.headphonesOnly = true }.loudness == .speech)
    }

    @Test func guardsCombine() {
        let decision = decide(.speech, ListeningContext(focusActive: true, microphoneUsers: ["Dictation"], headphones: true))
        #expect(decision.loudness == .silent)
        #expect(decision.reason == "microphone in use by Dictation; Focus is on")
    }

    @Test func focusIsReadFromTheAssertionsFile() {
        let on = #"{"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsModeIdentifier":"com.apple.donotdisturb.mode.default"}}]}]}"#
        // The shape this Mac wrote with no Focus on: the key is missing, the old record invalidated.
        let off = #"{"data":[{"storeInvalidationRecords":[{"invalidationReason":"user-changed-state"}],"storeInvalidationRequestRecords":[]}]}"#
        #expect(FocusState.isActive(assertions: Data(on.utf8)) == true)
        #expect(FocusState.isActive(assertions: Data(off.utf8)) == false)
        #expect(FocusState.isActive(assertions: Data(#"{"data":[{"storeAssertionRecords":[]}]}"#.utf8)) == false)
        #expect(FocusState.isActive(assertions: Data("not json".utf8)) == nil)
    }

    @Test func aPromptSilencesItsOwnSessionAndRoutineNews() {
        #expect(PromptInterruption.makesObsolete(alertSession: "a", urgent: true, promptSession: "a"))
        #expect(PromptInterruption.makesObsolete(alertSession: "b", urgent: false, promptSession: "a"))
        #expect(PromptInterruption.makesObsolete(alertSession: nil, urgent: false, promptSession: "a"))
        #expect(!PromptInterruption.makesObsolete(alertSession: "b", urgent: true, promptSession: "a"))
        #expect(!PromptInterruption.makesObsolete(alertSession: nil, urgent: true, promptSession: "a"))
    }
}

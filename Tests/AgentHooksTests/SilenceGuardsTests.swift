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

    @Test(arguments: [true, false])
    func aLiveMicrophoneHoldsTheWordsOnAnyOutput(headphones: Bool) {
        let call = ListeningContext(microphone: .inUse, microphoneUsers: ["us.zoom.xos"], headphones: headphones)
        let decision = decide(.speech, call)
        #expect(decision == .init(loudness: .speech, reason: "microphone in use by us.zoom.xos", waitsForMicrophone: true))
        // A chime has no words to hold.
        #expect(decide(.chime, call) == .init(loudness: .chime, reason: nil))
        #expect(decide(.speech, call) { $0.microphoneGuard = false } == .init(loudness: .speech, reason: nil))
    }

    @Test(arguments: [false, nil] as [Bool?])
    func aCallOnSpeakersGetsNoChime(headphones: Bool?) {
        let call = ListeningContext(
            microphone: .inUse, microphoneUsers: ["us.zoom.xos"], headphones: headphones, callOnMicrophone: true)
        #expect(decide(.speech, call) == .init(
            loudness: .speech, reason: "a call is on speakers, no chime; microphone in use by us.zoom.xos",
            waitsForMicrophone: true, chimeAllowed: false))
        #expect(decide(.chime, call)
            == .init(loudness: .silent, reason: "a call is on speakers, no chime", chimeAllowed: false))
        #expect(decide(.chime, call) { $0.microphoneGuard = false } == .init(loudness: .chime, reason: nil))
    }

    @Test func aCallOnHeadphonesKeepsTheChime() {
        let call = ListeningContext(
            microphone: .inUse, microphoneUsers: ["us.zoom.xos"], headphones: true, callOnMicrophone: true)
        #expect(decide(.speech, call).chimeAllowed)
        #expect(decide(.chime, call) == .init(loudness: .chime, reason: nil))
    }

    @Test func onlyACallApplicationAmongTheCountedUsersIsACall() {
        let zoom = AudioProcess(identifier: "us.zoom.xos")
        let dictation = AudioProcess(identifier: "com.example.Dictation")
        let helper = AudioProcess(
            identifier: "helper", executablePath: "/Applications/zoom.us.app/Contents/Frameworks/helper")
        #expect(SilenceGuards.includesCallApplication([dictation, zoom], countedUsers: [dictation.identifier, zoom.identifier]))
        #expect(SilenceGuards.includesCallApplication([helper], countedUsers: ["helper"]))
        #expect(!SilenceGuards.includesCallApplication([dictation], countedUsers: [dictation.identifier]))
        // An exempted call app is not among the counted users.
        #expect(!SilenceGuards.includesCallApplication([zoom], countedUsers: []))
    }

    @Test func wordsAlsoWaitWhileAUseMayStillBeAProbeAndJustAfterOne() {
        #expect(decide(.speech, ListeningContext(microphone: .probing, microphoneUsers: ["Dictation"])).waitsForMicrophone)
        let released = decide(.speech, ListeningContext(microphone: .recentlyReleased, microphoneUsers: ["Dictation"]))
        #expect(released.waitsForMicrophone)
        #expect(released.reason == "microphone released moments ago")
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

    @Test func onlyWordsThatWouldBeSpokenAreHeld() {
        let dictating = ListeningContext(
            focusActive: true, microphone: .inUse, microphoneUsers: ["Dictation"], headphones: true)
        #expect(decide(.speech, dictating) == .init(loudness: .chime, reason: "Focus is on"))
        let speakers = ListeningContext(microphone: .inUse, microphoneUsers: ["Dictation"], headphones: false)
        #expect(decide(.speech, speakers) { $0.headphonesOnly = true }
            == .init(loudness: .chime, reason: "not on headphones"))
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

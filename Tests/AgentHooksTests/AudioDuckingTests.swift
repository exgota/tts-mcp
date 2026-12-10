import Foundation
import Testing
@testable import AgentHooks

@Suite struct AudioDuckingTests {
    static let music = AudioProcess(
        identifier: "com.spotify.client", executablePath: "/Applications/Spotify.app/Contents/MacOS/Spotify")

    func decide(
        playing: [AudioProcess] = [music], microphoneUsers: [String] = [], volume: Float = 1,
        _ configure: (inout NotificationSettings) -> Void = { _ in }
    ) -> AudioDucking.Decision {
        var settings = NotificationSettings()
        configure(&settings)
        return AudioDucking.decide(
            settings: settings, volume: volume, microphoneUsers: microphoneUsers, playing: playing)
    }

    @Test func ducksOnlyWhileSomethingElseIsPlaying() {
        #expect(decide() == .duck)
        #expect(decide(playing: []) == .leave("nothing else is playing"))
        #expect(decide().description == "ducked")
        #expect(decide(playing: []).description == "not ducked: nothing else is playing")
    }

    @Test func theSettingAndASilentLineDecideWithoutLookingAround() {
        var settings = NotificationSettings()
        var reads = 0
        func microphoneUsers() -> [String] { reads += 1; return [] }
        func playing() -> [AudioProcess] { reads += 1; return [Self.music] }
        #expect(AudioDucking.decide(
            settings: settings, volume: 0, microphoneUsers: microphoneUsers(), playing: playing())
            == .leave("the alert is at volume 0"))
        settings.duckOtherAudio = false
        #expect(AudioDucking.decide(
            settings: settings, volume: 1, microphoneUsers: microphoneUsers(), playing: playing())
            == .leave("duck_other_audio is off"))
        #expect(reads == 0)
    }

    @Test func aLiveMicrophoneLeavesAudioAlone() {
        let dictation = ["com.example.dictation"]
        let expected = AudioDucking.Decision.leave("microphone in use by com.example.dictation")
        #expect(decide(microphoneUsers: dictation) == expected)
        // With the guard off the line is spoken, but the call is still not turned down.
        #expect(decide(microphoneUsers: dictation) { $0.microphoneGuard = false } == expected)
        // An exempt app holds the microphone open all the time and is not a call.
        #expect(decide(microphoneUsers: dictation) {
            $0.microphoneGuardExemptions = ["COM.EXAMPLE.DICTATION"]
        } == .duck)
    }

    @Test(arguments: [
        "us.zoom.xos", "us.zoom.CptHost", "com.microsoft.teams", "com.microsoft.teams2",
        "com.microsoft.teams2.modulehost", "com.apple.FaceTime", "com.apple.avconferenced",
        "com.apple.TelephonyUtilities", "Cisco-Systems.Spark", "com.cisco.webexmeetingsapp",
        "com.webex.meetingmanager",
    ])
    func aPlayingCallAppLeavesAudioAlone(identifier: String) {
        let call = AudioProcess(identifier: identifier)
        #expect(decide(playing: [Self.music, call]) == .leave("\(identifier) is playing"))
    }

    @Test(arguments: [
        "/Applications/zoom.us.app/Contents/Frameworks/aomhost.app/Contents/MacOS/aomhost",
        "/Applications/Microsoft Teams.app/Contents/Helpers/Helper.app/Contents/MacOS/Helper",
        "/Applications/Microsoft Teams (work or school).app/Contents/MacOS/MSTeams",
        "/Applications/Webex.app/Contents/MacOS/CiscoCollabHost",
        "/Applications/Cisco Webex Meetings.app/Contents/MacOS/Meeting Center",
    ])
    func aCallAppsHelperIsKnownByWhereItLives(path: String) {
        #expect(AudioDucking.isCallApplication(AudioProcess(identifier: "helper", executablePath: path)))
    }

    @Test(arguments: [
        "com.apple.Music", "com.google.Chrome.helper", "com.apple.WebKit.GPU", "org.videolan.vlc",
        "com.example.zoom-recorder",
    ])
    func otherAppsAreDucked(identifier: String) {
        #expect(decide(playing: [AudioProcess(identifier: identifier)]) == .duck)
    }

    @Test func duckingIsOnUnlessTheSettingsSayOtherwise() throws {
        #expect(NotificationSettings().duckOtherAudio)
        #expect(try !NotificationSettings.parse(Data(#"{"duck_other_audio": false}"#.utf8)).duckOtherAudio)
        #expect(throws: (any Error).self) {
            try NotificationSettings.parse(Data(#"{"duck_other_audio": "no"}"#.utf8))
        }
    }
}

/// Every ducker here has a fake call, or is never asked to duck: no test changes what is heard.
@Suite struct AudioDuckerTests {
    struct Call: Equatable {
        var device: UInt32
        var level: Float
        var rampSeconds: Float
    }

    final class FakeDevice {
        var calls: [Call] = []
        var status: Int32 = 0

        func ducker() -> AudioDucker {
            AudioDucker { device, level, rampSeconds in
                self.calls.append(Call(device: device, level: level, rampSeconds: rampSeconds))
                return self.status
            }
        }
    }

    static let down = Call(device: 7, level: 0.3, rampSeconds: 0.15)
    static let up = Call(device: 7, level: 1, rampSeconds: 0.8)

    @Test func lowersTheOthersAndGivesTheLevelBackOnce() {
        let device = FakeDevice()
        let ducker = device.ducker()
        #expect(ducker.duckOthers(on: 7))
        #expect(ducker.restore())
        #expect(ducker.restore())
        #expect(device.calls == [Self.down, Self.up])
    }

    @Test func theLevelComesBackWhenALineEndsInAnError() {
        struct Interrupted: Error {}
        let device = FakeDevice()
        let ducker = device.ducker()
        func line() throws {
            defer { ducker.restore() }
            ducker.duckOthers(on: 7)
            throw Interrupted()
        }
        #expect(throws: Interrupted.self) { try line() }
        #expect(device.calls == [Self.down, Self.up])
    }

    @Test func nothingIsRestoredWhenNothingWasLowered() {
        let device = FakeDevice()
        let ducker = device.ducker()
        ducker.restore()
        ducker.shutDown()
        #expect(device.calls.isEmpty)
    }

    @Test func aRefusedCallIsStillRestoredAndARefusedRestoreIsTriedAgain() {
        let device = FakeDevice()
        let ducker = device.ducker()
        device.status = -1
        #expect(!ducker.duckOthers(on: 7))
        #expect(!ducker.restore())
        device.status = 0
        #expect(ducker.restore())
        #expect(device.calls == [Self.down, Self.up, Self.up])
    }

    @Test func onlyOneDeviceIsEverHeldDown() {
        let device = FakeDevice()
        let ducker = device.ducker()
        ducker.duckOthers(on: 7)
        ducker.duckOthers(on: 9)
        ducker.restore()
        #expect(device.calls == [
            Self.down, Self.up,
            Call(device: 9, level: 0.3, rampSeconds: 0.15), Call(device: 9, level: 1, rampSeconds: 0.8),
        ])
    }

    @Test func shutDownGivesTheLevelBackAtOnceAndLowersNoMore() {
        let device = FakeDevice()
        let ducker = device.ducker()
        ducker.duckOthers(on: 7)
        ducker.shutDown()
        #expect(!ducker.duckOthers(on: 7))
        ducker.restore()
        #expect(device.calls == [Self.down, Call(device: 7, level: 1, rampSeconds: 0)])
    }

    @Test func withoutTheCallNothingHappens() {
        let ducker = AudioDucker(duck: nil)
        #expect(!ducker.isAvailable)
        #expect(!ducker.duckOthers(on: 7))
        #expect(ducker.restore())
        ducker.shutDown()
    }

    @Test func aMacWithoutTheSymbolGivesNoCall() {
        #expect(!AudioDucker(duck: AudioDucker.systemCall(symbol: "AudioDeviceDuckThatIsNotThere")).isAvailable)
        #expect(!AudioDucker(duck: AudioDucker.systemCall(library: "/nonexistent/library")).isAvailable)
    }

    /// Without this a mistyped name would leave ducking silently off. It resolves the call and does
    /// not make it; it fails on a macOS that has dropped `AudioDeviceDuck`, which is news worth having.
    @Test func thisMacHasTheCall() {
        #expect(AudioDucker().isAvailable)
    }
}

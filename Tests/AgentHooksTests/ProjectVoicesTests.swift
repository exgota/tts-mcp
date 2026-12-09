import Foundation
import Testing
@testable import AgentHooks

@Suite struct ProjectVoicesTests {
    /// A main checkout `alpha`, a linked worktree of it elsewhere, and a plain folder `beta`.
    func makeProjects() throws -> (root: URL, alpha: URL, worktree: URL, beta: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tts-mcp-voices-\(UUID().uuidString)").resolvingSymlinksInPath()
        let alpha = root.appendingPathComponent("code/alpha")
        let worktree = root.appendingPathComponent("worktrees/alpha/feature-branch")
        let beta = root.appendingPathComponent("code/beta")
        for folder in [alpha.appendingPathComponent(".git/worktrees/feature-branch"), worktree.appendingPathComponent("Sources"), beta] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("gitdir: \(alpha.path)/.git/worktrees/feature-branch\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        return (root, alpha, worktree, beta)
    }

    @Test func voicesMatchByNameOrPathAlsoFromAWorktree() throws {
        let projects = try makeProjects()
        defer { try? FileManager.default.removeItem(at: projects.root) }
        var settings = NotificationSettings()
        settings.projectVoices = ["Alpha": "am_michael", projects.root.appendingPathComponent("code").path: "bf_emma"]
        // The path key covers alpha's checkout too and is longer than nothing, so it wins over the name.
        #expect(settings.projectVoice(forDirectory: projects.alpha.path) == "bf_emma")
        #expect(settings.projectVoice(forDirectory: projects.worktree.appendingPathComponent("Sources").path) == "bf_emma")
        settings.projectVoices = ["Alpha": "am_michael", projects.beta.path: "bf_emma"]
        #expect(settings.projectVoice(forDirectory: projects.worktree.appendingPathComponent("Sources").path) == "am_michael")
        #expect(settings.projectVoice(forDirectory: projects.beta.path) == "bf_emma")
        #expect(settings.projectVoice(forDirectory: projects.root.appendingPathComponent("code/betamax").path) == nil)
        #expect(settings.projectVoice(forDirectory: nil) == nil)
    }

    @Test func homeRelativeKeysExpand() throws {
        let projects = try makeProjects()
        defer { try? FileManager.default.removeItem(at: projects.root) }
        var settings = NotificationSettings()
        settings.projectVoices = ["~/code/beta": "bm_george"]
        #expect(settings.projectVoice(forDirectory: projects.beta.path, home: projects.root) == "bm_george")
        #expect(settings.projectVoice(forDirectory: projects.alpha.path, home: projects.root) == nil)
    }

    @Test func sessionCommandsAreRecognizedAndRealTurnsAreNot() {
        #expect(SessionCommand.name(in: "/compact") == "compact")
        #expect(SessionCommand.name(in: "  /Compact keep the test results") == "compact")
        #expect(SessionCommand.name(in: "/model haiku") == "model")
        #expect(SessionCommand.name(in: "/init") == nil)
        #expect(SessionCommand.name(in: "/code-review high") == nil)
        #expect(SessionCommand.name(in: "please /clear the cache") == nil)
        #expect(SessionCommand.name(in: nil) == nil)
    }

    @Test func newSettingsParseAndReject() throws {
        let settings = try NotificationSettings.parse(Data("""
            {"interrupt_on_prompt": false, "respect_focus": false, "microphone_guard": false,
             "microphone_guard_exemptions": ["com.superduper.superwhisper"], "headphones_only": true,
             "duplicate_cooldown_seconds": 5, "project_voices": {"tts-mcp": "am_michael"}}
            """.utf8))
        #expect(!settings.interruptOnPrompt && !settings.respectFocus && !settings.microphoneGuard && settings.headphonesOnly)
        #expect(settings.microphoneGuardExemptions == ["com.superduper.superwhisper"])
        #expect(settings.duplicateCooldownSeconds == 5 && settings.projectVoices == ["tts-mcp": "am_michael"])
        let defaults = NotificationSettings()
        #expect(defaults.interruptOnPrompt && defaults.respectFocus && defaults.microphoneGuard && !defaults.headphonesOnly)
        #expect(defaults.duplicateCooldownSeconds == 3 && defaults.projectVoices.isEmpty)
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"headphones_only": "yes"}"#.utf8)) }
        #expect(try NotificationSettings.parse(Data(#"{"chime_only": 1}"#.utf8)).chimeOnly)
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"project_voices": {"a": 3}}"#.utf8)) }
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"microphone_guard_exemptions": "zoom"}"#.utf8)) }
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"duplicate_cooldown_seconds": -1}"#.utf8)) }
    }
}

import Foundation
import Testing
@testable import AgentHooks

@Suite struct SpokenSummaryTests {
    @Test func openingDropsAsidesAndKeepsTheOutcome() {
        let message = """
            v1.2 is committed (`f8c2eed`) and quality improved, but the latency and disk targets were missed. \
            Warm 3 s p95 is 95.5 ms against the 65 ms gate.

            ## Gates
            | gate | target |
            """
        #expect(SpokenSummary.opening(of: message)
            == "v1.2 is committed and quality improved, but the latency and disk targets were missed.")
    }

    @Test func terseOpeningTakesTheNextProseSentence() {
        #expect(SpokenSummary.opening(of: "we're good. the main thread finished all five steps and every check passed.\n\n- **saved:** yes")
            == "we're good. the main thread finished all five steps and every check passed.")
        #expect(SpokenSummary.opening(of: "committed and settled.\n\n- **commit:** `edd0c7d` on main")
            == "committed and settled.")
    }

    @Test func linksCodeAndHeadingsAreSkipped() {
        #expect(SpokenSummary.opening(of: "2.2 (build 8) is live and marked latest: https://github.com/o/r/releases/tag/v2.2\n\nMore.")
            == "2.2 is live and marked latest.")
        #expect(SpokenSummary.opening(of: "```swift\nlet x = 1\n```\nThe build passed after the fix to [the parser](src/Parser.swift).")
            == "The build passed after the fix to the parser.")
        #expect(SpokenSummary.opening(of: "## Result\n\n**All** tests pass on main.") == "All tests pass on main.")
        #expect(SpokenSummary.opening(of: "Use e.g. the fast path. Then stop.") == "Use e.g. the fast path.")
        #expect(SpokenSummary.opening(of: "The tag is signed and committed as `exgota <exgota@users.noreply.github.com>`.")
            == "The tag is signed and committed as exgota.")
    }

    @Test func longOpeningIsCutAtAClause() {
        let message = "The migration ran on staging and every table converted cleanly, although the orders table "
            + "took eleven minutes because of an index rebuild that I did not expect at all."
        #expect(SpokenSummary.opening(of: message) == "The migration ran on staging and every table converted cleanly.")
    }

    @Test func questionsAreDetected() {
        #expect(SpokenSummary.asksQuestion("The branches are merged.\n\nI'd delete both. Want me to?"))
        #expect(SpokenSummary.asksQuestion("Which do you want: the backfill or the rewrite?\n\nDetails below."))
        #expect(!SpokenSummary.asksQuestion("All done. Nothing needs you."))
    }

    @Test func modelLinesAreValidated() {
        #expect(LanguageModelSummary.validated("Build passed, no push", asksDeveloper: false)
            == .summary("Build passed, no push.", asksDeveloper: false))
        #expect(LanguageModelSummary.validated("Fixed `main.swift`", asksDeveloper: false) == .rejected("markup"))
        #expect(LanguageModelSummary.validated("Done", asksDeveloper: false) == .rejected("1 words"))
    }

    @Test func turnSummaryAddsTheQuestion() {
        let result = TurnSummary.make(from: "The build failed in AuthTokenTests. Want me to fix it?", settings: NotificationSettings())
        #expect(result.line == "The build failed in AuthTokenTests. It has a question for you.")
        #expect(result.source == "first_sentence")
        #expect(TurnSummary.make(from: nil, settings: NotificationSettings()).line == "")
    }
}

@Suite struct HookEventTests {
    @Test func stopInputParses() throws {
        let json = """
            {"session_id": "abc", "cwd": "/tmp/x", "hook_event_name": "Stop", "stop_hook_active": false,
             "last_assistant_message": "Done.", "background_tasks": [{"id": "1"}], "session_crons": [],
             "future_field": {"nested": true}}
            """
        let event = try #require(HookEvent(json: Data(json.utf8)))
        #expect(event == HookEvent(
            name: "Stop", sessionIdentifier: "abc", workingDirectory: "/tmp/x", lastAssistantMessage: "Done.",
            pendingWork: 1))
        #expect(HookEvent(json: Data("not json".utf8)) == nil)
        #expect(HookEvent(json: Data(#"{"session_id": "abc"}"#.utf8)) == nil)
    }

    @Test func projectNameFollowsWorktreesToTheMainCheckout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tts-mcp-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("website")
        let worktree = root.appendingPathComponent("worktrees/feature-a1b2c3")
        try FileManager.default.createDirectory(at: main.appendingPathComponent(".git/worktrees/feature-a1b2c3"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "gitdir: \(main.path)/.git/worktrees/feature-a1b2c3\n".write(
            to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(ProjectName.of(directory: main.path) == "website")
        #expect(ProjectName.of(directory: worktree.appendingPathComponent("Sources").path) == "website")
        #expect(ProjectName.of(directory: root.path) == root.lastPathComponent)
        // Relative gitdir (git worktree add with worktree.useRelativePaths), and a submodule.
        let relative = root.appendingPathComponent("worktrees/relative")
        try FileManager.default.createDirectory(at: relative.appendingPathComponent("deep/er"), withIntermediateDirectories: true)
        try "gitdir: ../../website/.git/worktrees/relative\n".write(
            to: relative.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(ProjectName.of(directory: relative.appendingPathComponent("deep/er").path) == "website")
        let submodule = main.appendingPathComponent("vendor/library")
        try FileManager.default.createDirectory(at: submodule, withIntermediateDirectories: true)
        try "gitdir: ../../.git/modules/library\n".write(
            to: submodule.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(ProjectName.of(directory: submodule.path) == "library")
        #expect(ProjectName.of(directory: FileManager.default.homeDirectoryForCurrentUser.path) == nil)
    }

    @Test func ledgerRoundTrips() {
        let ledger = TurnLedger(directory: FileManager.default.temporaryDirectory.appendingPathComponent("tts-mcp-ledger-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: ledger.directory) }
        let date = Date(timeIntervalSince1970: 1_800_000_000.25)
        ledger.record(.turn, session: "a/b c", at: date, title: "Fix the login")
        let entry = ledger.read(.turn, session: "a/b c")
        #expect(entry?.date == date && entry?.title == "Fix the login")
        #expect(ledger.read(.spoke, session: "a/b c") == nil)
    }
}

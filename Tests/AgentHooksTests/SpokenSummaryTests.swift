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

    @Test func aCutDoesNotStopInsideAQuotation() {
        let request = "before it is sent i need your answer on one thing: may i file the bug report under your "
            + "name, titled \"crash: Save on Exit\"? i'd attach the log first."
        #expect(SpokenSummary.request(in: "The edition is built.\n\n" + request)
            == "before it is sent i need your answer on one thing: may i file the bug report under your name?")
    }

    @Test func longOpeningIsCutAtAClause() {
        let message = "The migration ran on staging and every table converted cleanly, although the orders table "
            + "took eleven minutes because of an index rebuild that I did not expect at all."
        #expect(SpokenSummary.opening(of: message) == "The migration ran on staging and every table converted cleanly.")
    }

    @Test func anOpeningThatOnlyAnswersThePersonIsSkipped() {
        #expect(SpokenSummary.opening(of: "You're right. The retry loop never reset its counter, so I moved the reset.")
            == "The retry loop never reset its counter, so I moved the reset.")
        #expect(SpokenSummary.opening(of: "Fair enough on that one.\n\nThe chart now reads from the cached totals.")
            == "The chart now reads from the cached totals.")
        #expect(SpokenSummary.opening(of: "Yes, and the route is in place for all three regions.")
            == "The route is in place for all three regions.")
        #expect(SpokenSummary.opening(of: "yes, and the route is in place for all three regions.")
            == "the route is in place for all three regions.")
        #expect(SpokenSummary.opening(of: "Good catch: the cache key ignored the locale.") == "The cache key ignored the locale.")
        // The short words answer only directly before punctuation.
        #expect(SpokenSummary.opening(of: "No tests failed on the release branch.") == "No tests failed on the release branch.")
        #expect(SpokenSummary.opening(of: "Right now the importer is running the last batch.")
            == "Right now the importer is running the last batch.")
        // An answer with nothing after it is all there is to say.
        #expect(SpokenSummary.opening(of: "Agreed.\n\n- **commit:** `edd0c7d`") == "Agreed.")
        #expect(SpokenSummary.acknowledgement("You were right about the cache.") == .whole)
        #expect(SpokenSummary.acknowledgement("You were right about the cache, so I removed it.") == .none)
    }

    @Test func aLabelledSummaryIsTheOutcome() {
        let underHeading = """
            I looked at the three call sites first and traced each one back to the loader.

            ## Summary

            The leak is in the image cache, and the fix is on the branch.

            ## Details
            - one
            """
        #expect(SpokenSummary.opening(of: underHeading) == "The leak is in the image cache, and the fix is on the branch.")
        #expect(SpokenSummary.opening(of: "Here is what I found in the logs.\n\n**TL;DR:** the deploy is healthy and nothing regressed.")
            == "the deploy is healthy and nothing regressed.")
        #expect(SpokenSummary.opening(of: "Some context first.\n\nBottom line: ship the smaller model.") == "ship the smaller model.")
        // A heading names only the block directly under it.
        #expect(SpokenSummary.opening(of: "The audit is finished.\n\n## Summary\n\n| a | b |\n\nTables follow.")
            == "The audit is finished.")
    }

    @Test func theClosingQuestionIsSpokenInItsOwnWords() {
        #expect(SpokenSummary.request(in: "The branches are merged.\n\nShould I delete the two stale ones as well?")
            == "Should I delete the two stale ones as well?")
        #expect(SpokenSummary.request(in: "Which do you want: the backfill or the rewrite?\n\nDetails below.\n\n- one\n- two")
            == "Which do you want: the backfill or the rewrite?")
        // A terse question takes the sentence it follows.
        #expect(SpokenSummary.request(in: "The branches are merged.\n\nI'd delete both. Want me to?") == "I'd delete both. Want me to?")
        #expect(SpokenSummary.request(in: "The branches are merged.\n\nThoughts?") == SpokenSummary.requestWithoutWords)
        // A question in the middle is answered by what follows it.
        #expect(SpokenSummary.request(in: "One.\n\nWhy did it fail? The token had expired.\n\nThree.\n\nFour.\n\nFive is done.") == nil)
        #expect(SpokenSummary.request(in: "All done. Nothing needs you.") == nil)
    }

    @Test func aStatementThatNeedsThePersonIsARequest() {
        #expect(SpokenSummary.request(in: "The build is staged.\n\nThe production deploy needs your approval before I continue.")
            == "The production deploy needs your approval before I continue.")
        #expect(SpokenSummary.request(in: "Both layouts work. Which one ships is your call.\n\n- a\n- b")
            == "Which one ships is your call.")
        #expect(SpokenSummary.request(in: "Everything is merged. It no longer needs you for the release.") == nil)
        #expect(SpokenSummary.request(in: "I left the flag off, which matches your call to wait.") == nil)
        #expect(SpokenSummary.request(in: "The reports are exported.\n\n**waiting on you**\n\n- archiving the old dashboard without a backup. i'd archive it.\n- the second one")
            == "waiting on you: archiving the old dashboard without a backup.")
        #expect(SpokenSummary.request(in: "The reports are exported.\n\nWaiting on you.") == SpokenSummary.requestWithoutWords)
        #expect(SpokenSummary.request(in: "The migration is running.\n\nTo finish the last two steps, I still need from you:\n\n1. The staging password.\n2. A cutover date.")
            == "To finish the last two steps, I still need from you: The staging password.")
        #expect(SpokenSummary.request(in: "The scan came back.\n\n**what i need from you**\n\nrenew the certificate yourself. it takes a minute.")
            == "what i need from you: renew the certificate yourself.")
        // Dialogue in a story, and a description of something else that needs the person's things.
        #expect(SpokenSummary.request(in: "She sets the cup down and waits. \"So tell me when you have decided.\"") == nil)
        #expect(SpokenSummary.request(in: "The scene is drafted.\n\n“Are you coming?” she asks.") == nil)
        #expect(SpokenSummary.request(in: "All done. Gateway: a service whose console needs your cloud login, so it isn't public.") == nil)
        // A denial after the words, a condition before them, and the words as a name.
        #expect(SpokenSummary.request(in: "All five lanes are running. Machine: load 2.5, needs you: nothing.") == nil)
        #expect(SpokenSummary.request(in: "The app is in your menu bar. An amber mark appears when one needs you.") == nil)
        #expect(SpokenSummary.needsThePerson("Tell me which region to start with."))
        #expect(!SpokenSummary.needsThePerson("You don't need to do anything, it is not waiting on you."))
    }

    @Test func theLineJoinsTheOutcomeAndTheRequest() {
        #expect(SpokenSummary.line(for: "The build failed in AuthTokenTests.\n\n- log attached\n\nShould I revert the token change?")
            == "The build failed in AuthTokenTests. Should I revert the token change?")
        // A message that opens with its request says it once.
        #expect(SpokenSummary.line(for: "Which do you want: the backfill or the rewrite?\n\nDetails below.")
            == "Which do you want: the backfill or the rewrite?")
        #expect(SpokenSummary.line(for: "I'd delete both. Want me to?") == "I'd delete both. Want me to?")
        #expect(SpokenSummary.line(for: "Everything is merged.\n\n**waiting on you**\n\n- the changelog wording")
            == "Everything is merged. waiting on you: the changelog wording.")
        #expect(SpokenSummary.line(for: "All five steps finished and every check passed.") == "All five steps finished and every check passed.")
        #expect(SpokenSummary.line(for: "```\ncode only\n```") == "")
        // Together too long: the outcome keeps its first clause and the request is spoken whole.
        let long = "the importer held up: about 2% failures outside dates, and the encoding only explains some of the gaps.\n\n"
            + "should i run the revised plan, where sam fixes the batch joins and the four issues and i check it against your notes?"
        #expect(SpokenSummary.line(for: long) == "the importer held up: about 2% failures outside dates. "
            + "should i run the revised plan, where sam fixes the batch joins and the four issues and i check it against your notes?")
    }

    @Test func aNoteIsCleanedAndKeptShort() {
        #expect(SpokenSummary.note("The **migration** ran clean (`f8c2eed`).\nTwo tables need a look") 
            == "The migration ran clean. Two tables need a look.")
        #expect(SpokenSummary.note("  \n ") == "")
        #expect(SpokenSummary.words(SpokenSummary.note(String(repeating: "word ", count: 90))).count == SpokenSummary.noteWordLimit)
    }

    @Test func turnSummaryAddsTheQuestion() {
        let result = TurnSummary.make(from: "The build failed in AuthTokenTests. Want me to fix it?")
        #expect(result.line == "The build failed in AuthTokenTests. Want me to fix it?")
        #expect(result.source == "first_sentence" && result.request == "Want me to fix it?")
        #expect(TurnSummary.make(from: "The build passed on main.").request == "")
        #expect(TurnSummary.make(from: nil).line == "")
        #expect(TurnSummary.make(from: nil).request == nil)
    }

    @Test func aNoteFromTheAgentReplacesTheSummary() {
        let result = TurnSummary.make(from: "A long report.", note: "Tests pass. One flaky test is quarantined.")
        #expect(result.line == "Tests pass. One flaky test is quarantined." && result.source == "agent_note")
        #expect(result.request == nil)
        #expect(TurnSummary.make(from: "The report is written.", note: " ").source == "first_sentence")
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
        let speak = #"{"session_id": "abc", "hook_event_name": "PostToolUse", "tool_name": "mcp__tts-mcp__speak", "tool_input": "#
        #expect(HookEvent(json: Data((speak + #"{"text": "Tests pass.", "when": "turn_end"}}"#).utf8))?.turnEndNote == "Tests pass.")
        #expect(HookEvent(json: Data((speak + #"{"text": "Tests pass.", "when": "now"}}"#).utf8))?.turnEndNote == nil)
        #expect(HookEvent(json: Data((speak + #"{"text": "Tests pass."}}"#).utf8))?.turnEndNote == nil)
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
        ledger.record(.note, session: "a/b c", at: date, title: "Tests pass.")
        #expect(ledger.read(.note, session: "a/b c")?.title == "Tests pass.")
    }

    @Test func aPendingNoteIsClaimedOnce() {
        let ledger = TurnLedger(directory: FileManager.default.temporaryDirectory.appendingPathComponent("tts-mcp-ledger-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: ledger.directory) }
        #expect(!ledger.claimPendingNote("Tests pass."))
        ledger.recordPendingNote("Tests pass.", at: Date())
        #expect(!ledger.claimPendingNote("Another line."))
        #expect(ledger.claimPendingNote("Tests pass."))
        #expect(!ledger.claimPendingNote("Tests pass."))
    }
}

@Suite struct QuotationCheckTests {
    let message = """
        Done. The export now runs in **four seconds** (`a1b2c3d`), and all 212 tests pass.

        ```sh
        rm -rf build
        ```

        One thing is left: the old cache folder is still on disk. Want me to delete it?
        """

    @Test func aLineThatQuotesTheMessageHolds() {
        // The aside in parentheses is passed over inside one stretch.
        #expect(QuotationCheck.stretches(of: "The export now runs in four seconds, and all 212 tests pass.", in: message) == 1)
        #expect(QuotationCheck.stretches(of: "The export now runs in four seconds. Want me to delete it?", in: message) == 2)
        #expect(QuotationCheck.holds(for: SpokenSummary.line(for: message), in: message))
    }

    @Test func aWordTheMessageLacksFails() {
        #expect(QuotationCheck.stretches(of: "The export failed.", in: message) == nil)
        #expect(!QuotationCheck.holds(for: "All 213 tests pass.", in: message))
        // Fenced code is not something the agent said.
        #expect(QuotationCheck.stretches(of: "rm build", in: message) == nil)
    }

    @Test func aWordLeftOutOfTheMiddleOfASentenceFails() {
        #expect(!QuotationCheck.holds(for: "The migration is complete.", in: "The migration is not complete."))
        #expect(!QuotationCheck.holds(for: "I deleted the database.", in: "I never deleted the database."))
        #expect(!QuotationCheck.holds(for: "Latency is 5% on the new build.", in: "Latency is < 10 ms and error rate is > 5% on the new build."))
        #expect(!QuotationCheck.holds(for: "The balance is 40.", in: "The balance is -40."))
        // Halves of two sentences joined into one.
        #expect(!QuotationCheck.holds(for: "The build passed. The tests failed.", in: "The build failed. The tests passed."))
        // Words of the message in an order it never had.
        #expect(!QuotationCheck.holds(for: "The cache tests delete the export", in: message))
    }

    @Test func whatIsNotReadAloudMayBePassedOver() {
        let links = "I updated [Daemon.swift](/p/Sources/Daemon.swift:12), [HookCommand.swift](/p/HookCommand.swift:40) "
            + "and [main.swift](/p/main.swift:3) so the daemon logs it. Do you want [the docs](docs/architecture.md) updated too?"
        #expect(QuotationCheck.stretches(of: SpokenSummary.line(for: links), in: links) == 1)
        let commits = "The retry fix (`a1b2c3d`), the docs (`d4e5f6a`), the tag (`0f9e8d7`) and CI (`run 12`) are all on main now. Should I delete the branch?"
        #expect(QuotationCheck.stretches(of: SpokenSummary.line(for: commits), in: commits) == 1)
        #expect(QuotationCheck.holds(for: "The new build is 3x faster than the old one.", in: "The new build is **3**x faster than the old one."))
        #expect(QuotationCheck.holds(for: "All tests pass.", in: "```\r\ncode\r\n```\r\n\r\nAll tests pass."))
        // Three backticks opened and closed on one line are not a fence.
        let inline = "The fix is in.\n\n```npm test``` ran clean.\n\nShould I merge it?"
        #expect(QuotationCheck.holds(for: "The fix is in. Should I merge it?", in: inline))
        // A word inside an aside may be taken or passed over.
        let asides = "frog pushed `a/reader` (a data and key reader) and `a/layout` (a matrix rebuild where it fails)."
        #expect(QuotationCheck.holds(for: "frog pushed a/reader and a/layout, a matrix rebuild where it fails.", in: asides))
        // A sentence that opens with an image begins, for speech, after it.
        #expect(QuotationCheck.holds(for: "All done. Want a dark version?", in: "All done.\n\n![diagram](a.png) Want a dark version?"))
    }

    @Test func aRuleBuiltLineIsCountedAndTheAgentsOwnIsLeftAlone() {
        let result = TurnSummary.make(from: message)
        #expect(result.withheld == nil && result.stretches != nil)
        #expect(result.source == "first_sentence")
        // The agent's own line is not taken from the message and is not checked against it.
        let note = TurnSummary.make(from: message, note: "Export is fast now.")
        #expect(note.line == "Export is fast now." && note.withheld == nil)
    }
}

@Suite struct WriterFaultTests {
    @Test func aComparisonIsNotMarkup() {
        let message = "Latency is < 10 ms and error rate is > 5% on the new build."
        #expect(SpokenSummary.opening(of: message) == message)
        #expect(SpokenSummary.opening(of: "Mail <dev@example.com> bounced twice.") == "Mail bounced twice.")
    }

    @Test func anAsideThatEndsTheSentenceIsKeptWhenItIsAClause() {
        #expect(SpokenSummary.opening(of: "All tests pass (except the 3 integration tests, which fail).")
            == "All tests pass, except the 3 integration tests, which fail.")
        #expect(SpokenSummary.opening(of: "2.2 (build 8) is live and marked latest (see the notes).") == "2.2 is live and marked latest.")
        #expect(SpokenSummary.opening(of: "The parser (the one that reads the old format too) is fixed.") == "The parser is fixed.")
    }

    @Test func whatTheAgentStruckOutIsNeitherSaidNorQuotable() {
        let message = "~~The release passed all checks.~~ The release failed the signing check."
        #expect(SpokenSummary.opening(of: message) == "The release failed the signing check.")
        #expect(!QuotationCheck.holds(for: "The release passed all checks.", in: message))
        #expect(SpokenSummary.opening(of: "The release is safe to deploy (only after the database migration finishes)")
            == "The release is safe to deploy, only after the database migration finishes.")
    }

    @Test func aCutQuestionIsStillAQuestion() {
        let message = "Should I merge it now, or wait until the nightly run has finished on all three platforms and the release notes are signed off by legal and then merge?"
        #expect(SpokenSummary.request(in: message) == "Should I merge it now?")
    }

    @Test func aSentenceWithNoClauseIsNotCutOnAConnective() {
        let whole = "The report looks fine to me and the index rebuild is the one thing that did not finish."
        #expect(SpokenSummary.opening(of: whole) == whole)
        let long = "The report that covers every single one of the forty two services in the fleet looks fine to me and the index rebuild is the one thing that did not finish before the deadline we set."
        #expect(SpokenSummary.opening(of: long) == "The report that covers every single one of the forty two services in the fleet looks fine.")
    }

    @Test func aListThatOpensTheMessageIsSaidUnderItsHeading() {
        #expect(SpokenSummary.opening(of: "## What did not get done\n\n- The production migration ran against the live database.\n- The cache was warmed.")
            == "What did not get done: The production migration ran against the live database.")
        // A paragraph under a heading, and a list under a summary heading, are said as before.
        #expect(SpokenSummary.opening(of: "## Result\n\n**All** tests pass on main.") == "All tests pass on main.")
        #expect(SpokenSummary.opening(of: "## Summary\n\n- The build passed.") == "The build passed.")
    }

    @Test func aVeryLongMessageIsReadByItsStartAndEnd() {
        let filler = String(repeating: "A line of log output that nobody will hear.\n", count: 3_000)
        let message = "The audit is finished.\n\n" + filler + "\nShould I push the release now?"
        let bounded = TurnSummary.bounded(message)
        #expect(bounded.count <= TurnSummary.messageCharacterLimit + 2)
        #expect(TurnSummary.make(from: message).line == "The audit is finished. Should I push the release now?")
        #expect(TurnSummary.bounded("short") == "short")
    }
}

@Suite struct SpokenLineHistoryTests {
    @Test func linesAreListedNewestFirstAndARejectedOneIsKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = SpokenLineHistory(
            recentDirectory: folder.appendingPathComponent("recent"), rejectedDirectory: folder.appendingPathComponent("rejected"))
        #expect(history.recent(limit: 5).isEmpty)
        for (index, line) in ["first", "second", "third"].enumerated() {
            history.record(SpokenLineHistory.Entry(
                date: 1_000 + Double(index), session: "session-\(index)", speaker: "site", source: "first_sentence",
                line: line, stretches: 1, message: "the \(line) message"))
        }
        #expect(history.recent(limit: 2, now: Date(timeIntervalSince1970: 1_010)).map(\.line) == ["third", "second"])
        let second = history.recent(limit: 2, now: Date(timeIntervalSince1970: 1_010))[1]
        try history.reject(second, reason: "it skipped the question")
        let rejected = history.rejected()
        #expect(rejected.count == 1)
        #expect(rejected[0].line == "second" && rejected[0].message == "the second message")
        #expect(rejected[0].reason == "it skipped the question")
        // A line keeps its name while others arrive, and lines past two days are neither listed nor kept.
        #expect(SpokenLineHistory.identifier(of: second) == SpokenLineHistory.identifier(of: rejected[0]))
        let later = 1_000 + SpokenLineHistory.retention + 100
        #expect(history.recent(limit: 5, now: Date(timeIntervalSince1970: later)).isEmpty)
        history.record(SpokenLineHistory.Entry(
            date: later, session: "session-9", speaker: nil, source: "first_sentence", line: "fourth", message: "the fourth message"))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("recent").path)
        #expect(names.count == 1)
    }

    @Test func expiredLinesAreRemovedWithoutANewOneAndRejectedOnesStay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = SpokenLineHistory(
            recentDirectory: folder.appendingPathComponent("recent"), rejectedDirectory: folder.appendingPathComponent("rejected"))
        func entry(_ date: Double, _ line: String) -> SpokenLineHistory.Entry {
            SpokenLineHistory.Entry(date: date, session: line, speaker: nil, source: "first_sentence", line: line, message: line)
        }
        history.record(entry(1_000, "old"))
        history.record(entry(5_000, "newer"))
        try history.reject(entry(1_000, "old"), reason: nil)
        #expect(history.removeExpired(now: Date(timeIntervalSince1970: 1_000 + SpokenLineHistory.retention)) == 0)
        #expect(history.removeExpired(now: Date(timeIntervalSince1970: 2_000 + SpokenLineHistory.retention)) == 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: history.recentDirectory.path)
        #expect(names.count == 1 && names[0].contains("newer"))
        #expect(history.rejected().map(\.line) == ["old"])
    }
}

@Suite struct SettingsUpdateTests {
    @Test func aChangeKeepsTheOtherKeysAndRefusesAValueTheFileWouldNotAccept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"interrupt_on_prompt": false}"#.utf8).write(to: url)
        try NotificationSettings.update(["voice": "am_adam", "volume": NSDecimalNumber(string: "0.3")], at: url)
        let (settings, problem) = NotificationSettings.load(from: url)
        #expect(problem == nil)
        #expect(settings.voice == "am_adam" && settings.volume == 0.3 && settings.interruptOnPrompt == false)
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains(#""volume" : 0.3"#))
        #expect(throws: (any Error).self) { try NotificationSettings.update(["volume": 3], at: url) }
        #expect(NotificationSettings.load(from: url).settings.volume == 0.3)
        // A missing file is created.
        let fresh = url.deletingLastPathComponent().appendingPathComponent("settings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fresh) }
        try NotificationSettings.update(["voice": "bf_emma"], at: fresh)
        #expect(NotificationSettings.load(from: fresh).settings.voice == "bf_emma")
    }

    @Test func aLinkIsWrittenThroughAndAFileThatCannotBeChangedIsLeftAlone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("dotfiles"), withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("dotfiles/notifications.json")
        let link = folder.appendingPathComponent("notifications.json")
        try Data(#"{"volume": 0.3, "summary_over_seconds": 20.5, "future_key": [1.1]}"#.utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/notifications.json")
        try NotificationSettings.update(["voice": "am_adam"], at: link)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "dotfiles/notifications.json")
        let text = String(decoding: try Data(contentsOf: target), as: UTF8.self)
        // Values that were not changed read as they did.
        #expect(text.contains(#""volume" : 0.3"#) && text.contains("20.5") && text.contains("1.1") && text.contains("am_adam"))
        #expect((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int) == 0o600)
        // A file that may not be written is not replaced.
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: target.path)
        #expect(throws: (any Error).self) { try NotificationSettings.update(["voice": "bf_emma"], at: link) }
        #expect(String(decoding: try Data(contentsOf: target), as: UTF8.self) == text)
    }

    @Test func voiceAndVolumeAreChecked() throws {
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"volume": true}"#.utf8)) }
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"volume": 1.5}"#.utf8)) }
        #expect(throws: (any Error).self) { try NotificationSettings.parse(Data(#"{"voice": ""}"#.utf8)) }
        let settings = try NotificationSettings.parse(Data(#"{"voice": "af_bella", "volume": 0}"#.utf8))
        #expect(settings.voice == "af_bella" && settings.volume == 0)
    }
}

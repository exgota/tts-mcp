import Foundation
import Testing
@testable import AgentHooks

@Suite struct TurnLedgerTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func after(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func withLedger(_ body: (TurnLedger) throws -> Void) rethrows {
        let ledger = TurnLedger(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("tts-mcp-ledger-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: ledger.directory) }
        try body(ledger)
    }

    /// The turn's length as the Stop hook measures it.
    func turnSeconds(_ ledger: TurnLedger, stoppedAt date: Date) -> Double? {
        ledger.read(.turn, session: "s").map { date.timeIntervalSince($0.date) }
    }

    @Test func aMessageSentWhileATurnRunsKeepsItsStart() {
        withLedger { ledger in
            #expect(!ledger.recordPrompt(session: "s", turnIdentifier: "first", at: start, title: "Release audit"))
            ledger.record(.spoke, session: "s", at: after(30))
            ledger.record(.note, session: "s", at: after(40), title: "The audit is done.")
            #expect(ledger.recordPrompt(session: "s", turnIdentifier: "first", at: after(67), title: "Release audit"))
            // Counted from the message this turn would be 12 s long and only chime.
            #expect(turnSeconds(ledger, stoppedAt: after(79)) == 79)
            #expect(ledger.read(.turn, session: "s")?.title == "Release audit")
            // Both were made before the message and still belong to the turn.
            #expect(ledger.read(.spoke, session: "s")!.date >= ledger.read(.turn, session: "s")!.date)
            #expect(ledger.read(.note, session: "s")!.date >= ledger.read(.turn, session: "s")!.date)
        }
    }

    @Test func anInterruptedTurnLeavesNothingToTheNextOne() {
        withLedger { ledger in
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: start)
            ledger.record(.spoke, session: "s", at: after(30))
            ledger.record(.note, session: "s", at: after(40), title: "The audit is done.")
            // An interrupt sends no Stop; only the identifier tells that the turn is over.
            #expect(!ledger.recordPrompt(session: "s", turnIdentifier: "second", at: after(600)))
            #expect(turnSeconds(ledger, stoppedAt: after(610)) == 10)
            #expect(ledger.read(.spoke, session: "s")!.date < ledger.read(.turn, session: "s")!.date)
            #expect(ledger.read(.note, session: "s")!.date < ledger.read(.turn, session: "s")!.date)
        }
    }

    @Test func withoutAnIdentifierAPromptJoinsUntilTheTurnEnds() {
        withLedger { ledger in
            #expect(!ledger.recordPrompt(session: "s", turnIdentifier: nil, at: start))
            #expect(ledger.recordPrompt(session: "s", turnIdentifier: nil, at: after(67)))
            #expect(turnSeconds(ledger, stoppedAt: after(79)) == 79)
            ledger.record(.turnEnd, session: "s", at: after(79))
            #expect(!ledger.recordPrompt(session: "s", turnIdentifier: nil, at: after(100)))
            #expect(turnSeconds(ledger, stoppedAt: after(110)) == 10)
        }
    }

    @Test func aPersonWhoJoinsATurnMakesItTheirs() {
        withLedger { ledger in
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: start, delegated: true)
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: after(5), delegated: true)
            #expect(ledger.read(.delegated, session: "s")?.date == start)
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: after(10))
            #expect(ledger.read(.delegated, session: "s") == nil)
            // An agent's message into the person's turn does not take it from them.
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: after(15), delegated: true)
            #expect(ledger.read(.delegated, session: "s") == nil)
        }
    }

    @Test func onlyATurnThatIsNothingButACommandIsQuiet() {
        withLedger { ledger in
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: start, command: "compact")
            #expect(ledger.read(.command, session: "s")?.title == "compact")
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: after(5))
            #expect(ledger.read(.command, session: "s") == nil)
            // A command sent into a running turn does not silence it.
            ledger.recordPrompt(session: "s", turnIdentifier: "first", at: after(10), command: "status")
            #expect(ledger.read(.command, session: "s") == nil)
        }
    }

    @Test func aThreadIsActiveFromItsLatestMessage() {
        withLedger { ledger in
            ledger.recordPrompt(session: "other", turnIdentifier: "first", at: start, title: "Long migration")
            ledger.recordPrompt(session: "other", turnIdentifier: "first", at: after(7200), title: "Long migration")
            #expect(ledger.titlesOfSessions(promptedSince: after(3600), except: "s") == ["Long migration"])
        }
    }

    @Test func theTurnIdentifierIsReadFromEitherProgram() throws {
        func identifier(_ field: String) throws -> String? {
            let json = #"{"hook_event_name":"UserPromptSubmit","session_id":"P","prompt":"x"\#(field)}"#
            return try #require(HookEvent(json: Data(json.utf8))).turnIdentifier
        }
        #expect(try identifier(#","prompt_id":"claude-turn""#) == "claude-turn")
        #expect(try identifier(#","turn_id":"codex-turn""#) == "codex-turn")
        #expect(try identifier("") == nil)
    }
}

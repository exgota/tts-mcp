import AgentHooks
import Foundation

/// `tts-mcp history`: the lines finished turns sent to be spoken, and those given up while the
/// microphone was in use, newest first, and what to do with one that was wrong.
///
///     tts-mcp history [COUNT]                       the latest lines (5 unless COUNT is given)
///     tts-mcp history --reject [NAME] [--because TEXT]
///                                                   keep the line with that name, or the latest
///                                                   finished turn's, as a wrong one
///     tts-mcp history --replay                      what the rules say today for each rejected line
enum HistoryCommand {
    static func run(_ arguments: [String]) {
        let history = SpokenLineHistory()
        var remaining = arguments[...]
        var count = 5
        var name: String?
        var reject = false
        var replay = false
        var reason: String?
        while let argument = remaining.popFirst() {
            switch argument {
            case "--reject":
                reject = true
                if let next = remaining.first, !next.hasPrefix("--") { name = remaining.popFirst() }
            case "--replay": replay = true
            case "--because":
                guard let text = remaining.popFirst() else { fail("--because needs the reason") }
                reason = text
            default:
                guard let number = Int(argument), number > 0 else { fail("unknown history argument '\(argument)'") }
                count = number
            }
        }
        if replay { return printReplay(history) }
        if reject {
            // A name, not a place in the list: other threads may speak between the listing and this.
            guard let entry = lineToReject(named: name, among: history.recent(limit: .max))
            else {
                fail(name.map { "there is no line named '\($0)'; `tts-mcp history` lists the recent ones" }
                    ?? "there is no finished turn's line to reject; `tts-mcp history` lists what there is")
            }
            do {
                let url = try history.reject(entry, reason: reason)
                print("Kept as a wrong line: \(url.path)")
                print("  \(entry.withheld ?? entry.line)")
                print("Remove that file to take it back.")
            } catch {
                fail("could not keep the line: \(error.localizedDescription)")
            }
            return
        }
        let recent = history.recent(limit: count)
        if recent.isEmpty { print("No line has been recorded in the last two days.") }
        for entry in recent { print(describe(entry)) }
    }

    /// The line `--reject` means: the one named, else the latest finished turn's. One that was given
    /// up was never heard, so it is rejected only by name. `recent` is newest first.
    static func lineToReject(named name: String?, among recent: [SpokenLineHistory.Entry]) -> SpokenLineHistory.Entry? {
        if let name { return recent.first { SpokenLineHistory.identifier(of: $0) == name } }
        return recent.first { $0.source != SpokenLineHistory.givenUpSource }
    }

    private static func describe(_ entry: SpokenLineHistory.Entry) -> String {
        let time = DateFormatter()
        time.dateFormat = "MMM d HH:mm"
        var heading = "\(SpokenLineHistory.identifier(of: entry))  \(time.string(from: Date(timeIntervalSince1970: entry.date)))"
        if let speaker = entry.speaker { heading += "  \(speaker)" }
        heading += "  [\(proof(entry))]"
        var text = "\(heading)\n      \(entry.line.isEmpty ? "(no line)" : entry.line)"
        if let withheld = entry.withheld { text += "\n      withheld: \(withheld)" }
        return text
    }

    /// Where the line came from and what the check found, in words.
    static func proof(_ entry: SpokenLineHistory.Entry) -> String {
        if entry.source == SpokenLineHistory.givenUpSource { return "not spoken: the microphone was not free in time" }
        if entry.source == "agent_note" { return "the agent's own line, said as written" }
        guard entry.withheld == nil else { return "taken from the message; it did not quote it, so it was not said" }
        guard let stretches = entry.stretches else { return "taken from the message; not a quotation of it" }
        // The one sentence a line can hold that is nobody's but this program's.
        let own = entry.line.contains(SpokenSummary.requestWithoutWords) ? ", plus this program's \"\(SpokenSummary.requestWithoutWords)\"" : ""
        return "taken from the message; quotes it in \(stretches) stretch\(stretches == 1 ? "" : "es")\(own)"
    }

    /// Runs today's rules, with their check, over the message of each rejected line. A line that
    /// differs is not thereby better: that is for the person to judge.
    private static func printReplay(_ history: SpokenLineHistory) {
        let rejected = history.rejected()
        if rejected.isEmpty { return print("No line has been rejected. `tts-mcp history --reject` keeps one.") }
        var differing = 0
        for entry in rejected {
            let before = entry.withheld ?? entry.line
            guard !entry.message.isEmpty else {
                let kind = entry.source == SpokenLineHistory.givenUpSource ? "an alert given up" : "the agent's own line"
                print("no message kept (\(kind))\n   was: \(before)")
                continue
            }
            let now = TurnSummary.make(from: entry.message)
            let line = now.line.isEmpty ? "(no line; the check withheld \"\(now.withheld ?? "")\")" : now.line
            let fromRules = entry.source.hasPrefix("first_sentence")
            if line != before { differing += 1 }
            print(line == before ? "same" : "differs")
            print("   was: \(before)\(fromRules ? "" : "  [\(entry.source)]")")
            if line != before { print("   the rules now: \(line)") }
            if let reason = entry.reason { print("   why it was wrong: \(reason)") }
        }
        print("\(differing) of \(rejected.count) rejected lines read differently under today's rules.")
    }
}

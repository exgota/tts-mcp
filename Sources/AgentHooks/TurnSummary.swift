import Foundation

/// The spoken line for a finished turn: the line the agent left for it, else the message's own
/// sentences, checked before they are spoken.
public enum TurnSummary {
    public struct Result: Equatable {
        public var line: String
        /// The part of `line` that asks something of the person, empty when it asks nothing. Nil for
        /// a line the agent wrote, which is not taken apart.
        public var request: String?
        /// `agent_note` or `first_sentence`, with the reason when the line was withheld.
        public var source: String
        public var milliseconds: Double
        /// How many stretches of the message spell the line (`QuotationCheck`); nil when it is not
        /// a quotation of the message, as a line the agent wrote may not be.
        public var stretches: Int? = nil
        /// A line the rules built that the check refused. It is not spoken: `line` holds only
        /// what the message asks of the person, or nothing.
        public var withheld: String? = nil
    }

    /// A message beyond `messageCharacterLimit` is read by its first and last halves of that many
    /// characters, cut at line ends: the outcome is said at the start and the request at the end,
    /// and reading a megabyte would hold the agent up for seconds.
    public static let messageCharacterLimit = 32_000

    public static func bounded(_ message: String) -> String {
        guard message.utf8.count > messageCharacterLimit else { return message }
        let half = messageCharacterLimit / 2
        let head = message.prefix(half)
        let tail = message.suffix(half)
        let headEnd = head.lastIndex(of: "\n") ?? head.endIndex
        let tailStart = tail.firstIndex(of: "\n") ?? tail.startIndex
        return head[..<headEnd] + "\n\n" + tail[tailStart...]
    }

    public static func make(from message: String?, note: String? = nil) -> Result {
        // The agent that did the work knows best what to say about it.
        let note = SpokenSummary.note(note ?? "")
        if !note.isEmpty { return Result(line: note, request: nil, source: "agent_note", milliseconds: 0) }
        guard let message = message.map(bounded), !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Result(line: "", request: nil, source: "no final message", milliseconds: 0)
        }
        let began = DispatchTime.now().uptimeNanoseconds
        var line = SpokenSummary.line(for: message)
        var source = "first_sentence"
        // The one sentence that is not the message's is this program's own.
        func stretches(_ text: String) -> Int? {
            QuotationCheck.stretches(
                of: text.replacingOccurrences(of: SpokenSummary.requestWithoutWords, with: ""), in: message)
        }
        var count = stretches(line)
        var withheld: String?
        if !line.isEmpty, count == nil {
            // What it asks of the person is still said, in its words when those hold on their own.
            withheld = line
            let request = SpokenSummary.request(in: message)
            line = request.map { stretches($0) == nil ? SpokenSummary.requestWithoutWords : $0 } ?? ""
            count = line.isEmpty ? nil : stretches(line)
            source += ", withheld: not a quotation of the message"
        }
        return Result(
            line: line, request: line.isEmpty ? nil : SpokenSummary.request(in: message) ?? "", source: source,
            milliseconds: Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6, stretches: count,
            withheld: withheld)
    }
}

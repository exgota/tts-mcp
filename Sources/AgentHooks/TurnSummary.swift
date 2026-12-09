import Foundation

/// The spoken line for a finished turn, from the configured summarizer, with the opening
/// sentence as the fallback.
public enum TurnSummary {
    public struct Result: Equatable {
        public var line: String
        /// `first_sentence`, `foundation_models`, or the fallback and why it was needed.
        public var source: String
        public var milliseconds: Double
    }

    public static func make(from message: String?, settings: NotificationSettings) -> Result {
        guard let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Result(line: "", source: "no final message", milliseconds: 0)
        }
        let began = DispatchTime.now().uptimeNanoseconds
        var asks = SpokenSummary.asksQuestion(message)
        var line: String
        var source: String
        switch settings.summarizer {
        case .firstSentence:
            line = SpokenSummary.opening(of: message)
            source = "first_sentence"
        case .foundationModels:
            switch LanguageModelSummary.summarize(message, timeout: settings.summaryTimeoutSeconds) {
            case .summary(let text, let asksDeveloper):
                line = text
                asks = asks || asksDeveloper
                source = "foundation_models"
            case let outcome:
                line = SpokenSummary.opening(of: message)
                source = "first_sentence, after foundation_models \(outcome)"
            }
        }
        if asks, !line.isEmpty, !line.hasSuffix("?") { line += " It has a question for you." }
        return Result(
            line: line, source: source,
            milliseconds: Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
    }
}

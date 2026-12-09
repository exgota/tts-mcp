import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// A spoken status line from Apple's on-device language model (FoundationModels). No weights ship
/// with tts-mcp and nothing stays resident: the system runs the model, and this process asks once.
/// Never Private Cloud Compute. Opt-in, because the opening sentence is faithful by construction
/// and this is not (see README, "Spoken summaries").
public enum LanguageModelSummary {
    public enum Outcome: Equatable {
        case summary(String, asksDeveloper: Bool)
        case unavailable(String)
        case timedOut
        /// The model answered with something that should not be read aloud.
        case rejected(String)
        case failed(String)
    }

    static let instructions = """
        You read a coding agent's final message and report its status for a developer who is away \
        from the screen. Plain spoken English only.
        """

    /// The head carries the outcome and the tail any question; the middle only slows the prefill.
    static func prompt(_ message: String) -> String {
        let head = String(message.prefix(700))
        let tail = message.count > 1000 ? "\n…\n" + String(message.suffix(300)) : String(message.dropFirst(700))
        return "Agent's final message:\n\n\(head)\(tail)"
    }

    public static func summarize(_ message: String, timeout: TimeInterval) -> Outcome {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return .unavailable("needs macOS 26") }
        return summarizeOnDevice(message, timeout: timeout)
        #else
        return .unavailable("built without FoundationModels")
        #endif
    }

    /// Accepts a line that reads well aloud: a few plain words, no markup or links.
    static func validated(_ line: String, asksDeveloper: Bool) -> Outcome {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        let count = line.split(whereSeparator: \.isWhitespace).count
        guard (2...16).contains(count) else { return .rejected("\(count) words") }
        guard line.rangeOfCharacter(from: CharacterSet(charactersIn: "`*#|<>[]{}\\")) == nil,
              !line.contains("://")
        else { return .rejected("markup") }
        return .summary(SpokenSummary.finished(line), asksDeveloper: asksDeveloper)
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    @Generable
    struct SpokenStatus {
        @Guide(description: "True when the message asks the developer a question, or waits for an approval or a decision.")
        var asksDeveloper: Bool
        @Guide(description: "What happened, as a spoken status line of six to ten words. Start with the result, not with the word agent. No symbols, file names or version numbers.")
        var outcome: String
    }

    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Outcome?
        var value: Outcome? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    @available(macOS 26.0, *)
    private static func summarizeOnDevice(_ message: String, timeout: TimeInterval) -> Outcome {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return .unavailable("\(model.availability)") }
        let result = Result()
        let finished = DispatchSemaphore(value: 0)
        let request = prompt(message)
        Task.detached {
            do {
                let session = LanguageModelSession(model: model, instructions: instructions)
                let response = try await session.respond(
                    to: request, generating: SpokenStatus.self,
                    options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 60))
                result.value = validated(response.content.outcome, asksDeveloper: response.content.asksDeveloper)
            } catch {
                result.value = .failed(String(describing: error))
            }
            finished.signal()
        }
        guard finished.wait(timeout: .now() + timeout) == .success else { return .timedOut }
        return result.value ?? .failed("no result")
    }
    #endif
}

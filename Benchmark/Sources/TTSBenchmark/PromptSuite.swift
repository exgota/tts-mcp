import Foundation

struct Prompt: Codable {
    let id: String
    /// What an agent would send to the speak tool.
    let text: String
    /// What a person would say reading it aloud.
    let expected: String
    /// Other equally correct readings.
    let accept: [String]?

    static func load(_ url: URL) throws -> [Prompt] {
        try JSONDecoder().decode([Prompt].self, from: Data(contentsOf: url))
    }
}

struct PromptResult: Codable {
    let id: String
    let transcript: String
    let errors: Int
    let strictErrors: Int
    let referenceWords: Int
}

struct SuiteResult: Codable {
    let wordErrorRate: Double
    let strictWordErrorRate: Double
    let errors: Int
    let strictErrors: Int
    let referenceWords: Int
    let prompts: [PromptResult]
}

/// Transcribes `<directory>/<id>.wav` for every prompt and scores it.
func scoreSuite(prompts: [Prompt], directory: URL, oracle: TranscriptionOracle) async throws -> SuiteResult {
    var results: [PromptResult] = []
    for prompt in prompts {
        let transcript = try await oracle.transcribe(directory.appendingPathComponent("\(prompt.id).wav"))
        func best(_ useHomophones: Bool) -> WordErrorRate.Score {
            ([prompt.expected] + (prompt.accept ?? []))
                .map { WordErrorRate.score(reference: $0, hypothesis: transcript, useHomophones: useHomophones) }
                .min { $0.errors < $1.errors }!
        }
        let lenient = best(true)
        let strict = best(false)
        results.append(PromptResult(
            id: prompt.id, transcript: transcript, errors: lenient.errors,
            strictErrors: strict.errors, referenceWords: lenient.referenceWords))
    }
    let words = results.reduce(0) { $0 + $1.referenceWords }
    let errors = results.reduce(0) { $0 + $1.errors }
    let strictErrors = results.reduce(0) { $0 + $1.strictErrors }
    return SuiteResult(
        wordErrorRate: Double(errors) / Double(max(words, 1)),
        strictWordErrorRate: Double(strictErrors) / Double(max(words, 1)),
        errors: errors, strictErrors: strictErrors, referenceWords: words, prompts: results)
}

func printSuite(_ result: SuiteResult, prompts: [Prompt], showAll: Bool = false) {
    let expected = Dictionary(uniqueKeysWithValues: prompts.map { ($0.id, $0.expected) })
    for entry in result.prompts where showAll || entry.errors > 0 {
        print("\(entry.id)  errors=\(entry.errors)")
        print("  expected: \(expected[entry.id] ?? "")")
        print("  heard:    \(entry.transcript)")
    }
    print(String(
        format: "WER %.2f%% (%d/%d), without homophone table %.2f%% (%d/%d)",
        result.wordErrorRate * 100, result.errors, result.referenceWords,
        result.strictWordErrorRate * 100, result.strictErrors, result.referenceWords))
}

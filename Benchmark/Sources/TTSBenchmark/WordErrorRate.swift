import Foundation

/// Word error rate between an intended spoken sentence and a recognizer transcript.
///
/// Both sides pass through the same canonical form so that only pronunciation differences count:
/// numbers become digits, symbols become the words a speaker would say, and a difference that is
/// purely where the word boundaries fall ("fluid audio" / "FluidAudio", "p r" / "PR",
/// "twelve eighty seven" / "1287") costs nothing.
enum WordErrorRate {
    struct Score {
        let errors: Int
        let referenceWords: Int
        var rate: Double { referenceWords == 0 ? 0 : Double(errors) / Double(referenceWords) }
    }

    /// Words that sound identical but are spelled differently by the recognizer. Only exact
    /// homophones belong here; they make two single words compare equal, and the report also
    /// states the rate with this table disabled.
    static let homophones: [String: String] = [
        "maine": "main", "read": "red",
    ]

    static func score(reference: String, hypothesis: String, useHomophones: Bool) -> Score {
        let expected = canonicalWords(reference)
        let actual = canonicalWords(hypothesis)
        let table = useHomophones ? homophones : [:]
        return Score(errors: distance(expected, actual, homophones: table), referenceWords: expected.count)
    }

    static func canonicalWords(_ text: String) -> [String] {
        var result = text.lowercased()
        result = result.replacingOccurrences(of: "’", with: "'")
        // Recognizer formatting: "No. 12" for "number 12", "9.30am" for "nine thirty A M".
        result = replace(result, #"\bno\.\s?(?=\d)"#, "number ")
        result = replace(result, #"\b([ap])\.m\.?"#, "$1m")
        result = replace(result, #"\b(\d{1,2})\.([0-5]\d)\s?([ap]m)\b"#, "$1 $2 $3")
        result = replace(result, #"(?<=\d)(?=[ap]m\b)"#, " ")
        result = replace(result, #"(?<=\d),(?=\d{3}\b)"#, "")
        result = replace(result, #"\$\s*(\d+(\.\d+)?)"#, "$1 dollars")
        result = result.replacingOccurrences(of: "%", with: " percent ")
        result = result.replacingOccurrences(of: "#", with: " number ")
        result = result.replacingOccurrences(of: "&", with: " and ")
        result = result.replacingOccurrences(of: "+", with: " plus ")
        // Unit abbreviations the recognizer may write in place of the spoken word.
        let units: [(String, String)] = [
            ("ms", "milliseconds"), ("mb", "megabytes"), ("gb", "gigabytes"), ("db", "decibels"),
            ("min", "minutes"), ("sec", "seconds"),
        ]
        for (abbreviation, word) in units {
            result = replace(result, #"(?<=\d)\s?"# + abbreviation + #"\b"#, " " + word)
        }
        result = replace(result, #"(?<=\d)x\b"#, " times")
        result = replace(result, #"(?<=\d):(?=\d\d)"#, " ")
        result = replace(result, #"(?<=\d)\.(?=\d)"#, " point ")
        result = replace(result, #"(?<=[a-z0-9])\.(?=[a-z])"#, " dot ")
        result = replace(result, #"[^a-z0-9' ]+"#, " ")
        result = result.replacingOccurrences(of: "'", with: "")
        let words = result.split(separator: " ").map(String.init)
        return numberWordsToDigits(words)
    }

    private static let smallNumbers: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
        "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
        "nineteen": 19,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
        "eighty": 80, "ninety": 90,
    ]

    /// "two hundred fourteen" -> "214", "twelve eighty seven" -> "12" "87".
    static func numberWordsToDigits(_ words: [String]) -> [String] {
        var output: [String] = []
        var index = 0
        while index < words.count {
            if smallNumbers[words[index]] == nil, tens[words[index]] == nil {
                output.append(words[index])
                index += 1
                continue
            }
            var total = 0
            var current: Int
            if let ten = tens[words[index]] {
                current = ten
                index += 1
                if index < words.count, let unit = smallNumbers[words[index]], unit > 0, unit < 10 {
                    current += unit
                    index += 1
                }
            } else {
                current = smallNumbers[words[index]]!
                index += 1
            }
            func readBelowHundred() -> Int? {
                guard index < words.count else { return nil }
                if let ten = tens[words[index]] {
                    var value = ten
                    index += 1
                    if index < words.count, let unit = smallNumbers[words[index]], unit > 0, unit < 10 {
                        value += unit
                        index += 1
                    }
                    return value
                }
                if let small = smallNumbers[words[index]], small > 0 {
                    index += 1
                    return small
                }
                return nil
            }
            if index < words.count, words[index] == "hundred" {
                current *= 100
                index += 1
                if index < words.count, words[index] == "and" { index += 1 }
                current += readBelowHundred() ?? 0
            }
            if index < words.count, words[index] == "thousand" {
                total = current * 1000
                index += 1
                current = 0
                if let value = readBelowHundred() {
                    current = value
                    if index < words.count, words[index] == "hundred" {
                        current *= 100
                        index += 1
                        current += readBelowHundred() ?? 0
                    }
                }
            }
            output.append(String(total + current))
        }
        return output
    }

    /// Levenshtein distance over words, with a zero-cost transition when up to six consecutive
    /// words on each side spell the same string once joined.
    static func distance(_ reference: [String], _ hypothesis: [String], homophones: [String: String]) -> Int {
        let m = reference.count
        let n = hypothesis.count
        var table = Array(repeating: Array(repeating: Int.max / 2, count: n + 1), count: m + 1)
        table[0][0] = 0
        let span = 6
        for i in 0...m {
            for j in 0...n {
                if i > 0 { table[i][j] = min(table[i][j], table[i - 1][j] + 1) }
                if j > 0 { table[i][j] = min(table[i][j], table[i][j - 1] + 1) }
                if i > 0, j > 0 {
                    let left = reference[i - 1], right = hypothesis[j - 1]
                    let cost = (homophones[left] ?? left) == (homophones[right] ?? right) ? 0 : 1
                    table[i][j] = min(table[i][j], table[i - 1][j - 1] + cost)
                }
                guard i > 0, j > 0 else { continue }
                for a in 1...min(span, i) {
                    let left = reference[(i - a)..<i].joined()
                    for b in 1...min(span, j) where a + b > 2 {
                        if left == hypothesis[(j - b)..<j].joined() {
                            table[i][j] = min(table[i][j], table[i - a][j - b])
                        }
                    }
                }
            }
        }
        return table[m][n]
    }

    private static func replace(_ text: String, _ pattern: String, _ template: String) -> String {
        text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
}

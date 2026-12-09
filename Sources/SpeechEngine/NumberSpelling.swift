import Foundation

enum NumberSpelling {
    private static let units = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen",
    ]
    private static let tens = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    ]

    static func cardinal(_ value: Int) -> String {
        if value < 0 { return "minus " + cardinal(-value) }
        if value < 20 { return units[value] }
        if value < 100 {
            return tens[value / 10] + (value % 10 == 0 ? "" : " " + units[value % 10])
        }
        if value < 1000 {
            return units[value / 100] + " hundred" + (value % 100 == 0 ? "" : " " + cardinal(value % 100))
        }
        for (scale, name) in [(1_000_000_000, "billion"), (1_000_000, "million"), (1000, "thousand")]
        where value >= scale {
            let remainder = value % scale
            return cardinal(value / scale) + " " + name + (remainder == 0 ? "" : " " + cardinal(remainder))
        }
        return String(value)
    }

    static func digits(_ text: String) -> String {
        text.compactMap { $0.wholeNumberValue }.map { units[$0] }.joined(separator: " ")
    }

    /// Whole numbers as a person reads them in an alert: long or zero-led strings digit by digit.
    static func integer(_ text: String) -> String {
        if text.count > 1, text.hasPrefix("0") { return digits(text) }
        if text.count > 9 { return digits(text) }
        return Int(text).map(cardinal) ?? digits(text)
    }

    /// Four-digit identifiers such as PR numbers: "1287" is "twelve eighty seven".
    static func identifier(_ text: String) -> String {
        guard text.count == 4, let value = Int(text), value >= 1100, value % 100 >= 10 else {
            return integer(text)
        }
        return cardinal(value / 100) + " " + cardinal(value % 100)
    }

    static func ordinal(_ value: Int) -> String {
        let words = cardinal(value)
        var parts = words.split(separator: " ").map(String.init)
        guard let last = parts.popLast() else { return words }
        let irregular = [
            "one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth",
            "nine": "ninth", "twelve": "twelfth",
        ]
        if let replacement = irregular[last] {
            parts.append(replacement)
        } else if last.hasSuffix("y") {
            parts.append(last.dropLast() + "ieth")
        } else {
            parts.append(last + "th")
        }
        return parts.joined(separator: " ")
    }
}

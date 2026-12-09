import Foundation

/// Deterministic written-to-spoken conversion for developer alerts: markup, links, paths, pull
/// request numbers, versions, units, identifiers and acronyms become words before phonemization.
///
/// Callers are asked to write spoken English, so this is the safety net for when they do not.
struct TextNormalizer {
    /// Whole-word spoken substitutions from the user lexicon, keyed in lower case.
    let substitutions: [String: String]

    init(substitutions: [String: String] = [:]) {
        self.substitutions = Dictionary(
            substitutions.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
    }

    /// Acronyms and developer words, matched case-insensitively against whole words.
    private static let spokenForms: [String: String] = [
        // Letter by letter.
        "pr": "P R", "prs": "P Rs", "ci": "C I", "cd": "C D", "api": "A P I", "apis": "A P Is",
        "mcp": "M C P", "tts": "T T S", "cli": "C L I", "ui": "U I", "ux": "U X", "url": "U R L",
        "urls": "U R Ls", "ssh": "S S H", "gpu": "G P U", "cpu": "C P U", "ane": "A N E",
        "llm": "L L M", "llms": "L L Ms", "sdk": "S D K", "ide": "I D E", "http": "H T T P",
        "https": "H T T P S", "npm": "N P M", "snr": "S N R", "wer": "W E R", "ml": "M L",
        "ai": "A I", "html": "H T M L", "css": "C S S", "dns": "D N S", "vm": "V M",
        "vpn": "V P N", "ssl": "S S L", "tls": "T L S", "jwt": "J W T", "pdf": "P D F",
        "os": "O S", "id": "I D", "ids": "I Ds", "db": "D B", "gpt": "G P T", "fp": "F P",
        "asr": "A S R", "qa": "Q A", "e2e": "end to end", "ipc": "I P C", "wav": "wave",
        "md": "M D", "js": "J S", "ts": "T S", "sh": "S H", "xml": "X M L", "csv": "C S V",
        "usb": "U S B", "ip": "I P", "rpc": "R P C", "orm": "O R M", "gh": "G H",
        // Words.
        "json": "Jason", "jsonl": "Jason L", "yaml": "yammel", "yml": "yammel", "sql": "sequel",
        "gui": "gooey", "repl": "repple", "png": "ping", "jpeg": "jay peg", "jpg": "jay peg",
        "readme": "read me", "regex": "rej ex", "nginx": "engine X", "kubectl": "kube control",
        "sudo": "sue do", "stdout": "standard out", "stderr": "standard error",
        "stdin": "standard in", "oauth": "oh auth", "saas": "sass", "async": "a sink",
        "enum": "ee num", "auth": "auth", "config": "con fig", "repo": "repo", "py": "pie",
        "txt": "text", "env": "env", "deps": "deps", "ok": "okay", "vs": "versus",
        "macos": "mac O S", "ios": "i O S", "coreml": "core M L", "typecheck": "type check",
        "devops": "dev ops", "changelog": "change log", "localhost": "local host",
        "tbd": "T B D", "eta": "E T A", "wip": "work in progress",
        "approx": "approximately", "etc": "et cetera",
    ]

    private static let months = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September",
        "October", "November", "December",
    ]

    func normalize(_ input: String) -> String {
        var text = stripMarkup(input)
        text = spellLinksAndPaths(text)
        text = spellSymbols(text)
        text = spellReferences(text)
        text = spellDatesTimesAndVersions(text)
        text = spellQuantities(text)
        text = spellWords(text)
        text = spellRemainingNumbers(text)
        return tidy(text)
    }

    // MARK: - Markup and links

    private func stripMarkup(_ input: String) -> String {
        var text = input
        for (from, to) in [
            ("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("…", "."), (" — ", ", "),
            ("—", ", "), (" – ", ", "), ("```", " "), ("`", ""), ("**", ""), ("__", " "),
        ] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        text = regex(text, #"\[([^\]]+)\]\([^)]*\)"#) { $0[1] }
        text = regex(text, #"(?m)^\s*(#{1,6}|[-*•])\s+"#) { _ in "" }
        text = regex(text, #"(?<![\w*])\*([^*\n]+)\*(?![\w*])"#) { $0[1] }
        // Line breaks are sentence breaks.
        text = regex(text, #"([^.!?:,;\s])[ \t]*\n+\s*"#) { $0[1] + ". " }
        text = text.replacingOccurrences(of: "\n", with: " ")
        let scalars = text.unicodeScalars.filter { scalar in
            !(scalar.value > 0x2300 && (scalar.properties.isEmoji || scalar.value == 0xFE0F))
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private func spellLinksAndPaths(_ input: String) -> String {
        var text = regex(input, #"(?:https?://|www\.)([A-Za-z0-9.-]*[A-Za-z0-9])\S*?(?=[.,;:!?)]*(?:\s|$))"#) {
            let host = $0[1].hasPrefix("www.") ? String($0[1].dropFirst(4)) : $0[1]
            return "a \(host) link"
        }
        text = regex(text, #"\b([\w.+-]+)@([\w-]+(?:\.[\w-]+)+)"#) { "\($0[1]) at \($0[2])" }
        // Only the last component of a file path is worth hearing.
        text = regex(text, #"(?<![\w.])(?:~|\.{1,2})?/(?:[\w.@+-]+/)+([\w.@+-]*[\w@+-])/?"#) { $0[1] }
        text = regex(text, #"(?<![\w.])~/([\w.@+-]*[\w@+-])/?"#) { $0[1] }
        // Keys and tokens are noise to hear, and should not be said aloud.
        text = regex(
            text,
            #"(?<![\w+=-])(?=[\w+=-]*[a-z])(?=[\w+=-]*[A-Z])(?=[\w+=-]*\d)[\w+=-]{32,}"#) { _ in "a long key" }
        // Commit hashes: four characters identify one by ear.
        text = regex(text, #"\b(?=[0-9a-f]*[a-f])(?=[0-9a-f]*[0-9])[0-9a-f]{7,40}\b"#) {
            $0[0].prefix(4).map { String($0).uppercased() }.joined(separator: " ")
        }
        return text
    }

    private func spellSymbols(_ input: String) -> String {
        var text = input
        for (from, to) in [
            ("->", " to "), ("→", " to "), ("=>", " to "), ("!=", " not equal to "),
            (">=", " at least "), ("≥", " at least "), ("<=", " at most "), ("≤", " at most "),
            ("==", " equals "), ("≈", " about "), ("±", " plus or minus "), ("×", "x"),
            ("&&", " and "), ("||", " or "), (" & ", " and "), ("C++", "C plus plus"),
            ("C#", "C sharp"), ("F#", "F sharp"), ("w/o ", "without "), ("w/ ", "with "),
            ("and/or", "and or"), ("I/O", "I O"), ("N/A", "not applicable"), ("24/7", "24 7"),
        ] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        text = regex(text, #"<\s?(?=\$?\d)"#) { _ in "under " }
        text = regex(text, #">\s?(?=\$?\d)"#) { _ in "over " }
        text = regex(text, #"~(?=\$?\d)"#) { _ in "about " }
        text = regex(text, #"\s=\s"#) { _ in " equals " }
        text = regex(text, #"\s\+\s?(?=\w)"#) { _ in " plus " }
        text = regex(text, #"(?<![\w])\+(?=\d)"#) { _ in "plus " }
        text = regex(text, #"(?<![\w.])-(?=\d)"#) { _ in "minus " }
        return text
    }

    private func spellReferences(_ input: String) -> String {
        var text = regex(input, #"(?i)\b(PR|MR|pull request|issue|ticket|build|run)\s*#\s?(\d+)"#) {
            "\($0[1]) number \(NumberSpelling.identifier($0[2]))"
        }
        text = regex(text, #"(?i)\b(PR|MR)\s?(\d+)\b"#) {
            "\($0[1]) \(NumberSpelling.identifier($0[2]))"
        }
        text = regex(text, #"#(\d+)\b"#) { "number \(NumberSpelling.identifier($0[1]))" }
        return text
    }

    // MARK: - Dates, times, versions

    private func spellDatesTimesAndVersions(_ input: String) -> String {
        // A date stamp on a name (`model-20250929`) is read as a date, not as twenty million.
        var text = regex(input, #"(?<=[A-Za-z0-9])[-_](20\d\d)(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01])(?!\w)"#) {
            " \($0[1])-\($0[2])-\($0[3])"
        }
        text = regex(text, #"\b(20\d\d)-(\d\d)-(\d\d)\b"#) { match in
            guard let month = Int(match[2]), (1...12).contains(month), let day = Int(match[3]),
                  let year = Int(match[1]) else { return match[0] }
            return "\(Self.months[month - 1]) \(NumberSpelling.ordinal(day)), "
                + "\(NumberSpelling.cardinal(year / 100)) \(NumberSpelling.cardinal(year % 100))"
        }
        text = regex(text, #"\b([01]?\d|2[0-3]):([0-5]\d)(?::[0-5]\d)?(?:\s?([AaPp])\.?[Mm]\b\.?)?"#) { match in
            guard let hour = Int(match[1]), let minute = Int(match[2]) else { return match[0] }
            var words = NumberSpelling.cardinal(hour)
            if minute == 0 {
                if match[3].isEmpty { words += " o'clock" }
            } else if minute < 10 {
                words += " oh " + NumberSpelling.cardinal(minute)
            } else {
                words += " " + NumberSpelling.cardinal(minute)
            }
            if !match[3].isEmpty { words += " " + match[3].uppercased() + " M" }
            return words
        }
        let dotted: ([String]) -> String = { parts in
            parts.map(NumberSpelling.integer).joined(separator: " point ")
        }
        text = regex(text, #"(?<![A-Za-z])[vV](\d+(?:\.\d+)*)(?![A-Za-z0-9])"#) {
            "version " + dotted($0[1].split(separator: ".").map(String.init))
        }
        text = regex(text, #"(?<![\d.])(\d+(?:\.\d+){2,})(?![\d])"#) {
            dotted($0[1].split(separator: ".").map(String.init))
        }
        return text
    }

    // MARK: - Quantities

    private static let attachedUnits: [String: (String, String)] = [
        "ms": ("millisecond", "milliseconds"), "µs": ("microsecond", "microseconds"),
        "us": ("microsecond", "microseconds"), "ns": ("nanosecond", "nanoseconds"),
        "s": ("second", "seconds"), "sec": ("second", "seconds"), "secs": ("second", "seconds"),
        "m": ("minute", "minutes"), "min": ("minute", "minutes"), "mins": ("minute", "minutes"),
        "h": ("hour", "hours"), "hr": ("hour", "hours"), "hrs": ("hour", "hours"),
        "d": ("day", "days"), "KB": ("kilobyte", "kilobytes"), "MB": ("megabyte", "megabytes"),
        "GB": ("gigabyte", "gigabytes"), "TB": ("terabyte", "terabytes"),
        "KiB": ("kilobyte", "kilobytes"), "MiB": ("megabyte", "megabytes"),
        "GiB": ("gigabyte", "gigabytes"), "Hz": ("hertz", "hertz"), "kHz": ("kilohertz", "kilohertz"),
        "MHz": ("megahertz", "megahertz"), "GHz": ("gigahertz", "gigahertz"),
        "dB": ("decibel", "decibels"), "dBFS": ("decibel full scale", "decibels full scale"),
        "fps": ("frame per second", "frames per second"), "px": ("pixel", "pixels"),
        "x": ("times", "times"), "k": ("thousand", "thousand"), "K": ("thousand", "thousand"),
        "M": ("million", "million"), "B": ("billion", "billion"),
        "°C": ("degree Celsius", "degrees Celsius"), "°F": ("degree Fahrenheit", "degrees Fahrenheit"),
    ]
    /// Units that may also follow a space; single letters are too ambiguous for that.
    private static let spacedUnits = [
        "ms", "sec", "secs", "min", "mins", "hrs", "KB", "MB", "GB", "TB", "KiB", "MiB", "GiB",
        "Hz", "kHz", "MHz", "GHz", "dB", "dBFS", "fps", "px",
    ]

    private static func number(_ text: String) -> String {
        let clean = text.replacingOccurrences(of: ",", with: "")
        let parts = clean.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2 {
            return NumberSpelling.integer(parts[0]) + " point " + NumberSpelling.digits(parts[1])
        }
        return NumberSpelling.integer(clean)
    }

    private func spellQuantities(_ input: String) -> String {
        var text = regex(input, #"(?<=\d),(?=\d{3}(?!\d))"#) { _ in "" }
        text = regex(text, #"\$(\d+)(?:\.(\d\d))?\s?([kKMB])?(?![A-Za-z0-9])"#) { match in
            let scale = ["k": " thousand", "K": " thousand", "M": " million", "B": " billion"][match[3]] ?? ""
            if !scale.isEmpty {
                return Self.number(match[2].isEmpty ? match[1] : "\(match[1]).\(match[2])") + scale + " dollars"
            }
            var words = Self.number(match[1]) + (match[1] == "1" ? " dollar" : " dollars")
            if let cents = Int(match[2]), cents > 0 {
                words += " and " + NumberSpelling.cardinal(cents) + " cents"
            }
            return words
        }
        text = regex(text, #"(\d+(?:\.\d+)?)\s?%"#) { Self.number($0[1]) + " percent" }
        let attached = Self.attachedUnits.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let spaced = Self.spacedUnits.sorted { $0.count > $1.count }.joined(separator: "|")
        for pattern in [
            #"(?<![A-Za-z\d.])(\d+(?:\.\d+)?)("# + attached + #")(?![A-Za-z0-9])"#,
            #"(?<![A-Za-z\d.])(\d+(?:\.\d+)?) ("# + spaced + #")(?![A-Za-z0-9])"#,
        ] {
            text = regex(text, pattern) { match in
                guard let unit = Self.attachedUnits[match[2]] else { return match[0] }
                return Self.number(match[1]) + " " + (match[1] == "1" ? unit.0 : unit.1)
            }
        }
        text = regex(text, #"(?<![\d./-])(\d+)/(\d+)(?![\d./-])"#) {
            "\(NumberSpelling.integer($0[1])) of \(NumberSpelling.integer($0[2]))"
        }
        text = regex(text, #"(?<![A-Za-z\d.-])(\d+)\s?[-–]\s?(\d+)(?![A-Za-z\d.-])"#) {
            "\(NumberSpelling.integer($0[1])) to \(NumberSpelling.integer($0[2]))"
        }
        return text
    }

    // MARK: - Words and identifiers

    private func spellWords(_ input: String) -> String {
        regex(input, #"[A-Za-z0-9_][A-Za-z0-9_./'-]*"#) { match in
            spellToken(match[0])
        }
    }

    /// One whitespace-delimited identifier: `kebab-case`, `snake_case`, `camelCase`,
    /// `branch/name`, `file.ext`, or a plain word.
    private func spellToken(_ token: String) -> String {
        var core = token
        var trailing = ""
        while let last = core.last, "./'-_".contains(last) {
            trailing = String(last) + trailing
            core.removeLast()
        }
        guard !core.isEmpty else { return token }
        if let direct = lookup(core) { return direct + trailing }

        if core.contains("/") {
            return core.split(separator: "/").map { spellToken(String($0)) }.joined(separator: " slash ") + trailing
        }
        // Hyphens and underscores separate words, so they split before dots do: a dot is read as
        // "dot" only inside one word (`main.swift`), and a piece without letters (`6.2` in
        // `GPT-6.2`) stays a number.
        if core.contains("-") || core.contains("_") {
            return core.split(whereSeparator: { $0 == "-" || $0 == "_" })
                .map { spellToken(String($0)) }.joined(separator: " ") + trailing
        }
        if core.contains("."), core.contains(where: \.isLetter) {
            // "e.g." and "i.e." are read as written.
            let parts = core.split(separator: ".").map(String.init)
            if parts.allSatisfy({ $0.count == 1 }) { return token }
            return parts.map(spellToken).joined(separator: " dot ") + trailing
        }
        let pieces = splitCase(core)
        if pieces.count > 1 {
            return pieces.map { lookup($0) ?? $0 }.joined(separator: " ") + trailing
        }
        return (lookup(core) ?? core) + trailing
    }

    private func lookup(_ word: String) -> String? {
        let key = word.lowercased()
        return substitutions[key] ?? Self.spokenForms[key]
    }

    /// `getUserProfile` → get, User, Profile; `MCPServer` → MCP, Server; `FP32` → FP, 32.
    private func splitCase(_ word: String) -> [String] {
        // Ordinals and plural acronyms stay whole.
        if word.range(of: #"^\d+(st|nd|rd|th)$"#, options: .regularExpression) != nil { return [word] }
        if word.range(of: #"^[A-Z]{2,}s$"#, options: .regularExpression) != nil { return [word] }
        let characters = Array(word)
        var pieces: [String] = []
        var current = ""
        for (index, character) in characters.enumerated() {
            if let previous = current.last {
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                let boundary =
                    (previous.isLowercase && character.isUppercase)
                    || (previous.isUppercase && character.isUppercase && next?.isLowercase == true)
                    || (previous.isLetter && character.isNumber)
                    || (previous.isNumber && character.isLetter)
                if boundary {
                    pieces.append(current)
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    // MARK: - Numbers and cleanup

    private func spellRemainingNumbers(_ input: String) -> String {
        var text = regex(input, #"\b(\d+)(st|nd|rd|th)\b"#) { match in
            Int(match[1]).map(NumberSpelling.ordinal) ?? match[0]
        }
        text = regex(text, #"\d+(?:\.\d+)?"#) { " " + Self.number($0[0]) + " " }
        return text
    }

    private func tidy(_ input: String) -> String {
        var text = regex(input, #"[#*_|\\<>{}\[\]^=~/@]+"#) { _ in " " }
        text = regex(text, #"\s+"#) { _ in " " }
        text = regex(text, #"\s+([.,;:!?])"#) { $0[1] }
        text = regex(text, #"([.,;:!?])[.,;:]+"#) { $0[1] }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private func regex(_ text: String, _ pattern: String, _ transform: ([String]) -> String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let source = text as NSString
        var result = ""
        var position = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: position, length: match.range.location - position))
            let groups = (0..<match.numberOfRanges).map { index -> String in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : source.substring(with: range)
            }
            result += transform(groups)
            position = match.range.location + match.range.length
        }
        return result + source.substring(from: position)
    }
}

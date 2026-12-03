import Foundation

public struct ConservativeSpeechCleanup: Sendable {
    public var removesFillers: Bool
    public var formatsSpokenCommands: Bool
    public var languageCode: String?

    public init(removesFillers: Bool = false, formatsSpokenCommands: Bool = false, languageCode: String? = nil) {
        self.removesFillers = removesFillers
        self.formatsSpokenCommands = formatsSpokenCommands
        self.languageCode = languageCode
    }

    public func process(_ raw: String) -> String {
        guard removesFillers || formatsSpokenCommands else { return raw }
        guard let protected = Self.protect(raw) else { return raw }
        var result = protected.text
        if removesFillers {
            result = Self.removeFillers(result, languageCode: languageCode)
            if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        }
        if formatsSpokenCommands {
            result = Self.formatCommands(result)
        }
        // A standalone spoken line/paragraph command is intentional output.
        guard !result.isEmpty else { return raw }
        guard !protected.spans.isEmpty else { return result }
        // Both existing processors leave this marker untouched. Restore the
        // original bytes, not normalized or reconstructed tokens.
        var restored = ""
        var index = 0
        for character in result {
            if character == Self.protectedMarker {
                guard index < protected.spans.count else { return raw }
                restored += protected.spans[index]
                index += 1
            } else {
                restored.append(character)
            }
        }
        return index == protected.spans.count ? restored : raw
    }

    /// Used before neural correction and recovery checkpointing. Do not
    /// turn an actual filler-only utterance into a synthetic transcript.
    public func isFillerOnly(_ raw: String) -> Bool {
        guard removesFillers, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, languageCode: languageCode)
        return cleanup.process(raw).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Keep spoken boundary line breaks only in the opt-in formatting mode.
    public static func deliveryText(_ text: String, preservesLineBreaks: Bool) -> String {
        text.trimmingCharacters(in: preservesLineBreaks ? .whitespaces : .whitespacesAndNewlines)
    }

    private static let protectedMarker: Character = "\u{E000}"

    private static func protect(_ text: String) -> (text: String, spans: [String])? {
        guard !text.contains(protectedMarker), !text.contains(#"\""#), !text.contains(#"\'"#) else { return nil }
        let whole = NSRange(text.startIndex..., in: text)
        let quotePattern =
            #"```[\s\S]*?```|`[^`]*`|"[^"\n]*"|«[^»\n]*»|“[^”\n]*”|‘[^’\n]*’|"#
            + #"(?<![\p{L}\p{M}\p{N}])'[^'\n]*'(?![\p{L}\p{M}\p{N}])"#
        guard let quoteRegex = try? NSRegularExpression(pattern: quotePattern) else { return nil }
        let quotes = quoteRegex.matches(in: text, range: whole).compactMap { Range($0.range, in: text) }
        // Unbalanced quoting or an isolated code operator may introduce a
        // larger literal expression. In that case retain the existing fallback.
        var quoteIndex = 0
        for index in text.indices {
            while quoteIndex < quotes.count, quotes[quoteIndex].upperBound <= index { quoteIndex += 1 }
            if quoteIndex < quotes.count, quotes[quoteIndex].contains(index) { continue }
            let character = text[index]
            if "\"«»“”‘`".contains(character) { return nil }
            if character == "'" || character == "’" {
                guard index > text.startIndex, text[text.index(before: index)].isLetter else { return nil }
            }
        }

        var ranges = quotes
        quoteIndex = 0
        let syntax = "/\\=+*_[{}]<>@#"
        let outerPunctuation = CharacterSet(charactersIn: ".,;:!?()\"'«»“”‘’…")
        for token in text.split(whereSeparator: \.isWhitespace) {
            let range = token.startIndex..<token.endIndex
            while quoteIndex < quotes.count, quotes[quoteIndex].upperBound <= range.lowerBound { quoteIndex += 1 }
            let insideQuote = quoteIndex < quotes.count && quotes[quoteIndex].overlaps(range)
            let trimmed = token.trimmingCharacters(in: outerPunctuation)
            if !insideQuote, trimmed.count == 1, let character = trimmed.first, syntax.contains(character) {
                return nil
            }
            if token.allSatisfy({ $0.isNumber || ".,".contains($0) }) { continue }
            let mixedCase = trimmed.contains(where: \.isLowercase) && trimmed.dropFirst().contains(where: \.isUppercase)
            let technical =
                token.contains(where: { syntax.contains($0) })
                || trimmed.contains(where: { ".:".contains($0) })
                || (token.hasPrefix(".") && trimmed.contains(where: \.isLetter))
                || mixedCase
            if technical {
                // For identifiers without path/URL syntax, trailing sentence
                // punctuation is not part of the name and stays visible to ASR cleanup.
                var end = range.upperBound
                if !token.contains(where: { "/\\@#<>=".contains($0) }) {
                    while end > range.lowerBound, ",;.!?…".contains(text[text.index(before: end)]) {
                        end = text.index(before: end)
                    }
                }
                if range.lowerBound < end { ranges.append(range.lowerBound..<end) }
            }
        }
        guard !ranges.isEmpty else { return (text, []) }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let last = merged.last, last.overlaps(range) {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        var masked = ""
        var spans: [String] = []
        var cursor = text.startIndex
        for range in merged {
            masked += text[cursor..<range.lowerBound]
            masked.append(protectedMarker)
            spans.append(String(text[range]))
            cursor = range.upperBound
        }
        masked += text[cursor...]
        return (masked, spans)
    }

    private static func removeFillers(_ text: String, languageCode: String?) -> String {
        // Hex restricts English fillers to known English dictations. Russian
        // sounds are our extension. Auto may remove distinctive Cyrillic
        // sounds, but never ambiguous Latin words such as Portuguese "um".
        let language = languageCode?.lowercased().split(separator: "-").first
        let russianSounds = #"[Ээ]м+(?:-м+)*|[Ээ]+(?:-э+)*|[Мм]м+(?:-м+)*|[Мм](?:-м+)+|м"#
        // Remove discourse markers only in contexts that distinguish them
        // from their literal meanings (e.g. "это самое важное", "короче на метр").
        let russianDiscourse =
            #"[Сс]обственно[ \t,]+это[ \t]+самое(?=[ \t,]+(?:я|мы|давай|давайте)\b)"#
            + #"|[Ээ]то[ \t]+самое(?=[ \t,]+(?:я|мы|давай|давайте)\b)"#
            + #"|[Кк]ороче(?=[ \t,]+(?:давай|давайте)\b)"#
            + #"|[Нн]у(?:[ \t,]+ну)+(?=[ \t,]+(?:да|нет|давай|давайте)\b)"#
            + #"|[Сс]лушай(?=[ \t,]+да(?:[ \t,]+да){2,}\b)"#
        let russian = russianDiscourse + "|" + russianSounds
        let sounds: String
        switch language {
        case "en": sounds = #"[Uu]m+|[Uu]h+|[Ee]rm|[Ee]r|[Aa]h"#
        case "ru", "auto": sounds = russian
        case nil: sounds = #"[Uu]m+|[Uu]h+|[Ee]rm|"# + russian
        default: return text
        }
        let pattern = #"(?<![\p{L}\p{M}\p{N}_'’\-])("# + sounds + #")(?![\p{L}\p{M}\p{N}_'’\-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        var result = ""
        var cursor = text.startIndex
        var removed = false
        var capitalize = false
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor else { continue }
            let between = String(text[cursor..<range.lowerBound])
            appendAfterFiller(between, to: &result, removed: &removed, capitalize: &capitalize)
            cursor = range.upperBound
            let preceding = result.last(where: { !$0.isWhitespace })
            let next = text[cursor...].first(where: { !$0.isWhitespace })
            // A single Cyrillic м can be a unit or an abbreviation.
            if text[range] == "м", let preceding,
                preceding.isNumber
                    || (!",;.!?…".contains(preceding) && next.map { !",;.!?…".contains($0) } == true)
            {
                result += text[range]
                continue
            }
            trimHorizontalSpace(&result)
            if !removed {
                capitalize = text[range].first?.isUppercase == true && isSentenceStart(result)
            }
            skipHorizontalSpace(in: text, cursor: &cursor)
            if cursor < text.endIndex {
                if text[cursor] == "," || text[cursor] == "…" {
                    cursor = text.index(after: cursor)
                } else if text[cursor...].hasPrefix("...") {
                    cursor = text.index(cursor, offsetBy: 3)
                }
            }
            skipHorizontalSpace(in: text, cursor: &cursor)
            removed = true
        }
        appendAfterFiller(String(text[cursor...]), to: &result, removed: &removed, capitalize: &capitalize)
        if removed {
            trimHorizontalSpace(&result)
            if result.last == "," { result.removeLast() }
        }
        if language == "ru" || language == "auto" || language == nil {
            // Long runs of the same conversational affirmation are usually
            // verbal stutter. Keep up to three deliberate repetitions intact.
            let repeated = #"(?<![\p{L}\p{M}\p{N}_])([Дд]а)(?:[ \t,]+да){3,}(?![\p{L}\p{M}\p{N}_])"#
            result = result.replacingOccurrences(of: repeated, with: "$1", options: .regularExpression)
        }
        return result
    }

    private static func isSentenceStart(_ text: String) -> Bool {
        text.last.map { ".!?\n".contains($0) } ?? true
    }

    private static func appendAfterFiller(
        _ text: String, to result: inout String, removed: inout Bool, capitalize: inout Bool
    ) {
        guard removed else {
            result += text
            return
        }
        var cursor = text.startIndex
        skipHorizontalSpace(in: text, cursor: &cursor)
        while cursor < text.endIndex, isSentenceStart(result), ".,!?".contains(text[cursor]) {
            cursor = text.index(after: cursor)
            skipHorizontalSpace(in: text, cursor: &cursor)
        }
        guard cursor < text.endIndex else { return }
        let first = text[cursor]
        if first == "\n" {
            result += text[cursor...]
        } else if ".,;:!?)]}»…".contains(first) {
            if result.last == "," { result.removeLast() }
            result += text[cursor...]
        } else {
            if let last = result.last, !"\n([{«".contains(last) { result += " " }
            if capitalize {
                result += first.uppercased()
                result += text[text.index(after: cursor)...]
            } else {
                result += text[cursor...]
            }
        }
        removed = false
        capitalize = false
    }

    private enum Command: Equatable, Sendable {
        case punctuation(String)
        case line(String)
        case bullet
        case openQuote(String)
        case closeQuote(String)
        case join(String)
        case prefix(String)
    }

    private static let commands: [String: Command] = [
        "comma": .punctuation(","), "запятая": .punctuation(","),
        "period": .punctuation("."), "точка": .punctuation("."),
        "question mark": .punctuation("?"), "вопросительный знак": .punctuation("?"),
        "exclamation mark": .punctuation("!"), "восклицательный знак": .punctuation("!"),
        "colon": .punctuation(":"), "двоеточие": .punctuation(":"),
        "semicolon": .punctuation(";"), "точка с запятой": .punctuation(";"),
        "new line": .line("\n"), "line break": .line("\n"),
        "новая строка": .line("\n"), "перенос строки": .line("\n"), "с новой строки": .line("\n"),
        "new paragraph": .line("\n\n"), "новый абзац": .line("\n\n"),
        "bullet": .bullet, "пункт списка": .bullet, "маркер списка": .bullet,
        "open quote": .openQuote("\""), "close quote": .closeQuote("\""),
        "open parenthesis": .openQuote("("), "close parenthesis": .closeQuote(")"),
        "open parentheses": .openQuote("("), "close parentheses": .closeQuote(")"),
        "left parenthesis": .openQuote("("), "right parenthesis": .closeQuote(")"),
        "открыть скобку": .openQuote("("), "закрыть скобку": .closeQuote(")"),
        "открыть круглую скобку": .openQuote("("), "закрыть круглую скобку": .closeQuote(")"),
        "открывающая скобка": .openQuote("("), "закрывающая скобка": .closeQuote(")"),
        "ellipsis": .punctuation("…"), "многоточие": .punctuation("…"),
        "quote": .openQuote("\""), "unquote": .closeQuote("\""),
        "открыть кавычки": .openQuote("«"), "закрыть кавычки": .closeQuote("»"),
        "открывающие кавычки": .openQuote("«"), "закрывающие кавычки": .closeQuote("»"),
        "underscore": .join("_"), "подчёркивание": .join("_"), "подчеркивание": .join("_"),
        "hyphen": .join("-"), "дефис": .join("-"),
        "slash": .join("/"), "слэш": .join("/"), "слеш": .join("/"),
        "hashtag": .prefix("#"), "hash sign": .prefix("#"), "хештег": .prefix("#"), "хэштег": .prefix("#"),
        "at sign": .prefix("@"), "знак собаки": .prefix("@"),
        "nuevo parrafo": .line("\n\n"), "nueva linea": .line("\n"), "salto de linea": .line("\n"),
        "abrir comillas": .openQuote("\""), "abre comillas": .openQuote("\""),
        "cerrar comillas": .closeQuote("\""), "cierra comillas": .closeQuote("\""),
        "arroba": .prefix("@"), "guion bajo": .join("_"), "guion": .join("-"),
        "punto y coma": .punctuation(";"), "coma": .punctuation(","), "dos puntos": .punctuation(":"),
    ]

    private static func formatCommands(_ text: String) -> String {
        // Whole words, longest command first, including punctuation inserted
        // by the final ASR. Spanish accents are folded only for lookup.
        let alternatives = commands.keys.sorted { $0.count > $1.count }
            .map { key in
                key.split(separator: " ").map { word in
                    NSRegularExpression.escapedPattern(for: String(word))
                        .replacingOccurrences(of: "a", with: "[aá]")
                        .replacingOccurrences(of: "i", with: "[ií]")
                        .replacingOccurrences(of: "o", with: "[oó]")
                }.joined(separator: #",?[ \t\n]+"#)
            }.joined(separator: "|")
        guard
            let regex = try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{M}\p{N}_'’\-])(?:(?:dictation|диктовка)[:,]?[ \t]+)?((?:"#
                    + alternatives + #"))(?![\p{L}\p{M}\p{N}_'’\-])"#, options: .caseInsensitive
            )
        else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            match
                -> (range: Range<String.Index>, command: Command)? in
            guard let range = Range(match.range, in: text),
                let words = Range(match.range(at: 1), in: text)
            else { return nil }
            let key = String(text[words]).lowercased()
                .replacingOccurrences(of: "á", with: "a")
                .replacingOccurrences(of: "í", with: "i")
                .replacingOccurrences(of: "ó", with: "o")
                .replacingOccurrences(of: #",?[ \t\n]+"#, with: " ", options: .regularExpression)
            return commands[key].map { (range, $0) }
        }
        var result = ""
        var cursor = text.startIndex
        // Never eat a symbol already emitted by a preceding command.
        var emittedFloor = 0
        var closingQuoteIndex: Int?
        for (index, match) in matches.enumerated() {
            let range = match.range
            guard range.lowerBound >= cursor else { continue }
            result += text[cursor..<range.lowerBound]
            let original = result
            cursor = range.upperBound
            let isClosing = closingQuoteIndex == index
            if let closingQuoteIndex, !isClosing,
                matches[closingQuoteIndex].command != .closeQuote(")")
            {
                result += text[range]
                continue
            }
            trimHorizontalSpace(&result)
            func trimModelPunctuation(_ punctuation: String) {
                while result.count > emittedFloor, let last = result.last, punctuation.contains(last) {
                    result.removeLast()
                    trimHorizontalSpace(&result)
                }
            }
            func skipSuffix(_ punctuation: String) {
                while cursor < text.endIndex {
                    let c = text[cursor]
                    guard c == " " || c == "\t" || punctuation.contains(c) else { break }
                    cursor = text.index(after: cursor)
                }
            }
            func preserveCommand() {
                result = original + text[range]
                cursor = range.upperBound
            }
            switch match.command {
            case .punctuation(let symbol):
                trimModelPunctuation(",.;:!?…")
                skipSuffix(",.;:!?…")
                let next = cursor < text.endIndex ? text[cursor] : nil
                if let last = result.last {
                    if last.isNumber && next?.isNumber == true {
                        preserveCommand()
                        continue
                    }
                } else if next != nil {
                    preserveCommand()
                    continue
                }
                result += symbol
                emittedFloor = result.count
                if let next, next != "\n", !",.;:!?…)]}»".contains(next) { result += " " }
            case .line(let breaks):
                trimModelPunctuation(",;")
                result += breaks
                emittedFloor = result.count
                skipSuffix(",.;:")
            case .bullet:
                trimModelPunctuation(",")
                skipSuffix(",.;:")
                guard cursor < text.endIndex else {
                    preserveCommand()
                    continue
                }
                if !result.isEmpty, result.last != "\n" { result += "\n" }
                result += "- "
                emittedFloor = result.count
            case .openQuote(let symbol):
                let closing = symbol == "(" ? ")" : (symbol == "«" ? "»" : "\"")
                guard
                    let closeIndex = matches.indices.dropFirst(index + 1).first(where: {
                        if case .closeQuote(let value) = matches[$0].command { return value == closing }
                        if case .openQuote = matches[$0].command { return true }
                        return false
                    }), matches[closeIndex].command == .closeQuote(closing),
                    text[range.upperBound..<matches[closeIndex].range.lowerBound].contains(where: {
                        $0.isLetter || $0.isNumber || $0 == protectedMarker
                    })
                else {
                    preserveCommand()
                    continue
                }
                if let last = result.last, !"\n([\"".contains(last) { result += " " }
                result += symbol
                emittedFloor = result.count
                closingQuoteIndex = closeIndex
                skipSuffix(",.")
            case .closeQuote(let symbol):
                guard isClosing else {
                    preserveCommand()
                    continue
                }
                trimModelPunctuation(",")
                result += symbol
                emittedFloor = result.count
                closingQuoteIndex = nil
                skipSuffix("")
                if cursor < text.endIndex,
                    text[cursor].isLetter || text[cursor].isNumber || text[cursor] == protectedMarker
                {
                    result += " "
                }
            case .join(let symbol):
                trimModelPunctuation(",")
                skipSuffix(",.")
                result += symbol
                emittedFloor = result.count
            case .prefix(let symbol):
                if let last = result.last, last != "\n", last != "(" { result += " " }
                result += symbol
                emittedFloor = result.count
                skipSuffix(",.")
            }
        }
        result += text[cursor...]
        return result
    }

    private static func trimHorizontalSpace(_ text: inout String) {
        while text.last == " " || text.last == "\t" { text.removeLast() }
    }

    private static func skipHorizontalSpace(in text: String, cursor: inout String.Index) {
        while cursor < text.endIndex, text[cursor] == " " || text[cursor] == "\t" {
            cursor = text.index(after: cursor)
        }
    }
}

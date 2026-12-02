import Foundation

public struct ConservativeSpeechCleanup: Sendable {
    public var removesFillers: Bool
    public var formatsSpokenCommands: Bool

    public init(removesFillers: Bool = false, formatsSpokenCommands: Bool = false) {
        self.removesFillers = removesFillers
        self.formatsSpokenCommands = formatsSpokenCommands
    }

    public func process(_ raw: String) -> String {
        guard removesFillers || formatsSpokenCommands else { return raw }
        // Fail closed on quoted text, paths, email addresses and code-like syntax.
        guard !raw.contains(where: { "\"'«»“”‘’`/\\=+*_[{}]<>@#".contains($0) }) else { return raw }
        var result = raw
        if removesFillers {
            result = Self.removeFillers(result)
        }
        if formatsSpokenCommands {
            result = Self.formatCommands(result)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? raw : result
    }

    private static func removeFillers(_ text: String) -> String {
        // Only comma-marked hesitation sounds; no generic words or repeated-word deletion.
        let initial = #"^(?:(?:[Uu]m|[Uu]h|[Ee]rm|[Ээ]м|[Ээ]-э),[ \t]+)+(?=\p{L})"#
        let internalFiller = #"(?<=,)[ \t]+(?:um|uh|erm|эм|э-э),(?=[ \t]+\p{L})"#
        let withoutInitial = text.replacingOccurrences(of: initial, with: "", options: .regularExpression)
        return withoutInitial.replacingOccurrences(of: internalFiller, with: "", options: .regularExpression)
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
        "открыть кавычки": .openQuote("«"), "закрыть кавычки": .closeQuote("»"),
        "открывающие кавычки": .openQuote("«"), "закрывающие кавычки": .closeQuote("»"),
        "underscore": .join("_"), "подчёркивание": .join("_"), "подчеркивание": .join("_"),
        "hyphen": .join("-"), "дефис": .join("-"),
        "slash": .join("/"), "слэш": .join("/"), "слеш": .join("/"),
        "hashtag": .prefix("#"), "hash sign": .prefix("#"), "хештег": .prefix("#"), "хэштег": .prefix("#"),
        "at sign": .prefix("@"), "знак собаки": .prefix("@"),
    ]

    private static func formatCommands(_ text: String) -> String {
        // Opt-in natural commands; old explicit prefixes remain aliases.
        let alternatives = commands.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard
            let regex = try? NSRegularExpression(
                pattern: #"(?<!\S)(?:(?:dictation|диктовка)[:,]?[ \t]+)?((?:"#
                    + alternatives + #"))[,.;!?]?(?!\S)"#, options: .caseInsensitive
            )
        else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }

        var result = ""
        var cursor = text.startIndex
        var expectedClosingQuote: String?
        for match in matches {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor,
                let commandRange = Range(match.range(at: 1), in: text),
                let command = commands[String(text[commandRange]).lowercased()]
            else { return text }
            result += text[cursor..<range.lowerBound]
            trimHorizontalSpace(&result)
            cursor = range.upperBound
            switch command {
            case .punctuation(let symbol):
                if result.last == "," { result.removeLast() }
                let next = text[cursor...].first(where: { !$0.isWhitespace })
                if let last = result.last {
                    guard !last.isWhitespace,
                        !last.isPunctuation || last == "\"" || last == "»" || last == ")",
                        !last.isNumber || next?.isNumber != true
                    else { return text }
                } else if next != nil {
                    return text
                }
                result += symbol
            case .line(let breaks):
                if result.last == "," || result.last == ";" { result.removeLast() }
                result += breaks
                skipHorizontalSpace(in: text, cursor: &cursor)
            case .bullet:
                if result.last == "," { result.removeLast() }
                if !result.isEmpty, result.last != "\n" { result += "\n" }
                skipHorizontalSpace(in: text, cursor: &cursor)
                guard cursor < text.endIndex else { return text }
                result += "- "
            case .openQuote(let symbol):
                guard expectedClosingQuote == nil else { return text }
                if !result.isEmpty, result.last != "\n", result.last != "(" { result += " " }
                result += symbol
                expectedClosingQuote = symbol == "«" ? "»" : "\""
                skipHorizontalSpace(in: text, cursor: &cursor)
            case .closeQuote(let symbol):
                guard expectedClosingQuote == symbol else { return text }
                if result.last == "," { result.removeLast() }
                guard result.last != "«", result.last != "\"" else { return text }
                result += symbol
                expectedClosingQuote = nil
                // Punctuation after the closing command belongs outside the quote.
                cursor = commandRange.upperBound
            case .join(let symbol):
                skipHorizontalSpace(in: text, cursor: &cursor)
                // A standalone symbol is useful too; otherwise keep the
                // conservative requirement for two word/number neighbors.
                if !result.isEmpty || cursor < text.endIndex {
                    guard let last = result.last, last.isLetter || last.isNumber,
                        cursor < text.endIndex, text[cursor].isLetter || text[cursor].isNumber
                    else { return text }
                }
                result += symbol
            case .prefix(let symbol):
                skipHorizontalSpace(in: text, cursor: &cursor)
                guard cursor == text.endIndex || text[cursor].isLetter || text[cursor].isNumber else { return text }
                if !result.isEmpty, result.last != "\n" { result += " " }
                result += symbol
            }
        }
        guard expectedClosingQuote == nil else { return text }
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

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

    private enum Command: String, Sendable {
        case comma = ","
        case period = "."
        case question = "?"
        case exclamation = "!"
        case line = "\n"
        case paragraph = "\n\n"
        case bullet = "- "

        var isPunctuation: Bool {
            switch self {
            case .comma, .period, .question, .exclamation: return true
            case .line, .paragraph, .bullet: return false
            }
        }
    }

    private static let commands: [String: Command] = [
        "dictation comma": .comma, "диктовка запятая": .comma,
        "dictation period": .period, "диктовка точка": .period,
        "dictation question mark": .question, "диктовка вопросительный знак": .question,
        "dictation exclamation mark": .exclamation, "диктовка восклицательный знак": .exclamation,
        "dictation new line": .line, "диктовка новая строка": .line,
        "dictation new paragraph": .paragraph, "диктовка новый абзац": .paragraph,
        "dictation bullet": .bullet, "диктовка пункт списка": .bullet,
        "диктовка перенос строки": .line, "диктовка с новой строки": .line,
        "диктовка маркер списка": .bullet,
    ]

    private static func formatCommands(_ text: String) -> String {
        let alternatives = commands.keys.sorted { $0.count > $1.count }.map { key in
            NSRegularExpression.escapedPattern(for: key)
                .replacingOccurrences(of: "диктовка ", with: #"диктовка[:,]?[ \t]+"#)
        }.joined(separator: "|")
        guard
            let regex = try? NSRegularExpression(
                pattern: #"(?<!\S)((?:"# + alternatives + #"))[,.;!?]?(?!\S)"#, options: .caseInsensitive)
        else {
            return text
        }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor,
                let commandRange = Range(match.range(at: 1), in: text)
            else { return text }
            let key = String(text[commandRange]).lowercased()
                .replacingOccurrences(of: #"^диктовка[:,]?[ \t]+"#, with: "диктовка ", options: .regularExpression)
            guard let command = commands[key] else { return text }
            result += text[cursor..<range.lowerBound]
            while result.last == " " || result.last == "\t" { result.removeLast() }
            cursor = range.upperBound
            if command.isPunctuation {
                // Do not infer a punctuation edit at an empty or already punctuated boundary.
                guard let last = result.last, !last.isWhitespace, !last.isPunctuation else { return text }
                let next = text[cursor...].first(where: { !$0.isWhitespace })
                // A comma/period between digits could silently change a numeric value.
                if last.isNumber, next?.isNumber == true { return text }
                result += command.rawValue
            } else {
                while cursor < text.endIndex, text[cursor] == " " || text[cursor] == "\t" {
                    cursor = text.index(after: cursor)
                }
                guard cursor < text.endIndex, !text[cursor...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    return text
                }
                if command == .bullet {
                    if !result.isEmpty, result.last != "\n" { result += "\n" }
                    result += command.rawValue
                } else {
                    guard !result.isEmpty, result.last != "\n" else { return text }
                    result += command.rawValue
                }
            }
        }
        result += text[cursor...]
        return result
    }
}

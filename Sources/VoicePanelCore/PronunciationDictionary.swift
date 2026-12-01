import Foundation

/// Explicit aliases only; no phonetic guessing or iterative replacements.
public struct PronunciationDictionary: Sendable {
    private struct Rule: Sendable {
        let alias: String
        let canonical: String
    }

    private let rules: [Rule]

    public init(_ text: String, enabled: Bool) {
        guard enabled else {
            rules = []
            return
        }
        var candidates: [String: Rule] = [:]
        var conflicts = Set<String>()
        for line in text.components(separatedBy: .newlines) {
            let parts = line.components(separatedBy: "=>")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            let key = parts[0].folding(options: .caseInsensitive, locale: nil)
            if let previous = candidates[key], previous.canonical != parts[1] {
                conflicts.insert(key)
            } else {
                candidates[key] = Rule(alias: parts[0], canonical: parts[1])
            }
        }
        rules = candidates.filter { !conflicts.contains($0.key) }.values.sorted {
            $0.alias < $1.alias
        }
    }

    public func replacing(in text: String) -> String {
        guard !rules.isEmpty else { return text }
        let whole = NSRange(text.startIndex..., in: text)
        var matches: [(range: NSRange, canonical: String)] = []
        for rule in rules {
            let pattern =
                #"(?<![\p{L}\p{M}\p{N}_/\\+\-@#=$.])(?<![\p{L}\p{M}\p{N}_]:)"#
                + NSRegularExpression.escapedPattern(for: rule.alias)
                + #"(?![\p{L}\p{M}\p{N}_/\\+\-@#=$])(?![.:]+[\p{L}\p{M}\p{N}_/\\])"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
                continue
            }
            matches += regex.matches(in: text, range: whole).map { ($0.range, rule.canonical) }
        }
        // Resolve overlapping aliases against the original input, longest at the same start first.
        matches.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.range.length != $1.range.length { return $0.range.length > $1.range.length }
            return $0.canonical < $1.canonical
        }
        let result = NSMutableString(string: text)
        var accepted: [(range: NSRange, canonical: String)] = []
        var end = 0
        for match in matches where match.range.location >= end {
            accepted.append(match)
            end = NSMaxRange(match.range)
        }
        for match in accepted.reversed() {
            result.replaceCharacters(in: match.range, with: match.canonical)
        }
        return result as String
    }
}

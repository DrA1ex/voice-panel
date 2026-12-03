import Foundation

public struct CustomOutputTransformation: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var enabled = false
        /// Explicit consent to run a trusted executable that may access files or the network.
        public var allowsExecutable = false
        public var executablePath = ""
        public var arguments: [String] = []
        public var timeoutMilliseconds = 5_000
        public var protectedTerms: [String] = []

        public init() {}

        public var hasValidExecutableCommand: Bool {
            executablePath.hasPrefix("/") && !executablePath.contains("\0")
                && !arguments.contains(where: { $0.contains("\0") })
        }

        /// Approval covers the exact executable path and argv, not canonically equivalent strings.
        public func canAuthorizeExecutable(matching reviewed: Configuration) -> Bool {
            hasValidExecutableCommand && matchesCommand(reviewed)
        }

        public static func == (lhs: Configuration, rhs: Configuration) -> Bool {
            lhs.enabled == rhs.enabled && lhs.allowsExecutable == rhs.allowsExecutable
                && lhs.matchesCommand(rhs) && lhs.timeoutMilliseconds == rhs.timeoutMilliseconds
                && lhs.protectedTerms == rhs.protectedTerms
        }

        private func matchesCommand(_ other: Configuration) -> Bool {
            executablePath.utf8.elementsEqual(other.executablePath.utf8)
                && arguments.count == other.arguments.count
                && zip(arguments, other.arguments).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case disabled, consentRequired, invalidConfiguration, cancelled, timedOut, failed, rejected, applied
    }

    public struct Result: Equatable, Sendable {
        public let original: String
        public let text: String
        public let outcome: Outcome
    }

    public static let maximumBytes = 65_536

    /// The caller must enforce the execution deadline and stop the underlying process.
    /// This policy never launches a process or transmits the transcript itself.
    public static func evaluate(
        original: String,
        configuration: Configuration,
        execution: () -> Execution
    ) -> Result {
        func fallback(_ outcome: Outcome) -> Result {
            Result(original: original, text: original, outcome: outcome)
        }
        guard configuration.enabled else { return fallback(.disabled) }
        guard configuration.allowsExecutable else { return fallback(.consentRequired) }
        guard configuration.hasValidExecutableCommand,
            (100...30_000).contains(configuration.timeoutMilliseconds),
            configuration.protectedTerms.count <= 128,
            configuration.protectedTerms.allSatisfy({ $0.utf8.count <= 256 && !$0.contains("\0") }),
            !original.isEmpty, original.utf8.count <= maximumBytes, !original.contains("\0")
        else { return fallback(.invalidConfiguration) }

        switch execution() {
        case .cancelled: return fallback(.cancelled)
        case .timedOut: return fallback(.timedOut)
        case .failed: return fallback(.failed)
        case .success(let data):
            guard data.count <= maximumBytes, let output = String(data: data, encoding: .utf8),
                !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !output.unicodeScalars.contains(where: {
                    CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value)
                }),
                preservesProtectedContent(original, output, terms: configuration.protectedTerms)
            else { return fallback(.rejected) }
            return Result(original: original, text: output, outcome: .applied)
        }
    }

    public enum Execution: Sendable {
        case success(Data)
        case failed, timedOut, cancelled
    }

    static func preservesProtectedContent(_ original: String, _ candidate: String, terms: [String]) -> Bool {
        protectedTokens(in: original) == protectedTokens(in: candidate)
            && terms.allSatisfy { count($0, in: original) == count($0, in: candidate) }
    }

    private static func protectedTokens(in text: String) -> [Data] {
        let punctuation = CharacterSet(charactersIn: ".,!?;:()[]{}\"'«»“”‘’…")
        return text.split(whereSeparator: \.isWhitespace).map(String.init).filter { raw in
            let token = raw.trimmingCharacters(in: punctuation)
            // Classify using trimmed text but compare the original token bytes. Stripping
            // punctuation from a protected token would equate .5 with 5 or ./file with /file.
            return raw.contains(where: \.isNumber)
                || raw.contains(where: { "/\\@_+-=#".contains($0) })
                || token.contains(where: { ".:".contains($0) })
                || token.dropFirst().contains(where: \.isUppercase)
                || (raw.hasPrefix(".") && token.contains(where: \.isLetter))
        }.map { Data($0.utf8) }
    }

    private static func count(_ term: String, in text: String) -> Int {
        guard !term.isEmpty else { return 0 }
        let pattern =
            #"(?<![\p{L}\p{M}\p{N}_])"# + NSRegularExpression.escapedPattern(for: term)
            + #"(?![\p{L}\p{M}\p{N}_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
}

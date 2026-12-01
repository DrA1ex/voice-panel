import Foundation

/// A temporary proposal for explicit review, never a saved dictionary entry.
public struct VocabularyLearningProposal: Equatable, Sendable {
    public let alias: String
    public let canonical: String

    /// Persist only the approved pair; never overwrite an existing alias, including
    /// conflicting rules which the pronunciation dictionary itself ignores.
    public func appending(to dictionary: String) -> String? {
        let key = alias.folding(options: .caseInsensitive, locale: nil)
        for line in dictionary.components(separatedBy: .newlines) {
            let parts = line.components(separatedBy: "=>")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            if parts[0].folding(options: .caseInsensitive, locale: nil) == key {
                return nil
            }
        }
        let separator = dictionary.isEmpty || dictionary.last?.isNewline == true ? "" : "\n"
        return dictionary + separator + alias + " => " + canonical
    }
}

public enum VocabularyLearningReview {
    public static func propose(
        original: String,
        edited: String,
        sessionID: UUID,
        activeSessionID: UUID?,
        enabled: Bool,
        explicitlyRequested: Bool
    ) -> VocabularyLearningProposal? {
        guard enabled, explicitlyRequested, sessionID == activeSessionID,
            original.utf8.count <= 65_536, edited.utf8.count <= 65_536
        else { return nil }

        let before = original.split(whereSeparator: \.isWhitespace)
        let after = edited.split(whereSeparator: \.isWhitespace)
        let limit = min(before.count, after.count)
        var prefix = 0
        while prefix < limit, before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix,
            before[before.count - suffix - 1] == after[after.count - suffix - 1]
        {
            suffix += 1
        }
        // Require surrounding unchanged text and one small replacement, not a rewrite.
        guard prefix + suffix > 0 else { return nil }
        let sourceWords = before[prefix..<(before.count - suffix)]
        let targetWords = after[prefix..<(after.count - suffix)]
        guard (1...3).contains(sourceWords.count), (1...3).contains(targetWords.count),
            let alias = phrase(sourceWords), let canonical = phrase(targetWords), alias != canonical,
            isTechnicalCorrection(alias: alias, canonical: canonical)
        else { return nil }
        // A common unchanged word inside the candidate suggests multiple separate edits.
        guard
            Set(alias.lowercased().split(separator: " ")).isDisjoint(
                with: Set(canonical.lowercased().split(separator: " "))
            ) || alias.lowercased() == canonical.lowercased()
        else { return nil }
        return VocabularyLearningProposal(alias: alias, canonical: canonical)
    }

    private static func phrase(_ words: ArraySlice<Substring>) -> String? {
        let punctuation = CharacterSet(charactersIn: ".,!?;:…")
        // A leading dot may identify a hidden file rather than sentence punctuation.
        guard !words.contains(where: { $0.hasPrefix(".") }) else { return nil }
        let terms = words.map { $0.trimmingCharacters(in: punctuation) }
        guard
            terms.allSatisfy({ term in
                term.count >= 2 && term.contains(where: \.isLetter)
                    && term.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            })
        else { return nil }
        let phrase = terms.joined(separator: " ")
        return phrase.count <= 48 ? phrase : nil
    }

    private static func isTechnicalCorrection(alias: String, canonical: String) -> Bool {
        let marker =
            canonical.contains(where: { $0.isNumber || $0 == "-" || $0 == "_" })
            || canonical.split(separator: " ").contains { $0.dropFirst().contains(where: \.isUppercase) }
        let isCyrillic: (UnicodeScalar) -> Bool = { (0x0400...0x052F).contains($0.value) }
        let changesScript =
            alias.unicodeScalars.contains(where: isCyrillic)
            != canonical.unicodeScalars.contains(where: isCyrillic)
        return marker || changesScript
    }
}

/// Owns only the current result's transient review state. Never writes a dictionary,
/// observes another application, or learns from automatic post-processing.
public struct VocabularyLearningSession: Sendable {
    private var baseline: (id: UUID, text: String)?
    private var pending: (edited: String, proposal: VocabularyLearningProposal)?

    public init() {}

    public var hasBaseline: Bool { baseline != nil }
    public var pendingProposal: VocabularyLearningProposal? { pending?.proposal }

    public mutating func begin(sessionID: UUID, presentedText: String, enabled: Bool) {
        clear()
        guard enabled, !presentedText.isEmpty, presentedText.utf8.count <= 65_536 else { return }
        baseline = (sessionID, presentedText)
    }

    /// Call only from an explicit Review action, with the current edited text.
    public mutating func requestReview(
        edited: String, activeSessionID: UUID?, enabled: Bool
    ) -> VocabularyLearningProposal? {
        pending = nil
        guard enabled, let baseline, baseline.id == activeSessionID else {
            clear()
            return nil
        }
        guard
            let proposal = VocabularyLearningReview.propose(
                original: baseline.text,
                edited: edited,
                sessionID: baseline.id,
                activeSessionID: activeSessionID,
                enabled: enabled,
                explicitlyRequested: true
            )
        else { return nil }
        pending = (edited, proposal)
        return proposal
    }

    /// Consume exactly one approved proposal. A changed editor or session needs
    /// a new explicit review; opting out discards the entire transient baseline.
    public mutating func approve(
        edited: String, activeSessionID: UUID?, enabled: Bool
    ) -> VocabularyLearningProposal? {
        guard enabled, let baseline, baseline.id == activeSessionID else {
            clear()
            return nil
        }
        guard let pending, pending.edited == edited else {
            rejectReview()
            return nil
        }
        clear()
        return pending.proposal
    }

    public mutating func rejectReview() {
        pending = nil
    }

    public mutating func clear() {
        baseline = nil
        pending = nil
    }
}

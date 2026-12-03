import Foundation

public struct RecognitionHallucinationGuard: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var isEnabled: Bool
        /// Conservative lower bound of the active microphone's speech threshold.
        public var silenceThresholdDB: Float

        public init(isEnabled: Bool = false, silenceThresholdDB: Float = -52) {
            self.isEnabled = isEnabled
            self.silenceThresholdDB = silenceThresholdDB
        }

        public static let disabled = Configuration()
    }

    public init() {}

    /// Hex also avoids decoding digital silence, even without a neural VAD.
    /// Digital silence is always safe to skip. For real microphone noise,
    /// additionally require explicit VAD evidence of a silent chunk.
    public func shouldSkipDecoding(_ chunk: AudioChunk, configuration: Configuration) -> Bool {
        guard configuration.isEnabled, chunk.sampleRate.isFinite, chunk.sampleRate > 0,
            !chunk.samples.isEmpty
        else { return false }
        let onePCMStep: Float = 1.0 / 32_767.0
        if chunk.samples.allSatisfy({ $0.isFinite && abs($0) <= onePCMStep }) { return true }
        return chunk.duration >= 1
            && hasNoConfirmedSpeech(in: 0..<chunk.samples.count, chunk: chunk)
            && isLowSignal(chunk.samples[...], sampleRate: chunk.sampleRate, configuration: configuration)
    }

    /// Returns a conservative rejection reason for patterns that are very
    /// unlikely to be a faithful transcript. The feature is opt-in because a
    /// user may intentionally dictate repetitive text.
    public func rejectionReason(
        for text: String,
        chunk: AudioChunk,
        configuration: Configuration
    ) -> String? {
        guard configuration.isEnabled else { return nil }
        let normalized = tokens(text)
        guard !normalized.isEmpty else { return nil }

        if isKnownArtifact(normalized),
            isUnsupportedArtifact(in: 0..<chunk.samples.count, chunk: chunk, configuration: configuration)
        {
            return "typical hallucination phrase without speech support"
        }

        let speechDuration: TimeInterval
        if let speechRange = chunk.speechRange, chunk.sampleRate > 0 {
            speechDuration = Double(speechRange.count) / chunk.sampleRate
        } else {
            speechDuration = chunk.duration
        }

        if speechDuration < 0.22, normalized.count >= 5 {
            return "too much text for a very short speech fragment"
        }

        if hasImplausibleShortSpeechRate(text, duration: speechDuration) {
            return "implausibly long word or phrase for a very short speech fragment"
        }

        let nonWhitespaceCount = text.filter { !$0.isWhitespace }.count
        if speechDuration > 0, nonWhitespaceCount >= 24,
            Double(nonWhitespaceCount) / speechDuration > 55
        {
            return "implausible text rate"
        }

        if trimmingRepetitionTail(from: text, configuration: configuration) != text {
            return "repeated output tail"
        }
        return nil
    }

    /// Screen an independently decoded offline fragment before merging it
    /// with other fragments. A rejected quiet tail cannot erase valid speech.
    public func filteringIndependentText(
        _ text: String, chunk: AudioChunk, configuration: Configuration
    ) -> String {
        let trimmed = trimmingRepetitionTail(from: text, configuration: configuration)
        return rejectionReason(for: trimmed, chunk: chunk, configuration: configuration) == nil ? trimmed : ""
    }

    /// Post-decode equivalent of a conservative repetition stop: preserve
    /// the non-repeating prefix and one copy of the loop. Never trim a
    /// mid-sentence repetition followed by other words.
    public func trimmingRepetitionTail(from text: String, configuration: Configuration) -> String {
        guard configuration.isEnabled else { return text }
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard let cutoff = repetitionCutoff(words.map { $0.lowercased() }) else { return text }
        return String(text[..<words[cutoff].startIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prefer actual lexical token IDs over token text, excluding native
    /// timestamp/control tokens. Verify the complete byte-exact transcript
    /// before using either form of evidence; otherwise fall back to words.
    public func trimmingRepetitionTail(
        from result: WhisperTranscriptionResult, configuration: Configuration
    ) -> WhisperTranscriptionResult {
        guard configuration.isEnabled else { return result }
        let lexical = result.tokens.filter { $0.lexicalTokenID != nil }
        let lexicalPieces = lexical.map(\.text)
        let lexicalIDs = lexical.compactMap(\.lexicalTokenID)
        let pieces = result.tokens.map(\.text)
        let normalized = TranscriptTextNormalizer.normalize(result.text)
        let trimmed: String
        if !lexicalIDs.isEmpty, lexicalPieces.allSatisfy({ !$0.isEmpty }),
            TranscriptTextNormalizer.normalize(lexicalPieces.joined()).utf8.elementsEqual(normalized.utf8)
        {
            if let cutoff = repetitionCutoff(lexicalIDs) {
                trimmed = TranscriptTextNormalizer.normalize(lexicalPieces.prefix(cutoff).joined())
            } else {
                trimmed = trimmingRepetitionTail(from: result.text, configuration: configuration)
            }
        } else if !pieces.isEmpty, pieces.allSatisfy({ !$0.isEmpty }),
            TranscriptTextNormalizer.normalize(pieces.joined()).utf8.elementsEqual(normalized.utf8),
            let cutoff = repetitionCutoff(pieces)
        {
            trimmed = TranscriptTextNormalizer.normalize(pieces.prefix(cutoff).joined())
        } else {
            trimmed = trimmingRepetitionTail(from: result.text, configuration: configuration)
        }
        guard trimmed != result.text else { return result }
        // Do not attach stale timestamps or token evidence to truncated text.
        return WhisperTranscriptionResult(
            text: trimmed, segments: [], detectedLanguage: result.detectedLanguage,
            inferenceDuration: result.inferenceDuration
        )
    }

    private func repetitionCutoff<Unit: Equatable>(_ units: [Unit]) -> Int? {
        // Reference: transcribe.cpp 762cd9f, repetition guard stop bar.
        // Eight copies, at least 64 units, tapering to four copies for
        // long blocks. No weaker budget-stop bar: our engines don't expose
        // reliable decoder budget/EOS status to this post-decode filter.
        let maximumBlock = min(128, units.count / 4)
        guard maximumBlock > 0 else { return nil }
        for block in 1...maximumBlock {
            let span = min(max(8 * block, 64), 192)
            let copies = max(4, (span + block - 1) / block)
            let required = copies * block
            guard required <= units.count else { continue }
            let start = units.count - required
            guard (start + block..<units.count).allSatisfy({ units[$0] == units[$0 - block] })
            else { continue }
            var end = units.count
            while end >= 2 * block,
                units[(end - block)..<end].elementsEqual(units[(end - 2 * block)..<(end - block)])
            {
                end -= block
            }
            return end
        }
        return nil
    }

    /// Remove only independently timed artifact segments. A silent tail must
    /// not discard real speech elsewhere in the same inference window.
    public func filteringLowSignalArtifacts(
        from result: WhisperTranscriptionResult,
        chunk: AudioChunk,
        configuration: Configuration
    ) -> WhisperTranscriptionResult {
        guard configuration.isEnabled else { return result }
        guard !result.segments.isEmpty else {
            guard isKnownArtifact(tokens(result.text)),
                isUnsupportedArtifact(in: 0..<chunk.samples.count, chunk: chunk, configuration: configuration)
            else { return result }
            return WhisperTranscriptionResult(
                text: "", segments: [], detectedLanguage: result.detectedLanguage,
                inferenceDuration: result.inferenceDuration
            )
        }
        // Repair results may carry baseline evidence for different text.
        // Match native concatenation (or legacy space-joined evidence) at
        // exact UTF-8 identity after the same spacing normalization as ASR.
        let segmentTexts = result.segments.map(\.text)
        let separator: String
        if TranscriptTextNormalizer.normalize(segmentTexts.joined()).utf8.elementsEqual(result.text.utf8) {
            separator = ""
        } else if TranscriptTextNormalizer.normalize(segmentTexts.joined(separator: " "))
            .utf8.elementsEqual(result.text.utf8)
        {
            separator = " "
        } else {
            return result
        }
        let retained = result.segments.filter { segment in
            guard chunk.sampleRate.isFinite, chunk.sampleRate > 0,
                segment.startTime.isFinite, segment.endTime.isFinite,
                segment.startTime >= 0, segment.endTime > segment.startTime,
                segment.startTime < chunk.duration
            else { return true }
            let knownArtifact = isKnownArtifact(tokens(segment.text))
            // Timestamped hallucinations need not match a known phrase. Only
            // use the short-rate rule for a complete in-bounds interval, and
            // require low acoustic signal throughout that interval below.
            let implausibleRate =
                segment.endTime <= chunk.duration
                && hasImplausibleShortSpeechRate(segment.text, duration: segment.endTime - segment.startTime)
            guard knownArtifact || implausibleRate else { return true }
            let lower = Int((segment.startTime * chunk.sampleRate).rounded(.down))
            let upper = Int((min(segment.endTime, chunk.duration) * chunk.sampleRate).rounded(.up))
            let range = lower..<min(upper, chunk.samples.count)
            if knownArtifact {
                return !isUnsupportedArtifact(
                    in: range, chunk: chunk, configuration: configuration,
                    noSpeechProbability: segment.noSpeechProbability
                )
            }
            return !isLowSignal(
                chunk.samples[range], sampleRate: chunk.sampleRate, configuration: configuration
            )
        }
        guard retained.count != result.segments.count else { return result }
        return WhisperTranscriptionResult(
            text: TranscriptTextNormalizer.normalize(retained.map(\.text).joined(separator: separator)),
            segments: retained, detectedLanguage: result.detectedLanguage,
            inferenceDuration: result.inferenceDuration
        )
    }

    public func rejectionReason(
        for result: WhisperTranscriptionResult,
        chunk: AudioChunk,
        configuration: Configuration
    ) -> String? {
        let filtered = filteringLowSignalArtifacts(from: result, chunk: chunk, configuration: configuration)
        if filtered.text != result.text || filtered.segments.count != result.segments.count {
            return "unsupported transcript segment over low-level audio"
        }
        if trimmingRepetitionTail(from: result, configuration: configuration).text != result.text {
            return "repeated output tail"
        }
        return rejectionReason(for: result.text, chunk: chunk, configuration: configuration)
    }

    private func hasImplausibleShortSpeechRate(_ text: String, duration: TimeInterval) -> Bool {
        // Catch long single-word hallucinations without requiring five tokens
        // or 24 characters. Keep the threshold deliberately high; do not
        // infer a language mismatch or reject ordinary short technical terms.
        guard duration.isFinite, duration > 0, duration <= 0.35 else { return false }
        let letters = text.filter(\.isLetter).count
        return letters >= 12 && Double(letters) / duration > 80
    }

    private func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private func isKnownArtifact(_ words: [String]) -> Bool {
        let phrase = words.joined(separator: " ")
        if [
            "thank you", "thanks", "thanks for watching", "thank you for watching",
            "спасибо", "спасибо за просмотр", "спасибо за внимание", "продолжение следует",
            "subtitles by the amara org community",
        ].contains(phrase) {
            return true
        }
        return phrase.hasPrefix("субтитры подготовил ")
            || phrase.hasPrefix("субтитры подготовила ")
            || phrase.hasPrefix("субтитры сделал ")
            || phrase.hasPrefix("субтитры делал ")
            || phrase.hasPrefix("субтитры создавались сообществом ")
            || phrase.hasPrefix("субтитры создал ")
            || phrase.hasPrefix("редактор субтитров ")
            || phrase.hasPrefix("корректор ")
    }

    /// VAD evidence is a bounding interval, not a frame-by-frame mask.
    /// Never infer silence inside that interval, or from missing metadata.
    private func hasNoConfirmedSpeech(in range: Range<Int>, chunk: AudioChunk) -> Bool {
        guard chunk.speechEvidenceAnalyzed, chunk.sampleRate.isFinite, chunk.sampleRate > 0 else { return false }
        guard let speech = chunk.speechRange else { return true }
        guard !speech.isEmpty, speech.lowerBound >= 0, speech.upperBound <= chunk.samples.count else { return false }
        let margin = Int(min(chunk.sampleRate * 0.25, Double(chunk.samples.count)))
        return range.upperBound <= max(0, speech.lowerBound - margin)
            || range.lowerBound >= speech.upperBound + min(margin, chunk.samples.count - speech.upperBound)
    }

    private func isUnsupportedArtifact(
        in range: Range<Int>,
        chunk: AudioChunk,
        configuration: Configuration,
        noSpeechProbability: Double = 0
    ) -> Bool {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= chunk.samples.count else { return false }
        let samples = chunk.samples[range]
        if isLowSignal(samples, sampleRate: chunk.sampleRate, configuration: configuration) { return true }
        // Real recordings are not digitally silent. An isolated click or
        // a higher noise floor need not invalidate independent VAD evidence.
        guard hasNoConfirmedSpeech(in: range, chunk: chunk) else { return false }
        if noSpeechProbability.isFinite, (0.8...1).contains(noSpeechProbability),
            samples.allSatisfy(\.isFinite)
        {
            return true
        }
        // Without decoder evidence, tolerate only brief transients in a
        // mostly quiet interval. Preserve actual quiet speech if uncertain.
        guard Double(range.count) / chunk.sampleRate >= 1 else { return false }
        return isLowSignal(
            samples, sampleRate: chunk.sampleRate, configuration: configuration, maximumLoudDuration: 0.04
        )
    }

    private func isLowSignal(
        _ samples: ArraySlice<Float>,
        sampleRate: Double,
        configuration: Configuration,
        maximumLoudDuration: TimeInterval = 0
    ) -> Bool {
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 0,
            configuration.silenceThresholdDB.isFinite
        else { return false }
        let windowSize = max(1, Int(min(sampleRate * 0.02, Double(samples.count))))
        let thresholdPower = pow(10.0, Double(configuration.silenceThresholdDB) / 10)
        var start = samples.startIndex
        var loudDuration: TimeInterval = 0
        while start < samples.endIndex {
            let end = min(start + windowSize, samples.endIndex)
            var power = 0.0
            for sample in samples[start..<end] {
                guard sample.isFinite else { return false }
                power += Double(sample) * Double(sample)
            }
            // Test windows individually: a short spoken phrase must not
            // disappear in a long silent segment's average.
            if power / Double(end - start) >= thresholdPower {
                loudDuration += Double(end - start) / sampleRate
                if loudDuration > maximumLoudDuration { return false }
            }
            start = end
        }
        return true
    }
}

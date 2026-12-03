import Foundation
import VoicePanelCore

let recognitionHallucinationGuardChecks: [CheckCase] = [
    CheckCase(name: "Known silent microphone chunk skips decoding but unknown or detected speech does not") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let samples = Array(repeating: Float(0.001), count: 300)
        let silent = AudioChunk(
            samples: samples, sampleRate: 100, boundaryReason: .stopped, speechEvidenceAnalyzed: true
        )
        let voiced = AudioChunk(
            samples: samples, sampleRate: 100, boundaryReason: .stopped,
            speechRange: 100..<180, speechEvidenceAnalyzed: true
        )
        try expect(
            policy.shouldSkipDecoding(silent, configuration: enabled), "confirmed quiet microphone noise decoded")
        try expect(!policy.shouldSkipDecoding(voiced, configuration: enabled), "quiet speech was skipped")
        try expect(!policy.shouldSkipDecoding(artifactChunk(samples), configuration: enabled), "unknown VAD skipped")
        try expect(!policy.shouldSkipDecoding(silent, configuration: .disabled), "disabled guard skipped decoding")
    },
    CheckCase(name: "Whisper gratitude over a silent noisy tail is filtered only with independent evidence") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let real = artifactSegment("Проверка.", start: 0, end: 1)
        let fake = WhisperSegmentEvidence(
            text: "Thank you.", startTime: 2, endTime: 3.5, noSpeechProbability: 0.91, tokens: []
        )
        let result = artifactResult([real, fake])
        let samples = Array(repeating: Float(0.1), count: 100) + Array(repeating: Float(0.006), count: 300)
        let chunk = AudioChunk(
            samples: samples, sampleRate: 100, boundaryReason: .stopped,
            speechRange: 0..<100, speechEvidenceAnalyzed: true
        )
        try expectEqual(
            policy.filteringLowSignalArtifacts(from: result, chunk: chunk, configuration: enabled).text, real.text)
        let spoken = AudioChunk(
            samples: samples, sampleRate: 100, boundaryReason: .stopped,
            speechRange: 0..<350, speechEvidenceAnalyzed: true
        )
        try expectEqual(policy.filteringLowSignalArtifacts(from: result, chunk: spoken, configuration: enabled), result)
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: result, chunk: artifactChunk(samples), configuration: enabled), result)
        try expectEqual(
            policy.filteringLowSignalArtifacts(from: result, chunk: chunk, configuration: .disabled), result)
        var quiet = Array(repeating: Float(0.001), count: 300)
        quiet[40] = 0.2
        let click = AudioChunk(samples: quiet, sampleRate: 100, boundaryReason: .stopped, speechEvidenceAnalyzed: true)
        try expectEqual(policy.filteringIndependentText("Thank you.", chunk: click, configuration: enabled), "")
        try expectEqual(
            policy.filteringIndependentText("Thank you.", chunk: artifactChunk(quiet), configuration: enabled),
            "Thank you.")
    },
    CheckCase(name: "Digital silence skips decoding only when enabled and unambiguously silent") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let step: Float = 1.0 / 32_767.0
        for samples: [Float] in [[0, 0], [0, step, -step]] {
            let chunk = artifactChunk(samples)
            try expect(policy.shouldSkipDecoding(chunk, configuration: enabled), "digital silence was not skipped")
            try expect(!policy.shouldSkipDecoding(chunk, configuration: .disabled), "disabled guard skipped decoding")
        }
        for samples: [Float] in [[], [0.001], [0, step * 2], [0, .nan], [0, .infinity], [0, 0.1]] {
            try expect(
                !policy.shouldSkipDecoding(artifactChunk(samples), configuration: enabled),
                "non-silent or invalid PCM was skipped")
        }
        try expect(
            !policy.shouldSkipDecoding(
                AudioChunk(samples: [0], sampleRate: 0, boundaryReason: .stopped), configuration: enabled),
            "invalid sample rate was treated as silence")
    },
    CheckCase(name: "Independent offline fragments preserve real speech before merging") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let loud = artifactChunk(Array(repeating: 0.1, count: 100))
        let quiet = artifactChunk(Array(repeating: 0.0001, count: 100))
        let real = "Проверяем Qwen."
        let artifact = "Thank you."
        let parts = [
            policy.filteringIndependentText(real, chunk: loud, configuration: enabled),
            policy.filteringIndependentText(artifact, chunk: quiet, configuration: enabled),
        ]
        try expectEqual(TranscriptTextMerger.merge(parts), real)
        try expectEqual(policy.filteringIndependentText(artifact, chunk: loud, configuration: enabled), artifact)
        try expectEqual(policy.filteringIndependentText(artifact, chunk: quiet, configuration: .disabled), artifact)
        let loop = "keep " + Array(repeating: "hello", count: 64).joined(separator: " ")
        try expectEqual(policy.filteringIndependentText(loop, chunk: loud, configuration: enabled), "keep hello")
    },
    CheckCase(name: "Hallucination guard is disabled by default") {
        let chunk = AudioChunk(
            samples: Array(repeating: 0.1, count: 100),
            sampleRate: 100,
            boundaryReason: .silence
        )
        let reason = RecognitionHallucinationGuard().rejectionReason(
            for: "test test test test test test",
            chunk: chunk,
            configuration: .disabled
        )
        try expectEqual(reason, nil)
    },

    CheckCase(name: "Hallucination guard accepts short non-repeating transcripts") {
        let chunk = AudioChunk(
            samples: Array(repeating: 0.1, count: 300),
            sampleRate: 100,
            boundaryReason: .stopped
        )
        for text in ["hello", "hello world", "hello from VoicePanel"] {
            let reason = RecognitionHallucinationGuard().rejectionReason(
                for: text,
                chunk: chunk,
                configuration: .init(isEnabled: true)
            )
            try expectEqual(reason, nil)
        }
    },
    CheckCase(name: "Short hesitation cannot support a long hallucinated word") {
        let policy = RecognitionHallucinationGuard()
        let chunk = AudioChunk(
            samples: Array(repeating: 0.1, count: 100),
            sampleRate: 100, boundaryReason: .stopped,
            speechRange: 20..<30, speechEvidenceAnalyzed: true)
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        try expect(
            policy.rejectionReason(for: "internationalization", chunk: chunk, configuration: enabled) != nil,
            "a long word cannot fit in a 100 ms speech fragment")
        try expectEqual(policy.rejectionReason(for: "Qwen", chunk: chunk, configuration: enabled), nil)
        try expectEqual(
            policy.rejectionReason(for: "internationalization", chunk: chunk, configuration: .disabled), nil)
        try expectEqual(
            policy.rejectionReason(
                for: "Проверяем internationalization", chunk: artifactChunk(Array(repeating: 0.1, count: 300)),
                configuration: enabled), nil)
    },
    CheckCase(name: "Whisper removes an implausibly dense quiet tail independently") {
        let real = artifactSegment("Проверяем запись.", start: 0, end: 1)
        let fake = artifactSegment("internationalization", start: 1, end: 1.1)
        let result = artifactResult([real, fake])
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let quietTail = artifactChunk(Array(repeating: 0.1, count: 100) + Array(repeating: 0.0001, count: 100))
        let filtered = policy.filteringLowSignalArtifacts(from: result, chunk: quietTail, configuration: enabled)
        try expectEqual(filtered.text, real.text)
        try expectEqual(filtered.segments, [real])
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: result, chunk: artifactChunk(Array(repeating: 0.1, count: 200)), configuration: enabled), result)
        try expectEqual(
            policy.filteringLowSignalArtifacts(from: result, chunk: quietTail, configuration: .disabled), result)
        let outOfBounds = artifactResult([real, artifactSegment("internationalization", start: 1.9, end: 2.01)])
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: outOfBounds, chunk: quietTail, configuration: enabled), outOfBounds)
    },
    CheckCase(name: "Hallucination guard rejects repeated token loops") {
        let chunk = AudioChunk(
            samples: Array(repeating: 0.1, count: 500),
            sampleRate: 100,
            boundaryReason: .silence
        )
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let repeated = Array(repeating: "hello", count: 64).joined(separator: " ")
        try expect(
            policy.rejectionReason(for: repeated, chunk: chunk, configuration: enabled) != nil,
            "a long repeated token loop should be rejected if it cannot be trimmed")
        try expectEqual(policy.trimmingRepetitionTail(from: repeated, configuration: enabled), "hello")
        try expectEqual(
            policy.rejectionReason(for: "hello hello hello hello hello hello", chunk: chunk, configuration: enabled),
            nil)
    },
    CheckCase(name: "Hex-inspired repetition threshold preserves prefix and one copy") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        for (size, copies) in [(1, 64), (2, 32), (4, 16), (8, 8), (20, 8), (30, 7), (48, 4), (128, 4)] {
            let block = (0..<size).map { "word\($0)" }.joined(separator: " ")
            let before = "Проверка. " + Array(repeating: block, count: copies - 1).joined(separator: " ")
            let loop = "Проверка. " + Array(repeating: block, count: copies).joined(separator: " ")
            try expectEqual(policy.trimmingRepetitionTail(from: before, configuration: enabled), before)
            try expectEqual(policy.trimmingRepetitionTail(from: loop, configuration: enabled), "Проверка. " + block)
            try expectEqual(
                policy.trimmingRepetitionTail(from: loop + " continue", configuration: enabled),
                loop + " continue")
            try expectEqual(policy.trimmingRepetitionTail(from: loop, configuration: .disabled), loop)
        }
        let no = "нет, нет, нет, нет, нет, нет"
        try expectEqual(policy.trimmingRepetitionTail(from: no, configuration: enabled), no)
    },
    CheckCase(name: "Whisper uses verified subword evidence and discards stale timings after trim") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let pieces = ["Проверка."] + Array(repeating: [" long", "word"], count: 32).flatMap { $0 }
        let segment = WhisperSegmentEvidence(
            text: pieces.joined(), startTime: 0, endTime: 2, noSpeechProbability: 0,
            tokens: pieces.map { WhisperTokenEvidence(text: $0, startTime: nil, endTime: nil, probability: 0.9) })
        let source = artifactResult([segment])
        let trimmed = policy.trimmingRepetitionTail(from: source, configuration: enabled)
        try expectEqual(trimmed.text, "Проверка. longword")
        try expectEqual(trimmed.segments, [])
        try expectEqual(trimmed.detectedLanguage, source.detectedLanguage)
        try expectEqual(policy.trimmingRepetitionTail(from: source, configuration: .disabled), source)
        let mismatched = artifactResult([segment], text: "другая речь")
        try expectEqual(policy.trimmingRepetitionTail(from: mismatched, configuration: enabled), mismatched)
    },
    CheckCase(name: "Whisper lexical IDs exclude timestamps and require exact reconstructed bytes") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let prefix = "cafe\u{301}."
        let prefixToken = WhisperTokenEvidence(
            text: prefix, startTime: nil, endTime: nil, probability: 0.9, lexicalTokenID: 1)
        let control = WhisperTokenEvidence(text: "[timestamp]", startTime: nil, endTime: nil, probability: 0.9)
        let repeated = Array(
            repeating: [
                WhisperTokenEvidence(text: " long", startTime: nil, endTime: nil, probability: 0.9, lexicalTokenID: 2),
                WhisperTokenEvidence(text: "word", startTime: nil, endTime: nil, probability: 0.9, lexicalTokenID: 3),
            ], count: 32
        ).flatMap { $0 }
        let lexical = [prefixToken] + repeated
        let segment = WhisperSegmentEvidence(
            text: lexical.map(\.text).joined(), startTime: 0, endTime: 2, noSpeechProbability: 0,
            tokens: [control] + lexical + [control])
        let source = artifactResult([segment])
        try expectEqual(
            Array(policy.trimmingRepetitionTail(from: source, configuration: enabled).text.utf8),
            Array((prefix + " longword").utf8))
        // Same normalized Unicode meaning but different UTF-8 bytes: never
        // reconstruct a transcript from incompatible source evidence.
        let mismatch = artifactResult([segment], text: "café." + repeated.map(\.text).joined())
        try expectEqual(policy.trimmingRepetitionTail(from: mismatch, configuration: enabled), mismatch)
    },
    CheckCase(name: "Whisper artifact filtering preserves exact retained technical text") {
        let policy = RecognitionHallucinationGuard()
        let enabled = RecognitionHallucinationGuard.Configuration(isEnabled: true)
        let prefix = "cafe\u{301} /tmp/file!"
        let real = artifactSegment(prefix, start: 0, end: 1)
        let fake = artifactSegment(" Thank you.", start: 1, end: 3)
        let audio = artifactChunk(Array(repeating: 0.1, count: 100) + Array(repeating: 0, count: 200))
        let source = artifactResult([real, fake], text: prefix + fake.text)
        try expectEqual(
            Array(
                policy.filteringLowSignalArtifacts(
                    from: source, chunk: audio, configuration: enabled
                ).text.utf8), Array(prefix.utf8))
        for edited in ["café /tmp/file! Thank you.", "cafe\u{301} /tmp/file? Thank you."] {
            let mismatch = artifactResult([real, fake], text: edited)
            try expectEqual(
                policy.filteringLowSignalArtifacts(from: mismatch, chunk: audio, configuration: enabled),
                mismatch)
        }
    },
    CheckCase(name: "Hallucination guard detects standalone gratitude and Russian subtitle credits over quiet audio") {
        let guardPolicy = RecognitionHallucinationGuard()
        let quiet = artifactChunk(Array(repeating: 0.0001, count: 300))
        for text in [
            "Thank you.", "THANK YOU!", "Спасибо за просмотр!",
            "Субтитры подготовил Иван Иванов", "Редактор субтитров А. Синецкая",
            "Корректор А. Егорова", "Продолжение следует...", "Субтитры делал DimaTorzok",
            "Субтитры создавались сообществом Amara.org",
        ] {
            try expect(
                guardPolicy.rejectionReason(for: text, chunk: quiet, configuration: .init(isEnabled: true)) != nil,
                "quiet artifact escaped: \(text)")
            try expectEqual(
                guardPolicy.rejectionReason(
                    for: text, chunk: artifactChunk(Array(repeating: 0.1, count: 300)),
                    configuration: .init(isEnabled: true)), nil)
        }
        try expectEqual(
            guardPolicy.rejectionReason(
                for: "Я сказал thank you и продолжил", chunk: quiet,
                configuration: .init(isEnabled: true)), nil)
    },
    CheckCase(name: "Whisper filters a silent artifact tail without losing the real speech prefix") {
        let real = artifactSegment("Проверяем запись.", start: 0, end: 1)
        let fake = artifactSegment("Thank you.", start: 1, end: 3)
        let result = artifactResult([real, fake])
        let filtered = RecognitionHallucinationGuard().filteringLowSignalArtifacts(
            from: result,
            chunk: artifactChunk(Array(repeating: 0.1, count: 100) + Array(repeating: 0.0001, count: 200)),
            configuration: .init(isEnabled: true))
        try expectEqual(filtered.text, real.text)
        try expectEqual(filtered.segments, [real])
        try expectEqual(filtered.inferenceDuration, result.inferenceDuration)
    },
    CheckCase(name: "Whisper preserves audible gratitude even in a mostly silent segment") {
        let result = artifactResult([artifactSegment("Thank you.", start: 0, end: 10)])
        var samples = Array(repeating: Float(0.0001), count: 1000)
        samples.replaceSubrange(450..<470, with: Array(repeating: 0.1, count: 20))
        try expectEqual(
            RecognitionHallucinationGuard().filteringLowSignalArtifacts(
                from: result, chunk: artifactChunk(samples), configuration: .init(isEnabled: true)), result)
    },
    CheckCase(name: "Whisper leaves disabled protection and uncertain timestamps untouched") {
        let quiet = artifactChunk(Array(repeating: 0.0001, count: 300))
        let policy = RecognitionHallucinationGuard()
        let valid = artifactResult([artifactSegment("Thank you.", start: 0, end: 3)])
        try expectEqual(policy.filteringLowSignalArtifacts(from: valid, chunk: quiet, configuration: .disabled), valid)
        for (start, end) in [(Double.nan, 3.0), (0.0, Double.infinity), (-1.0, 2.0), (3.0, 4.0), (1.0, 1.0)] {
            let result = artifactResult([artifactSegment("Thank you.", start: start, end: end)])
            // NaN does not compare equal, so compare the untouched text instead.
            try expectEqual(
                policy.filteringLowSignalArtifacts(
                    from: result, chunk: quiet,
                    configuration: .init(isEnabled: true)
                ).text, result.text)
            try expectEqual(
                policy.rejectionReason(
                    for: result, chunk: artifactChunk(Array(repeating: 0.1, count: 300)),
                    configuration: .init(isEnabled: true)
                ), nil)
        }
    },
    CheckCase(name: "Whisper quiet ordinary text and mismatched evidence are preserved") {
        let quiet = artifactChunk(Array(repeating: 0.0001, count: 300))
        let result = artifactResult([artifactSegment("Тихая настоящая речь", start: 0, end: 3)])
        let policy = RecognitionHallucinationGuard()
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: result, chunk: quiet,
                configuration: .init(isEnabled: true)), result)
        let patched = WhisperTranscriptionResult(
            text: "Исправленная настоящая речь",
            segments: [artifactSegment("Thank you.", start: 0, end: 3)], detectedLanguage: "ru", inferenceDuration: 0.1)
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: patched, chunk: quiet,
                configuration: .init(isEnabled: true)), patched)
    },
    CheckCase(name: "Hallucination signal threshold is configurable and fails open on invalid PCM") {
        let policy = RecognitionHallucinationGuard()
        let quiet = artifactChunk(Array(repeating: 0.001, count: 300))
        try expect(
            policy.rejectionReason(
                for: "Thank you", chunk: quiet,
                configuration: .init(isEnabled: true, silenceThresholdDB: -55)) != nil,
            "below-threshold artifact survived")
        try expectEqual(
            policy.rejectionReason(
                for: "Thank you", chunk: quiet,
                configuration: .init(isEnabled: true, silenceThresholdDB: -65)), nil)
        try expectEqual(
            policy.rejectionReason(
                for: "Thank you", chunk: artifactChunk([.nan]),
                configuration: .init(isEnabled: true)), nil)
    },
    CheckCase(name: "Whisper artifacts without segment metadata use the complete audio window") {
        let result = artifactResult([], text: "Thank you.")
        let policy = RecognitionHallucinationGuard()
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: result,
                chunk: artifactChunk(Array(repeating: 0, count: 300)), configuration: .init(isEnabled: true)
            ).text, "")
        try expectEqual(
            policy.filteringLowSignalArtifacts(
                from: result,
                chunk: artifactChunk(Array(repeating: 0.1, count: 300)), configuration: .init(isEnabled: true)), result)
    },
]

private func artifactChunk(_ samples: [Float]) -> AudioChunk {
    AudioChunk(samples: samples, sampleRate: 100, boundaryReason: .stopped)
}

private func artifactSegment(_ text: String, start: Double, end: Double) -> WhisperSegmentEvidence {
    WhisperSegmentEvidence(text: text, startTime: start, endTime: end, noSpeechProbability: 0, tokens: [])
}

private func artifactResult(_ segments: [WhisperSegmentEvidence], text: String? = nil) -> WhisperTranscriptionResult {
    WhisperTranscriptionResult(
        text: text ?? segments.map(\.text).joined(separator: " "), segments: segments,
        detectedLanguage: "ru", inferenceDuration: 0.1)
}

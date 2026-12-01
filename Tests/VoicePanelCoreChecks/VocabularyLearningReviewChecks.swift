import Foundation
import VoicePanelCore

let vocabularyLearningReviewChecks: [CheckCase] = [
    CheckCase(name: "Russian spoken term corrected to English") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Проверим кью вен сегодня",
            edited: "Проверим Qwen сегодня",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, "кью вен")
        try expectEqual(result?.canonical, "Qwen")
    },
    CheckCase(name: "technical case preserved") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try swiftui today",
            edited: "Try SwiftUI today",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, "swiftui")
        try expectEqual(result?.canonical, "SwiftUI")
    },
    CheckCase(name: "technical model digit retained") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Use qwen now",
            edited: "Use Qwen3 now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, "qwen")
        try expectEqual(result?.canonical, "Qwen3")
    },
    CheckCase(name: "ordinary word substitution not learned") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try writing now",
            edited: "Try reading now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "unchanged text yields no proposal") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try SwiftUI today",
            edited: "Try SwiftUI today",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "stale session rejected") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try swiftui today",
            edited: "Try SwiftUI today",
            sessionID: sessionID,
            activeSessionID: UUID(),
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "no active session rejected") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try swiftui today",
            edited: "Try SwiftUI today",
            sessionID: sessionID,
            activeSessionID: nil,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "opt-out prevents proposal") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try swiftui today",
            edited: "Try SwiftUI today",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: false,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "no automatic proposal") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try swiftui today",
            edited: "Try SwiftUI today",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: false
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "insertion ignored") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try now",
            edited: "Try SwiftUI now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "deletion ignored") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try swiftui now",
            edited: "Try now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "pure numeric edit rejected") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try 123 now",
            edited: "Try GPT4 now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "path not learned") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try /tmp/x now",
            edited: "Try SwiftUI now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "email not learned") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try a@b.com now",
            edited: "Try SwiftUI now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "no surrounding unchanged context") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "swiftui",
            edited: "SwiftUI",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "multiple separate edits rejected") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try git and swiftui today",
            edited: "Try GitHub and SwiftUI today",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, nil)
        try expectEqual(result?.canonical, nil)
    },
    CheckCase(name: "sentence punctuation not learned") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Try кью вен.",
            edited: "Try Qwen.",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result?.alias, "кью вен")
        try expectEqual(result?.canonical, "Qwen")
    },
]

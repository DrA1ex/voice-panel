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
    CheckCase(name: "dotfile is not learned as a normal term") {
        let sessionID = UUID()
        let result = VocabularyLearningReview.propose(
            original: "Read .env now",
            edited: "Read SwiftUI now",
            sessionID: sessionID,
            activeSessionID: sessionID,
            enabled: true,
            explicitlyRequested: true
        )
        try expectEqual(result, nil)
    },
    CheckCase(name: "learning approval is explicit and one-shot") {
        let id = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: id, presentedText: "Try swiftui today", enabled: true)
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
        let proposal = session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true)
        try expectEqual(proposal?.canonical, "SwiftUI")
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), proposal)
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
    },
    CheckCase(name: "learning approval cannot apply after editor changes") {
        let id = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: id, presentedText: "Try swiftui today", enabled: true)
        try expectEqual(
            session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true)?.canonical,
            "SwiftUI"
        )
        try expectEqual(session.approve(edited: "Try SwiftUI tomorrow", activeSessionID: id, enabled: true), nil)
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
    },
    CheckCase(name: "new session invalidates prior learning proposal") {
        let old = UUID()
        let new = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: old, presentedText: "Try swiftui today", enabled: true)
        _ = session.requestReview(edited: "Try SwiftUI today", activeSessionID: old, enabled: true)
        session.begin(sessionID: new, presentedText: "Different session", enabled: true)
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: new, enabled: true), nil)
    },
    CheckCase(name: "learning opt-out clears session and pending approval") {
        let id = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: id, presentedText: "Try swiftui today", enabled: true)
        _ = session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true)
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: false), nil)
        try expectEqual(session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
    },
    CheckCase(name: "disabled learning never captures presented text") {
        let id = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: id, presentedText: "Try swiftui today", enabled: false)
        try expectEqual(session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
    },
    CheckCase(name: "rejecting review does not save and permits a fresh review") {
        let id = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: id, presentedText: "Try swiftui today", enabled: true)
        let proposal = session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true)
        session.rejectReview()
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
        try expectEqual(
            session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), proposal)
        session.clear()
        try expectEqual(session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true), nil)
    },
    CheckCase(name: "approved vocabulary pair becomes one existing-format rule") {
        let id = UUID()
        var session = VocabularyLearningSession()
        session.begin(sessionID: id, presentedText: "Try swiftui today", enabled: true)
        _ = session.requestReview(edited: "Try SwiftUI today", activeSessionID: id, enabled: true)
        let approved = session.approve(edited: "Try SwiftUI today", activeSessionID: id, enabled: true)
        let updated = approved?.appending(to: "кью вен => Qwen")
        try expectEqual(updated, "кью вен => Qwen\nswiftui => SwiftUI")
        let dictionary = PronunciationDictionary(updated ?? "", enabled: true)
        try expectEqual(dictionary.replacing(in: "swiftui and кью вен"), "SwiftUI and Qwen")
        let disabled = PronunciationDictionary(updated ?? "", enabled: false)
        try expectEqual(disabled.replacing(in: "swiftui and кью вен"), "swiftui and кью вен")
    },
    CheckCase(name: "approval never replaces existing alias or normalizes user rules") {
        let id = UUID()
        let proposed = VocabularyLearningReview.propose(
            original: "Try swiftui today", edited: "Try SwiftUI today",
            sessionID: id, activeSessionID: id, enabled: true, explicitlyRequested: true
        )
        try expectEqual(proposed?.appending(to: "SWIFTUI => Other"), nil)
        try expectEqual(proposed?.appending(to: "swiftui => SwiftUI"), nil)
        try expectEqual(proposed?.appending(to: "swiftui => Other\nSWIFTUI => Different"), nil)
        try expectEqual(
            proposed?.appending(to: "invalid line\nother => Other\n"),
            "invalid line\nother => Other\nswiftui => SwiftUI"
        )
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

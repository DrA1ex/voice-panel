import Foundation
import VoicePanelCore

private struct ResolvedProfile: Equatable {
    let recognition: String
    let vocabulary: String
    let output: String
}

let applicationDictationProfileChecks: [CheckCase] = [
    CheckCase(name: "application profile is resolved once before preparation and survives focus changes") {
        var profiles = [
            "org.example.editor": ApplicationDictationProfile(
                recognitionProfileKey: "quality", vocabulary: "Swift", hotKeyCompletion: "paste"
            ),
            "org.example.browser": ApplicationDictationProfile(recognitionProfileKey: "lowLatency"),
        ]
        let global = ResolvedProfile(recognition: "recommended", vocabulary: "", output: "copy")
        var session = ApplicationDictationSession<ResolvedProfile>()
        var resolutionCount = 0
        session.begin(bundleIdentifier: "org.example.editor", profiles: profiles) { profile in
            resolutionCount += 1
            return ResolvedProfile(
                recognition: profile.recognitionProfileKey ?? global.recognition,
                vocabulary: profile.vocabulary ?? global.vocabulary,
                output: profile.hotKeyCompletion ?? global.output
            )
        }
        let prepared = session.configuration ?? global
        profiles["org.example.editor"] = profiles["org.example.browser"]
        try expectEqual(resolutionCount, 1)
        try expectEqual(prepared, ResolvedProfile(recognition: "quality", vocabulary: "Swift", output: "paste"))
        try expectEqual(session.configuration, prepared)
        session.end()
        try expectEqual(session.configuration ?? global, global)
    },
    CheckCase(name: "unmapped and missing applications use global settings") {
        let profiles = ["org.example.editor": ApplicationDictationProfile(recognitionProfileKey: "quality")]
        var session = ApplicationDictationSession<ApplicationDictationProfile>()
        session.begin(bundleIdentifier: "org.example.editor", profiles: profiles) { $0 }
        try expect(session.configuration != nil, "configured app")
        for identifier in [nil, "org.example.other", "ORG.EXAMPLE.EDITOR"] {
            session.begin(bundleIdentifier: identifier, profiles: profiles) { $0 }
            try expectEqual(session.configuration, nil)
        }
    },
    CheckCase(name: "all-inherited app entries do not create a session override") {
        let profiles = [
            "org.example.empty": ApplicationDictationProfile(),
            "org.example.vocabulary": ApplicationDictationProfile(vocabulary: ""),
            "org.example.output": ApplicationDictationProfile(hotKeyCompletion: "copyAndOpenEditor"),
            "org.example.menu": ApplicationDictationProfile(menuCompletion: "openEditor"),
        ]
        var session = ApplicationDictationSession<ApplicationDictationProfile>()
        var resolutions = 0
        for identifier in ["org.example.vocabulary", "org.example.output", "org.example.menu"] {
            session.begin(bundleIdentifier: identifier, profiles: profiles) { profile in
                resolutions += 1
                return profile
            }
            try expectEqual(session.configuration, profiles[identifier])
        }
        try expectEqual(resolutions, 3)
        session.begin(bundleIdentifier: "org.example.empty", profiles: profiles) { profile in
            resolutions += 1
            return profile
        }
        try expectEqual(session.configuration, nil)
        try expectEqual(resolutions, 3, "all-inherited entry must not resolve or freeze settings")
    },
    CheckCase(name: "recognition override resolves actual preset tuning and VAD or inherits global") {
        let microphone = VoiceActivityDetector.Configuration.noiseResistant
        let global = RecognitionConfigurationResolver.resolve(
            recognitionProfile: .recommended,
            microphoneEnvironmentProfile: .custom,
            customRecognitionTuning: .recommended,
            customMicrophoneConfiguration: microphone
        )
        let quality = RecognitionConfigurationResolver.resolve(
            recognitionProfile: .quality,
            microphoneEnvironmentProfile: .custom,
            customRecognitionTuning: .recommended,
            customMicrophoneConfiguration: microphone
        )
        var tuning = RecognitionTuningValues.lowLatency
        tuning.endOfSpeechSilenceDuration = 1.23
        let preset = SavedRecognitionPreset(name: "Custom", basedOn: .lowLatency, tuning: tuning)
        let saved = RecognitionConfigurationResolver.resolve(
            recognitionProfile: .custom,
            microphoneEnvironmentProfile: .custom,
            customRecognitionTuning: tuning,
            customMicrophoneConfiguration: microphone
        )
        let cases: [(String?, EffectiveRecognitionConfiguration)] = [
            ("quality", quality),
            (preset.id.uuidString, saved),
            (preset.id.uuidString.lowercased(), saved),
            (UUID().uuidString, global),
            ("custom", global),
            ("unknown", global),
            (nil, global),
        ]
        for (key, expected) in cases {
            let profile = ApplicationDictationProfile(recognitionProfileKey: key)
            let resolved = profile.resolveRecognition(
                global: global,
                customMicrophoneConfiguration: microphone,
                savedPresets: [preset]
            )
            try expectEqual(resolved, expected, key ?? "nil")
        }

        let profile = ApplicationDictationProfile(recognitionProfileKey: preset.id.uuidString)
        let snapshot = profile.resolveRecognition(
            global: global, customMicrophoneConfiguration: microphone, savedPresets: [preset]
        )
        try expectEqual(snapshot.voiceActivityConfiguration.endOfSpeechSilenceDuration, 1.23)
        try expectEqual(
            profile.resolveRecognition(global: global, customMicrophoneConfiguration: microphone, savedPresets: []),
            global,
            "deleted preset falls back for the next session"
        )
        try expectEqual(snapshot, saved, "existing session stays immutable after deletion")
        try expectEqual(global.tuning, .recommended, "global tuning remains unchanged")
    },
    CheckCase(name: "profile preferences preserve inherited and explicitly empty vocabulary") {
        let profiles = [
            "org.example.editor": ApplicationDictationProfile(vocabulary: ""),
            "org.example.browser": ApplicationDictationProfile(hotKeyCompletion: "copyAndOpenEditor"),
        ]
        let encoded = try JSONEncoder().encode(profiles)
        let decoded = try JSONDecoder().decode([String: ApplicationDictationProfile].self, from: encoded)
        try expectEqual(decoded, profiles)
        try expectEqual(decoded["org.example.editor"]?.vocabulary, "")
        try expectEqual(decoded["org.example.browser"]?.vocabulary, nil)
    },
]

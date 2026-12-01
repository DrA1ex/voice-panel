import Foundation
import VoicePanelCore

private struct ResolvedProfile: Equatable {
    let recognition: EffectiveRecognitionConfiguration
    let vocabulary: String
    let output: String
}

let applicationDictationProfileChecks: [CheckCase] = [
    CheckCase(name: "application profile is resolved once before preparation and survives focus changes") {
        let microphone = VoiceActivityDetector.Configuration.noiseResistant
        let global = RecognitionConfigurationResolver.resolve(
            recognitionProfile: .recommended,
            microphoneEnvironmentProfile: .custom,
            customRecognitionTuning: .recommended,
            customMicrophoneConfiguration: microphone
        )
        var tuning = RecognitionTuningValues.quality
        tuning.endOfSpeechSilenceDuration = 1.23
        let preset = SavedRecognitionPreset(name: "Editor", basedOn: .quality, tuning: tuning)
        var presets = [preset]
        var profiles = [
            "org.example.editor": ApplicationDictationProfile(
                recognitionProfileKey: preset.id.uuidString, vocabulary: "Swift", hotKeyCompletion: "copyAndOpenEditor"
            ),
            "org.example.browser": ApplicationDictationProfile(recognitionProfileKey: "lowLatency"),
        ]
        let globalProfile = ResolvedProfile(recognition: global, vocabulary: "Global", output: "copyAndClose")
        var session = ApplicationDictationSession<ResolvedProfile>()
        var resolutionCount = 0

        func resolve(_ profile: ApplicationDictationProfile) -> ResolvedProfile {
            resolutionCount += 1
            return ResolvedProfile(
                recognition: profile.resolveRecognition(
                    global: global,
                    customMicrophoneConfiguration: microphone,
                    savedPresets: presets
                ),
                vocabulary: profile.vocabulary ?? globalProfile.vocabulary,
                output: profile.hotKeyCompletion ?? globalProfile.output
            )
        }

        var foreground = "org.example.editor"
        session.begin(bundleIdentifier: foreground, profiles: profiles, resolve: resolve)
        let prepared = session.configuration ?? globalProfile
        try expectEqual(prepared.recognition.recognitionProfile, .custom)
        try expectEqual(prepared.recognition.voiceActivityConfiguration.endOfSpeechSilenceDuration, 1.23)
        try expectEqual(prepared.vocabulary, "Swift")
        try expectEqual(prepared.output, "copyAndOpenEditor")

        // While model preparation is pending, the foreground changes and
        // the saved preset and application mapping are edited or deleted.
        foreground = "org.example.browser"
        presets.removeAll()
        profiles["org.example.editor"] = profiles["org.example.browser"]
        try expectEqual(resolutionCount, 1)
        try expectEqual(session.configuration, prepared)
        let capturedOutput = session.configuration?.output ?? globalProfile.output
        session.end()
        try expectEqual(session.configuration ?? globalProfile, globalProfile)
        try expectEqual(capturedOutput, "copyAndOpenEditor")

        session.begin(bundleIdentifier: foreground, profiles: profiles, resolve: resolve)
        try expectEqual(session.configuration?.recognition.recognitionProfile, .lowLatency)
        try expectEqual(session.configuration?.output, "copyAndClose")
        try expectEqual(session.configuration?.vocabulary, "Global")
        try expectEqual(resolutionCount, 2)
        session.end()

        // Imports/monitoring do not begin an application session; an
        // unmapped app also leaves the ordinary global settings path intact.
        session.begin(bundleIdentifier: nil, profiles: profiles, resolve: resolve)
        try expectEqual(session.configuration ?? globalProfile, globalProfile)
        try expectEqual(resolutionCount, 2)
        try expectEqual(global.tuning, .recommended)
    },
    CheckCase(name: "profile and delivery share the original target through completion") {
        let original = DictationTarget(
            processID: 10, bundleIdentifier: "org.example.editor", launchDate: Date(timeIntervalSince1970: 1)
        )
        let replacement = DictationTarget(
            processID: 10, bundleIdentifier: "org.example.editor", launchDate: Date(timeIntervalSince1970: 2)
        )
        let profiles = ["org.example.editor": ApplicationDictationProfile(hotKeyCompletion: "pasteAndRestore")]
        var session = ApplicationDictationSession<ApplicationDictationProfile>()
        session.begin(bundleIdentifier: original.bundleIdentifier, profiles: profiles) { $0 }
        let completion = session.configuration?.hotKeyCompletion
        session.end()
        try expectEqual(completion, "pasteAndRestore")
        try expectEqual(session.configuration, nil)
        try expect(!original.permitsPaste(to: replacement, trusted: true), "restarted app is not original target")
        try expect(original.permitsPaste(to: original, trusted: true), "original target remains eligible")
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

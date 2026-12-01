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
    CheckCase(name: "recognition override resolves built-in and saved presets or inherits global") {
        let savedID = UUID()
        let deletedID = UUID()
        let cases: [(String?, String)] = [
            ("quality", "quality tuning"),
            (savedID.uuidString, "saved tuning"),
            (savedID.uuidString.lowercased(), "saved tuning"),
            (deletedID.uuidString, "global tuning"),
            ("custom", "global tuning"),
            ("unknown", "global tuning"),
            (nil, "global tuning"),
        ]
        for (key, expected) in cases {
            let profile = ApplicationDictationProfile(recognitionProfileKey: key)
            let resolved = profile.resolveRecognition(
                global: "global tuning",
                builtIn: { $0 == "quality" ? "quality tuning" : nil },
                saved: { $0 == savedID ? "saved tuning" : nil }
            )
            try expectEqual(resolved, expected, key ?? "nil")
        }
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

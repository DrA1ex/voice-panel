import Foundation

/// Optional overrides of existing VoicePanel preferences, keyed by macOS bundle ID.
public struct ApplicationDictationProfile: Equatable, Codable, Sendable {
    public var recognitionProfileKey: String?
    public var vocabulary: String?
    public var hotKeyCompletion: String?
    public var menuCompletion: String?

    public init(
        recognitionProfileKey: String? = nil,
        vocabulary: String? = nil,
        hotKeyCompletion: String? = nil,
        menuCompletion: String? = nil
    ) {
        self.recognitionProfileKey = recognitionProfileKey
        self.vocabulary = vocabulary
        self.hotKeyCompletion = hotKeyCompletion
        self.menuCompletion = menuCompletion
    }

    /// A row with every setting inherited must behave like an unmapped app.
    /// An explicitly empty vocabulary is still an override.
    public var hasOverrides: Bool {
        recognitionProfileKey != nil || vocabulary != nil || hotKeyCompletion != nil || menuCompletion != nil
    }

    /// Missing, invalid and deleted preset references all inherit the global
    /// configuration. Resolving a valid override never changes that configuration.
    public func resolveRecognition(
        global: EffectiveRecognitionConfiguration,
        customMicrophoneConfiguration: VoiceActivityDetector.Configuration,
        savedPresets: [SavedRecognitionPreset]
    ) -> EffectiveRecognitionConfiguration {
        guard let key = recognitionProfileKey else { return global }
        let profile: RecognitionProfileID
        let tuning: RecognitionTuningValues
        if let builtIn = RecognitionProfileID(rawValue: key), builtIn.isBuiltIn {
            profile = builtIn
            tuning = global.tuning
        } else if let id = UUID(uuidString: key), let saved = savedPresets.first(where: { $0.id == id }) {
            profile = .custom
            tuning = saved.tuning
        } else {
            return global
        }
        return RecognitionConfigurationResolver.resolve(
            recognitionProfile: profile,
            microphoneEnvironmentProfile: global.microphoneEnvironmentProfile,
            customRecognitionTuning: tuning,
            customMicrophoneConfiguration: customMicrophoneConfiguration
        )
    }
}

/// Captures a value configuration once, before asynchronous model preparation.
/// A missing or unconfigured app leaves the normal global settings path intact.
public struct ApplicationDictationSession<Configuration> {
    public private(set) var configuration: Configuration?

    public init() {}

    public mutating func begin(
        bundleIdentifier: String?,
        profiles: [String: ApplicationDictationProfile],
        resolve: (ApplicationDictationProfile) -> Configuration
    ) {
        guard let bundleIdentifier, let profile = profiles[bundleIdentifier], profile.hasOverrides else {
            configuration = nil
            return
        }
        configuration = resolve(profile)
    }

    public mutating func end() {
        configuration = nil
    }
}

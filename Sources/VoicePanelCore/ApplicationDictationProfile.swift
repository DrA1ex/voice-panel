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
        configuration = bundleIdentifier.flatMap { profiles[$0] }.map(resolve)
    }

    public mutating func end() {
        configuration = nil
    }
}

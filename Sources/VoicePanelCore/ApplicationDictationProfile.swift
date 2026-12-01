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

    /// Missing, invalid and deleted preset references all inherit the global
    /// configuration. Resolving a valid override never changes that configuration.
    public func resolveRecognition<Configuration>(
        global: @autoclosure () -> Configuration,
        builtIn: (String) -> Configuration?,
        saved: (UUID) -> Configuration?
    ) -> Configuration {
        guard let key = recognitionProfileKey else { return global() }
        if let configured = builtIn(key) { return configured }
        if let id = UUID(uuidString: key), let configured = saved(id) { return configured }
        return global()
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

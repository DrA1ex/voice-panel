import Foundation

public enum NaturalizationUnloadPolicy: String, CaseIterable, Identifiable, Sendable {
    case never
    case after15Seconds
    case after1Minute
    case after30Minutes

    public static let recommended: Self = .after1Minute

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .never: return "Never"
        case .after15Seconds: return "After 15 seconds"
        case .after1Minute: return "After 1 minute"
        case .after30Minutes: return "After 30 minutes"
        }
    }

    public var idleDuration: Duration? {
        switch self {
        case .never: return nil
        case .after15Seconds: return .seconds(15)
        case .after1Minute: return .seconds(60)
        case .after30Minutes: return .seconds(1800)
        }
    }

    public func deadline(after lastCompletion: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        idleDuration.map { lastCompletion.advanced(by: $0) }
    }
}

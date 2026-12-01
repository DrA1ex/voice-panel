import Foundation

public enum HotKeyReleaseTailPolicy {
    public static let defaultDuration: TimeInterval = 0.3
    public static let maximumDuration: TimeInterval = 2.0

    /// A bounded release decision using fresh capture-clock audio, not display
    /// metrics or a segmentation detector's longer end-of-utterance timeout.
    public struct Adaptive: Sendable {
        public static let baseDuration: TimeInterval = 0.2
        public static let maximumDuration: TimeInterval = 0.6
        public static let quietDuration: TimeInterval = 0.12
        public static let deliveryGrace: TimeInterval = 0.1
        private static let gapTolerance: TimeInterval = 0.005

        private var releasedAt: TimeInterval?
        private var receivedThrough: TimeInterval?
        private var quietSince: TimeInterval?

        public init() {}

        public var isActive: Bool { releasedAt != nil }

        public mutating func begin(at time: TimeInterval) {
            releasedAt = time
            invalidateCaptureEvidence()
        }

        public mutating func cancel() {
            releasedAt = nil
            invalidateCaptureEvidence()
        }

        /// A stopped/replaced input cannot prove that the new input is quiet.
        /// Keep the original release deadline across a device handoff.
        public mutating func invalidateCaptureEvidence() {
            receivedThrough = nil
            quietSince = nil
        }

        /// Ignore replayed, pre-release and duplicate buffers. A missing
        /// interval cannot be credited as quiet.
        public mutating func observe(
            captureRange: Range<TimeInterval>,
            isQuiet: Bool
        ) {
            guard let releasedAt, captureRange.lowerBound.isFinite,
                captureRange.upperBound.isFinite,
                captureRange.upperBound > releasedAt
            else { return }
            let start = max(releasedAt, captureRange.lowerBound)
            let end = captureRange.upperBound
            let previous = receivedThrough ?? releasedAt
            guard end > previous else { return }

            if isQuiet {
                if start > previous + Self.gapTolerance || quietSince == nil {
                    quietSince = max(start, previous)
                }
            } else {
                quietSince = nil
            }
            receivedThrough = end
        }

        public func shouldFinish(at time: TimeInterval, captureAvailable: Bool) -> Bool {
            guard let releasedAt else { return false }
            let elapsed = time - releasedAt
            guard elapsed >= Self.baseDuration - 0.000_001 else { return false }
            if !captureAvailable || elapsed >= Self.maximumDuration + Self.deliveryGrace - 0.000_001 {
                return true
            }
            guard let receivedThrough else { return false }
            let captured = receivedThrough - releasedAt
            if captured >= Self.maximumDuration - 0.000_001 {
                return elapsed >= Self.maximumDuration - 0.000_001
            }
            guard captured >= Self.baseDuration - 0.000_001, let quietSince else { return false }
            return receivedThrough - quietSince >= Self.quietDuration - 0.000_001
        }
    }

    public static func effectiveDuration(
        isEnabled: Bool,
        configuredDuration: TimeInterval
    ) -> TimeInterval {
        guard isEnabled else { return 0 }
        return min(max(0, configuredDuration), maximumDuration)
    }

    public static func scheduledDuration(
        isEnabled: Bool,
        configuredDuration: TimeInterval,
        phase: RecordingControlPhase,
        source: RecordingControlSource?
    ) -> TimeInterval {
        guard source == .hotKeyHold else { return 0 }
        switch phase {
        case .preparing, .listening:
            return effectiveDuration(
                isEnabled: isEnabled,
                configuredDuration: configuredDuration
            )
        case .idle, .finalizing:
            return 0
        }
    }
}

import Foundation

public enum AudioInputProcessingPolicy {
    /// Preserve the original session request even when the graph falls
    /// back to raw. A fallback is not a new raw-only recording session.
    public enum SessionMode: Equatable, Sendable {
        case raw
        case processed
        case rawFallback

        public init(requestsVoiceProcessing: Bool) {
            self = requestsVoiceProcessing ? .processed : .raw
        }

        public var requestsVoiceProcessing: Bool { self != .raw }
        public var prefersProcessed: Bool { self == .processed }

        public mutating func fallBackToRaw() {
            if self == .processed {
                self = .rawFallback
            }
        }
    }

    /// Raw input is the default. A failed processed start is discarded before
    /// trying the raw path; a raw failure remains a real capture error.
    public static func start<Result>(
        preferProcessed: Bool,
        processed: () throws -> Result,
        raw: () throws -> Result,
        onFallback: (Error) -> Void
    ) throws -> Result {
        if preferProcessed {
            do {
                return try processed()
            } catch {
                onFallback(error)
            }
        }
        return try raw()
    }
}

/// A processed graph may deliver PCM before its startup/device check
/// returns. Keep that opening audio in order, but never deliver it if the
/// check fails. Copies are only made during this short startup window.
public final class AudioInputStartupGate<Buffer>: @unchecked Sendable {
    private enum State {
        case pending
        case active
        case discarded
    }

    private let lock = NSLock()
    private let maximumPendingBuffers: Int
    private var state: State = .pending
    private var pending: [Buffer] = []

    public init(maximumPendingBuffers: Int = 64) {
        self.maximumPendingBuffers = max(0, maximumPendingBuffers)
    }

    public func deliver(_ buffer: Buffer, copy: (Buffer) -> Buffer?, accept: (Buffer) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .pending:
            guard pending.count < maximumPendingBuffers, let retained = copy(buffer) else {
                pending.removeAll()
                state = .discarded
                return
            }
            pending.append(retained)
        case .active:
            accept(buffer)
        case .discarded:
            break
        }
    }

    /// Serializes the initial drain with live delivery so live PCM cannot
    /// overtake any buffered opening audio.
    public func activate(accept: (Buffer) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .pending else { return false }
        for buffer in pending {
            accept(buffer)
        }
        pending.removeAll()
        state = .active
        return true
    }

    public func discard() {
        lock.lock()
        defer { lock.unlock() }
        state = .discarded
        pending.removeAll()
    }
}

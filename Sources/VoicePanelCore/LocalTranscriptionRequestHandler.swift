import Foundation

/// A single serialized owner uses this boundary after transport authentication.
/// The app supplies admission and cancellation callbacks for its existing engine;
/// no runtime, settings, clipboard, or history dependency is introduced here.
public struct LocalTranscriptionRequestHandler: Sendable {
    private var gate = LocalTranscriptionJobGate()
    private var enabled = true

    public init() {}

    public var activeRequestID: UUID? { gate.activeRequestID }

    public mutating func handle(
        _ request: LocalTranscriptionRequest,
        engineAvailable: Bool,
        now: Date = Date()
    ) -> LocalTranscriptionResponse {
        guard enabled else {
            return LocalTranscriptionResponse(status: .failed, requestID: request.requestID)
        }
        let id = request.requestID
        switch request.command {
        case .submit:
            let existing = gate.status(id: id, now: now)
            if existing.status != .notFound { return existing }
            guard let path = request.filePath,
                LocalTranscriptionInput.fileURL(path: path) != nil
            else {
                return LocalTranscriptionResponse(status: .invalidRequest, requestID: id)
            }
            return gate.admit(id: id, engineAvailable: engineAvailable, now: now)
        case .status:
            return gate.status(id: id, now: now)
        case .cancel:
            // Use cancel() to retrieve the once-only engine cancellation signal.
            return LocalTranscriptionResponse(status: .invalidRequest, requestID: id)
        }
    }

    public mutating func cancel(id: UUID, now: Date = Date()) -> LocalTranscriptionJobGate.Cancellation {
        gate.cancel(id: id, now: now)
    }

    @discardableResult
    public mutating func finish(
        id: UUID,
        outcome: LocalTranscriptionOutcome,
        now: Date = Date()
    ) -> Bool {
        let finished = gate.finish(id: id, outcome: outcome, now: now)
        if !enabled { gate.clearTerminalResults() }
        return finished
    }

    public mutating func prune(now: Date = Date()) {
        gate.prune(now: now)
    }

    /// Retire the handler. An active job remains admitted until its actual
    /// termination, but its eventual result cannot remain in memory.
    public mutating func disable(now: Date = Date()) -> UUID? {
        enabled = false
        gate.clearTerminalResults()
        guard let id = gate.activeRequestID else { return nil }
        return gate.cancel(id: id, now: now).shouldCancelEngine ? id : nil
    }
}

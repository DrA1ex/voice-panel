import Dispatch
import Foundation
import VoicePanelCore

/// The app owns this adapter. Recognition ownership remains with the existing
/// coordinator; callbacks must report termination only after its work drains.
@MainActor
final class LocalTranscriptionService {
    typealias Completion = @MainActor (LocalTranscriptionOutcome) -> Void
    typealias Start = @MainActor (UUID, URL, @escaping Completion) -> Bool

    private var handler = LocalTranscriptionRequestHandler()
    private var server: LocalTranscriptionSocketServer?
    private var expiryTask: Task<Void, Never>?
    private let canStart: @MainActor () -> Bool
    private let start: Start
    private let cancel: @MainActor (UUID) -> Void

    init(
        location: LocalTranscriptionSocketLocation = .init(),
        canStart: @escaping @MainActor () -> Bool,
        start: @escaping Start,
        cancel: @escaping @MainActor (UUID) -> Void
    ) throws {
        self.canStart = canStart
        self.start = start
        self.cancel = cancel

        server = try LocalTranscriptionSocketServer(location: location) { [weak self] request in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    self?.handle(request)
                        ?? LocalTranscriptionResponse(status: .failed, requestID: request.requestID)
                }
            }
        }
        expiryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.handler.prune()
            }
        }
    }

    /// The caller retains the retired adapter until any outstanding owner
    /// callback completes. New admission must not bypass that owner's busy gate.
    func stop() {
        server?.stop()
        server = nil
        expiryTask?.cancel()
        expiryTask = nil
        if let id = handler.disable() {
            cancel(id)
        }
    }

    private func handle(_ request: LocalTranscriptionRequest) -> LocalTranscriptionResponse {
        let id = request.requestID
        guard server != nil else {
            return LocalTranscriptionResponse(status: .failed, requestID: id)
        }
        if request.command == .cancel {
            let cancellation = handler.cancel(id: id)
            if cancellation.shouldCancelEngine {
                cancel(id)
            }
            return cancellation.response
        }
        let response = handler.handle(
            request,
            engineAvailable: request.command == .submit && canStart()
        )
        guard response.status == .accepted else { return response }
        guard let path = request.filePath,
            let url = LocalTranscriptionInput.fileURL(path: path),
            start(
                id, url,
                { [weak self] outcome in
                    self?.handler.finish(id: id, outcome: outcome)
                })
        else {
            handler.finish(id: id, outcome: .failed)
            return LocalTranscriptionResponse(status: .failed, requestID: id)
        }
        return response
    }
}

import Foundation

/// A benchmark borrows the coordinator's existing admission for its actual
/// asynchronous lifetime. Cancellation requests never release that admission.
@MainActor
final class BenchmarkOperation {
    private let acquire: @MainActor () -> UUID?
    private let release: @MainActor (UUID) -> Void
    private var admission: UUID?
    private var task: Task<Void, Never>?

    var isActive: Bool { admission != nil }

    init(
        acquire: @escaping @MainActor () -> UUID?,
        release: @escaping @MainActor (UUID) -> Void
    ) {
        self.acquire = acquire
        self.release = release
    }

    /// Synchronous reservation precedes any runner or capture mutation.
    func reserve() -> Bool {
        guard admission == nil, let id = acquire() else { return false }
        admission = id
        return true
    }

    @discardableResult
    func start(
        onDrained: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async -> Void
    ) -> Bool {
        guard task == nil, let id = admission else { return false }
        task = Task {
            await operation()
            task = nil
            admission = nil
            release(id)
            onDrained()
        }
        return true
    }

    func cancel() {
        task?.cancel()
    }
}

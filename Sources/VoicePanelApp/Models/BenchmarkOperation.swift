import Foundation

/// One actual benchmark operation. Cancellation is a request, not completion.
/// Keep the task until its async body (including native work) has returned.
@MainActor
final class BenchmarkOperation {
    private var task: Task<Void, Never>?

    var isActive: Bool { task != nil }

    @discardableResult
    func start(
        onDrained: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async -> Void
    ) -> Bool {
        guard task == nil else { return false }
        task = Task {
            await operation()
            task = nil
            onDrained()
        }
        return true
    }

    func cancel() {
        task?.cancel()
    }
}

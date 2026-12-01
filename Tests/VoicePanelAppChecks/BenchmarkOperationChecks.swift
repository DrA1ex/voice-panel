import Foundation

private enum BenchmarkOperationCheckError: Error {
    case failed(String)
}

@main
@MainActor
struct BenchmarkOperationChecks {
    static func main() async throws {
        let operation = BenchmarkOperation()
        var releaseWorker: CheckedContinuation<Void, Never>?
        var observedCancellation = false
        var drainCount = 0

        guard
            operation.start(
                onDrained: { drainCount += 1 },
                operation: {
                    // Model a native call that only acknowledges cancellation
                    // after it returns, not when cancellation is requested.
                    await withCheckedContinuation { releaseWorker = $0 }
                    observedCancellation = Task.isCancelled
                }
            )
        else { throw BenchmarkOperationCheckError.failed("Initial operation rejected") }

        defer { releaseWorker?.resume() }
        try await waitUntil { releaseWorker != nil }

        operation.cancel()
        operation.cancel()
        let remainedActive = operation.isActive
        let prematurelyDrained = drainCount != 0
        let duplicateAccepted = operation.start(onDrained: {}, operation: {})

        releaseWorker?.resume()
        releaseWorker = nil
        try await waitUntil { drainCount == 1 }
        guard remainedActive, !prematurelyDrained, !duplicateAccepted,
            observedCancellation, !operation.isActive
        else {
            throw BenchmarkOperationCheckError.failed("Cancellation released ownership before actual drain")
        }

        guard operation.start(onDrained: { drainCount += 1 }, operation: {}) else {
            throw BenchmarkOperationCheckError.failed("Operation not readmitted after drain")
        }
        try await waitUntil { drainCount == 2 }
        guard !operation.isActive else {
            throw BenchmarkOperationCheckError.failed("Completed operation remained active")
        }
        print("Benchmark operation cancellation, actual drain and readmission checks passed.")
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw BenchmarkOperationCheckError.failed("Timed out waiting for benchmark lifecycle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

import Foundation

private enum BenchmarkOperationCheckError: Error {
    case failed(String)
}

@main
@MainActor
struct BenchmarkOperationChecks {
    static func main() async throws {
        var activeAdmission: UUID? = UUID()
        var releases: [UUID] = []
        let operation = BenchmarkOperation(
            acquire: {
                guard activeAdmission == nil else { return nil }
                let id = UUID()
                activeAdmission = id
                return id
            },
            release: { id in
                if activeAdmission == id {
                    activeAdmission = nil
                    releases.append(id)
                }
            }
        )
        guard !operation.reserve(), !operation.isActive, releases.isEmpty else {
            throw BenchmarkOperationCheckError.failed("Busy coordinator admitted a benchmark")
        }
        activeAdmission = nil
        guard operation.reserve(), let initialAdmission = activeAdmission else {
            throw BenchmarkOperationCheckError.failed("Idle coordinator refused a benchmark")
        }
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
        let competingReservation = operation.reserve()
        let heldWhileCancelling = activeAdmission == initialAdmission && releases.isEmpty

        releaseWorker?.resume()
        releaseWorker = nil
        try await waitUntil { drainCount == 1 }
        guard remainedActive, !prematurelyDrained, !duplicateAccepted, !competingReservation,
            heldWhileCancelling, observedCancellation, !operation.isActive,
            activeAdmission == nil, releases == [initialAdmission]
        else {
            throw BenchmarkOperationCheckError.failed("Cancellation released ownership before actual drain")
        }

        guard operation.reserve(), let secondAdmission = activeAdmission,
            operation.start(onDrained: { drainCount += 1 }, operation: {})
        else {
            throw BenchmarkOperationCheckError.failed("Operation not readmitted after drain")
        }
        try await waitUntil { drainCount == 2 }
        guard !operation.isActive, activeAdmission == nil,
            releases == [initialAdmission, secondAdmission], secondAdmission != initialAdmission
        else {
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

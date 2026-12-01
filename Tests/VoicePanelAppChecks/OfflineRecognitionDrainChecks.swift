import Foundation
import VoicePanelCore

private final class DrainEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ value: String) {
        lock.lock()
        entries.append(value)
        lock.unlock()
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: message, code: 1) }
}

private func waitFor(
    _ semaphore: DispatchSemaphore,
    timeout: DispatchTimeInterval = .seconds(5)
) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: semaphore.wait(timeout: .now() + timeout) == .success)
        }
    }
}

private func chunk() -> AudioChunk {
    AudioChunk(samples: Array(repeating: 0.1, count: 16_000), sampleRate: 16_000, boundaryReason: .stopped)
}

@main
private enum OfflineRecognitionDrainChecks {
    typealias Inference = @Sendable ([Float]) throws -> String

    static func main() async throws {
        for make in [
            { (inference: @escaping Inference) -> RecognitionEngine in
                GigaAMRecognitionEngine(
                    model: .v3E2ERNNT, runtime: GigaAMRuntime(transcribe: inference), policy: .init()
                )
            },
            { (inference: @escaping Inference) -> RecognitionEngine in
                LocalONNXRecognitionEngine(
                    model: .parakeetTDT06BV3Int8, runtime: LocalONNXRuntime(transcribe: inference), policy: .init()
                )
            },
        ] {
            try await checkActualDrain(make)
            try await checkAdmissionBeforeReentrantFinish(make)
        }
        print("Offline engine drain checks passed (GigaAM and LocalONNX).")
    }

    private static func checkActualDrain(
        _ make: (@escaping Inference) -> RecognitionEngine
    ) async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let events = DrainEvents()
        let engine = make { _ in
            entered.signal()
            events.append("native")
            release.wait()
            throw NSError(domain: "controlled native failure", code: 1)
        }
        engine.onUpdate = { _ in events.append("update") }
        engine.onChunkOutcome = { _ in events.append("outcome") }
        engine.onFinished = { events.append("finished") }
        try await engine.start(localeIdentifier: "en")
        engine.append(chunk())
        let started = await waitFor(entered)
        try require(started, "native work did not start")
        engine.append(chunk())
        engine.finish()
        engine.cancel()
        let drain = Task {
            await engine.cancelAndDrain()
            drained.signal()
        }
        let early = await waitFor(drained, timeout: .milliseconds(150))
        try require(!early, "cancelAndDrain returned before synchronous native call ended")
        release.signal()
        let completed = await waitFor(drained)
        try require(completed, "drain did not complete after native return")
        await drain.value
        try require(events.snapshot == ["native"], "queued/retry work or stale callback escaped cancellation")
    }

    private static func checkAdmissionBeforeReentrantFinish(
        _ make: (@escaping Inference) -> RecognitionEngine
    ) async throws {
        let events = DrainEvents()
        let finished = DispatchSemaphore(value: 0)
        let engine = make { _ in
            events.append("native")
            return "recognized"
        }
        engine.onMetrics = { [weak engine] metrics in
            if metrics.processingDuration == 0 { engine?.finish() }
        }
        engine.onUpdate = { events.append($0.segment.kind == .sessionFinal ? "final" : "chunk") }
        engine.onChunkOutcome = { _ in events.append("outcome") }
        engine.onFinished = {
            events.append("finished")
            finished.signal()
        }
        try await engine.start(localeIdentifier: "en")
        engine.append(chunk())
        let completed = await waitFor(finished)
        try require(completed, "reentrant finish deadlocked")
        await engine.cancelAndDrain()
        try require(
            events.snapshot == ["native", "chunk", "outcome", "final", "finished"],
            "finish overtook admitted audio")
    }
}

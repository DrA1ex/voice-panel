import Foundation

/// Opt-in monotonic diagnostic timeline for one recording. The capture callback
/// can arrive on a different thread from the recognition and release events.
public final class RecognitionLiveBenchmark: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt: TimeInterval
    private var firstCapture: TimeInterval?
    private var release: TimeInterval?
    private var firstText: TimeInterval?
    private var preparationStart: TimeInterval?
    private var ready: TimeInterval?

    public init(startedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.startedAt = startedAt
    }

    public func capturedAudio(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        if firstCapture == nil { firstCapture = time }
    }

    public func released(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        if release == nil { release = time }
    }

    public func clearRelease() {
        lock.lock()
        defer { lock.unlock() }
        release = nil
    }

    public func publishedText(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        if firstText == nil { firstText = time }
    }

    public func preparingEngine(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        if preparationStart == nil { preparationStart = time }
    }

    public func recognizerReady(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        if ready == nil { ready = time }
    }

    /// Missing or invalidly ordered events are absent, never represented as zero.
    public func finish(
        hasText: Bool,
        at time: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [String: TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        if hasText, firstText == nil { firstText = time }
        var result: [String: TimeInterval] = [:]
        func add(_ name: String, from start: TimeInterval?, to end: TimeInterval?) {
            guard let start, let end else { return }
            let duration = end - start
            guard duration.isFinite, duration >= 0 else { return }
            result[name] = duration
        }
        add("startToCaptureSeconds", from: startedAt, to: firstCapture)
        add("timeToFirstTextSeconds", from: firstCapture, to: firstText)
        add("releaseToFinalSeconds", from: release, to: time)
        add("enginePreparationToReadySeconds", from: preparationStart, to: ready)
        add("captureToFinalSeconds", from: firstCapture, to: time)
        return result
    }
}

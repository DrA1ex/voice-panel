import Foundation

/// One bounded idle window, armed only after a normal recording stop.
public struct MicrophoneLingerPolicy: Sendable {
    public static let lingerDuration: TimeInterval = 10
    public static let prePressDuration: TimeInterval = 0.2
    // Include a little time for transferring the already-open microphone
    // after the key press. Only prePressDuration before the press is adopted.
    public static let retentionDuration: TimeInterval = 0.5

    private var startedAt: TimeInterval?
    private var deadline: TimeInterval?
    private var bufferPrePressAudio = false

    public init() {}

    /// Processed capture and its raw fallback must never retain or adopt a
    /// warm raw engine while voice processing is requested.
    public static func allowsRawLinger(
        enabled: Bool,
        requestsVoiceProcessing: Bool,
        usesVoiceProcessing: Bool = false
    ) -> Bool {
        enabled && !requestsVoiceProcessing && !usesVoiceProcessing
    }

    public mutating func begin(at time: TimeInterval, bufferPrePressAudio: Bool) {
        startedAt = time
        deadline = time + Self.lingerDuration
        self.bufferPrePressAudio = bufferPrePressAudio
    }

    public mutating func clear() {
        startedAt = nil
        deadline = nil
        bufferPrePressAudio = false
    }

    public func canReuse(at time: TimeInterval, permissionGranted: Bool, sameDevice: Bool) -> Bool {
        guard let deadline else { return false }
        return time < deadline && permissionGranted && sameDevice
    }

    public func mayBuffer(at time: TimeInterval) -> Bool {
        bufferPrePressAudio && canReuse(at: time, permissionGranted: true, sameDevice: true)
    }

    /// A delayed buffer from the preceding recording is not idle audio.
    public func containsCaptureStart(_ time: TimeInterval) -> Bool {
        guard let startedAt, let deadline else { return false }
        return time >= startedAt && time < deadline
    }

    /// Reject unverified or entirely pre-request PCM. For a straddling
    /// buffer, keep only samples whose start is at or after the cutoff.
    public static func framesAtOrAfter(
        _ time: TimeInterval,
        captureRange: Range<TimeInterval>,
        frameCount: Int
    ) -> Range<Int>? {
        let start = captureRange.lowerBound
        let end = captureRange.upperBound
        guard time.isFinite, start.isFinite, end.isFinite, end > start,
            frameCount > 0, time < end
        else { return nil }
        if time <= start { return 0..<frameCount }
        let fraction = (time - start) / (end - start)
        let first = min(frameCount, max(0, Int(ceil(fraction * Double(frameCount) - 0.000_001))))
        return first < frameCount ? first..<frameCount : nil
    }

    public func shouldClose(at time: TimeInterval, permissionGranted: Bool, inputAvailable: Bool) -> Bool {
        guard deadline != nil else { return false }
        return !canReuse(at: time, permissionGranted: permissionGranted, sameDevice: inputAvailable)
    }
}

/// A short, capture-clock-aligned ring. It never writes its payload to disk
/// or invokes any recording callback. The owner clears it on every idle exit.
public struct MicrophonePrePressBuffer<Buffer> {
    private struct Entry {
        let buffer: Buffer
        let frameCount: Int
        let captureRange: Range<TimeInterval>
    }

    public struct Slice {
        public let buffer: Buffer
        public let frames: Range<Int>
        public let prePressFrames: Int
    }

    private static var maximumBuffers: Int { 64 }
    private var entries: [Entry] = []

    public init() {}

    public mutating func clear() {
        entries.removeAll()
    }

    public mutating func append(_ buffer: Buffer, frameCount: Int, captureRange: Range<TimeInterval>) {
        let duration = captureRange.upperBound - captureRange.lowerBound
        guard frameCount > 0, captureRange.lowerBound.isFinite, captureRange.upperBound.isFinite,
            duration > 0, duration <= MicrophoneLingerPolicy.retentionDuration
        else {
            clear()
            return
        }
        if let last = entries.last, captureRange.lowerBound < last.captureRange.upperBound - 0.000_001 {
            // A discontinuous clock must not replay old or duplicate PCM.
            clear()
        }
        entries.append(Entry(buffer: buffer, frameCount: frameCount, captureRange: captureRange))
        let cutoff = captureRange.upperBound - MicrophoneLingerPolicy.retentionDuration
        while let first = entries.first,
            first.captureRange.upperBound <= cutoff || entries.count > Self.maximumBuffers
        {
            entries.removeFirst()
        }
    }

    /// Drain exactly once. The leading buffer is sliced at the frame boundary
    /// nearest the permitted cutoff (rounded up so older audio is excluded).
    public mutating func take(requestedAt time: TimeInterval, includeBeforeRequest: Bool) -> [Slice] {
        defer { clear() }
        guard time.isFinite else { return [] }
        let cutoff = time - (includeBeforeRequest ? MicrophoneLingerPolicy.prePressDuration : 0)
        return entries.compactMap { entry in
            guard
                let frames = MicrophoneLingerPolicy.framesAtOrAfter(
                    cutoff, captureRange: entry.captureRange, frameCount: entry.frameCount
                )
            else { return nil }
            let postRequestFrames = MicrophoneLingerPolicy.framesAtOrAfter(
                time, captureRange: entry.captureRange, frameCount: entry.frameCount
            )
            let request = postRequestFrames?.lowerBound ?? entry.frameCount
            return Slice(
                buffer: entry.buffer,
                frames: frames,
                prePressFrames: max(0, request - frames.lowerBound)
            )
        }
    }

}

import Foundation

/// One bounded idle window, armed only after a normal recording stop.
public struct MicrophoneLingerPolicy: Sendable {
    public static let lingerDuration: TimeInterval = 10
    public static let prePressDuration: TimeInterval = 0.2
    // Include a little time for transferring the already-open microphone
    // after the key press. Only prePressDuration before the press is adopted.
    public static let retentionDuration: TimeInterval = 0.5

    private var deadline: TimeInterval?
    private var bufferPrePressAudio = false

    public init() {}

    public mutating func begin(at time: TimeInterval, bufferPrePressAudio: Bool) {
        deadline = time + Self.lingerDuration
        self.bufferPrePressAudio = bufferPrePressAudio
    }

    public mutating func clear() {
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
            guard entry.captureRange.upperBound > cutoff else { return nil }
            let start = Self.frameIndex(at: cutoff, entry: entry)
            let request = Self.frameIndex(at: time, entry: entry)
            guard start < entry.frameCount else { return nil }
            return Slice(
                buffer: entry.buffer,
                frames: start..<entry.frameCount,
                prePressFrames: max(0, request - start)
            )
        }
    }

    private static func frameIndex(at time: TimeInterval, entry: Entry) -> Int {
        let range = entry.captureRange
        if time <= range.lowerBound { return 0 }
        if time >= range.upperBound { return entry.frameCount }
        let fraction = (time - range.lowerBound) / (range.upperBound - range.lowerBound)
        return min(entry.frameCount, max(0, Int(ceil(fraction * Double(entry.frameCount) - 0.000_001))))
    }
}

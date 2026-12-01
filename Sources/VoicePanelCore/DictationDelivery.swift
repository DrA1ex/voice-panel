import Foundation

public struct DictationTarget: Equatable, Sendable {
    public let processID: Int32
    public let bundleIdentifier: String?

    public init(processID: Int32, bundleIdentifier: String?) {
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
    }

    public func permitsPaste(to foreground: Self?, trusted: Bool) -> Bool {
        trusted && foreground == self
    }
}

/// One owner of a pending clipboard restoration. A rapid paste inherits the
/// original snapshot only while VoicePanel still owns the clipboard.
public struct ClipboardRestoreState<Snapshot> {
    private var generation: UInt64 = 0
    private var pending: (generation: UInt64, changeCount: Int, snapshot: Snapshot)?

    public init() {}

    public mutating func begin(changeCount: Int, capture: () -> Snapshot?) -> Snapshot? {
        let previous = pending
        invalidate()
        if let previous, previous.changeCount == changeCount {
            return previous.snapshot
        }
        return capture()
    }

    public mutating func invalidate() {
        generation &+= 1
        pending = nil
    }

    public mutating func record(snapshot: Snapshot, changeCount: Int) -> UInt64 {
        generation &+= 1
        pending = (generation, changeCount, snapshot)
        return generation
    }

    public mutating func take(generation: UInt64, changeCount: Int) -> Snapshot? {
        guard let pending, pending.generation == generation else { return nil }
        self.pending = nil
        guard pending.changeCount == changeCount else { return nil }
        return pending.snapshot
    }
}

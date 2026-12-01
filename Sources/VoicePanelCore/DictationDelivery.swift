import Foundation

public struct DictationTarget: Equatable, Sendable {
    public let processID: Int32
    public let bundleIdentifier: String?
    public let launchDate: Date?

    public init(processID: Int32, bundleIdentifier: String?, launchDate: Date? = nil) {
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.launchDate = launchDate
    }

    public func permitsPaste(to foreground: Self?, trusted: Bool) -> Bool {
        trusted && foreground == self
    }
}

/// A submitted paste event is not an acknowledgement from the receiving app.
public enum DictationDeliveryOutcome: Equatable, Sendable {
    case copied
    case pasteSubmitted
    case failed

    public init(copied: Bool) {
        self = copied ? .copied : .failed
    }

    /// The clipboard must still contain the submitted transcript before a
    /// paste event may be posted. Losing ownership preserves the user's copy.
    public static func afterWrite(
        ownsClipboard: Bool, targetMatches: Bool, submit: () -> Void
    ) -> Self {
        guard ownsClipboard else { return .failed }
        guard targetMatches else { return .copied }
        submit()
        return .pasteSubmitted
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

/// A bounded settling interval protects a paste from the next VoicePanel
/// clipboard write. It is not proof that the target has consumed the data.
public struct PasteSettleGate {
    public static let interval: TimeInterval = 0.1
    private var postedAt: TimeInterval?

    public init() {}

    public mutating func record(at uptime: TimeInterval) {
        postedAt = uptime
    }

    public func remaining(at uptime: TimeInterval) -> TimeInterval {
        guard let postedAt else { return 0 }
        return max(0, min(Self.interval, postedAt + Self.interval - uptime))
    }
}

/// FIFO requests share the same settle gate. Removing pending work does not
/// reset the gate: the target of an already posted paste still needs its window.
public struct PasteDeliveryQueue<Work> {
    private var gate = PasteSettleGate()
    private var pending: [Work] = []

    public init() {}

    public mutating func enqueue(_ work: Work) {
        pending.append(work)
    }

    public mutating func cancelPending() {
        pending.removeAll()
    }

    public func remaining(at uptime: TimeInterval) -> TimeInterval {
        pending.isEmpty ? 0 : gate.remaining(at: uptime)
    }

    public mutating func takeReady(at uptime: TimeInterval) -> Work? {
        guard !pending.isEmpty, gate.remaining(at: uptime) == 0 else { return nil }
        return pending.removeFirst()
    }

    public mutating func recordPaste(at uptime: TimeInterval) {
        gate.record(at: uptime)
    }
}

/// Chromium 155–156 can discard Cmd-V when racing its own pasteboard
/// notification. Until a native workaround is verified, use Copy instead.
public enum ChromiumPasteCompatibility {
    public static func requiresCopyFallback(applicationBundle: URL, fileManager: FileManager = .default) -> Bool {
        let frameworks = applicationBundle.appendingPathComponent("Contents/Frameworks")
        let bundles =
            (try? fileManager.contentsOfDirectory(
                at: frameworks, includingPropertiesForKeys: nil
            )) ?? []
        for bundle in bundles where bundle.lastPathComponent.hasSuffix("Framework.framework") {
            let versions =
                (try? fileManager.contentsOfDirectory(
                    at: bundle.appendingPathComponent("Versions"), includingPropertiesForKeys: nil
                )) ?? []
            for version in versions {
                let components = version.lastPathComponent.split(separator: ".", omittingEmptySubsequences: false)
                guard components.count == 4, components.allSatisfy({ UInt32($0) != nil }),
                    let major = UInt32(components[0])
                else { continue }
                if major == 155 || major == 156 { return true }
            }
        }
        return false
    }
}

import AppKit
import ApplicationServices
import Carbon
import VoicePanelCore

@MainActor
final class DictationDeliveryService {
    struct ClipboardRepresentation: Equatable {
        let type: NSPasteboard.PasteboardType
        let data: Data
    }

    typealias ClipboardSnapshot = [[ClipboardRepresentation]]
    private var requestedAccessibility = false
    enum Mode {
        case copy
        case paste(target: DictationTarget?, restore: Bool)
    }

    private struct PendingDelivery {
        let text: String
        let mode: Mode
        let isCurrent: @MainActor () -> Bool
        let completion: @MainActor (DictationDeliveryOutcome) -> Void
    }

    private var deliveryQueue = PasteDeliveryQueue<PendingDelivery>()
    private var drainTask: Task<Void, Never>?
    private var isDraining = false
    private var restoration = ClipboardRestoreState<ClipboardSnapshot>()
    private var restorationTask: Task<Void, Never>?

    static func foregroundTarget() -> DictationTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return nil }
        return DictationTarget(
            processID: app.processIdentifier, bundleIdentifier: app.bundleIdentifier, launchDate: app.launchDate
        )
    }

    /// Deliver immediately when possible. A later write waits asynchronously
    /// for the previous paste's settle window, preserving request order.
    func submit(
        _ text: String,
        mode: Mode,
        isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (DictationDeliveryOutcome) -> Void = { _ in }
    ) {
        deliveryQueue.enqueue(
            PendingDelivery(text: text, mode: mode, isCurrent: isCurrent, completion: completion)
        )
        drain()
    }

    func cancelPending() {
        drainTask?.cancel()
        drainTask = nil
        deliveryQueue.cancelPending()
    }

    private func drain() {
        guard !isDraining, drainTask == nil else { return }
        isDraining = true
        defer { isDraining = false }

        while true {
            // Use one clock sample for dequeue and remaining time. If the
            // deadline passes between separate samples, a request could stall.
            let now = ProcessInfo.processInfo.systemUptime
            guard let request = deliveryQueue.takeReady(at: now) else {
                scheduleDrain(after: deliveryQueue.remaining(at: now))
                return
            }
            guard request.isCurrent() else { continue }
            let outcome: DictationDeliveryOutcome
            switch request.mode {
            case .copy:
                outcome = DictationDeliveryOutcome(copied: copyNow(request.text))
            case .paste(let target, let restore):
                outcome = pasteNow(request.text, to: target, restore: restore)
            }
            if outcome == .pasteSubmitted {
                deliveryQueue.recordPaste(at: ProcessInfo.processInfo.systemUptime)
            }
            request.completion(outcome)
        }
    }

    private func scheduleDrain(after remaining: TimeInterval) {
        guard remaining > 0 else { return }
        drainTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(remaining))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.drainTask = nil
            self.drain()
        }
    }

    private func copyNow(_ text: String) -> Bool {
        restorationTask?.cancel()
        restoration.invalidate()
        return writeText(text) != nil
    }

    @discardableResult
    func requestAccessibilityIfNeeded(explicitRetry: Bool = false) -> Bool {
        let trusted = AXIsProcessTrusted()
        if !trusted, explicitRetry || !requestedAccessibility {
            requestedAccessibility = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        return trusted
    }

    /// Copy remains the fallback for an unavailable target or denied permission.
    private func pasteNow(_ text: String, to target: DictationTarget?, restore: Bool) -> DictationDeliveryOutcome {
        guard !text.isEmpty else { return .failed }
        guard let target, target == Self.foregroundTarget() else {
            return DictationDeliveryOutcome(copied: copyNow(text))
        }
        if let bundle = NSWorkspace.shared.frontmostApplication?.bundleURL,
            ChromiumPasteCompatibility.requiresCopyFallback(applicationBundle: bundle)
        {
            return DictationDeliveryOutcome(copied: copyNow(text))
        }
        let trusted = requestAccessibilityIfNeeded()
        guard target.permitsPaste(to: Self.foregroundTarget(), trusted: trusted),
            let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
            let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else {
            return DictationDeliveryOutcome(copied: copyNow(text))
        }

        let board = NSPasteboard.general
        let previousChangeCount = board.changeCount
        restorationTask?.cancel()
        let snapshot: ClipboardSnapshot?
        if restore {
            snapshot = restoration.begin(changeCount: previousChangeCount) { Self.capture(board) }
            // An unreadable or promised clipboard item cannot be safely
            // restored. Preserve it and keep the transcript reviewable.
            guard snapshot != nil else { return .failed }
        } else {
            restoration.invalidate()
            snapshot = nil
        }
        guard
            let writtenChangeCount = writeText(
                text, previous: snapshot, expectedChangeCount: previousChangeCount
            )
        else { return .failed }

        down.flags = .maskCommand
        up.flags = .maskCommand
        let ownsClipboard = Self.ownsText(text, on: board, changeCount: writtenChangeCount)
        // Check the foreground after reading the pasteboard, immediately before
        // submitting events. A changed target or revoked permission keeps Copy.
        let canPaste = target.permitsPaste(to: Self.foregroundTarget(), trusted: AXIsProcessTrusted())
        let outcome = DictationDeliveryOutcome.afterWrite(
            ownsClipboard: ownsClipboard && board.changeCount == writtenChangeCount, targetMatches: canPaste
        ) {
            down.postToPid(target.processID)
            up.postToPid(target.processID)
        }
        guard outcome == .pasteSubmitted else { return outcome }

        if let snapshot {
            let generation = restoration.record(snapshot: snapshot, changeCount: writtenChangeCount)
            restorationTask = Task { [weak self] in
                // Allow asynchronous clipboard consumers (including browsers)
                // time to read the pasteboard. Native validation is required.
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, let self else { return }
                guard let original = self.restoration.take(generation: generation, changeCount: board.changeCount)
                else { return }
                Self.restoreSnapshot(original, on: board, expectedChangeCount: writtenChangeCount, fallback: text)
            }
        }
        return outcome
    }

    private func writeText(
        _ text: String, previous: ClipboardSnapshot? = nil, expectedChangeCount: Int? = nil
    ) -> Int? {
        let board = NSPasteboard.general
        if let expectedChangeCount, board.changeCount != expectedChangeCount { return nil }
        let clearedChangeCount = board.clearContents()
        guard board.changeCount == clearedChangeCount else { return nil }
        guard board.setString(text, forType: .string) else {
            if let previous {
                Self.restoreSnapshot(previous, on: board, expectedChangeCount: clearedChangeCount, fallback: nil)
            }
            return nil
        }
        let writtenChangeCount = board.changeCount
        guard Self.ownsText(text, on: board, changeCount: writtenChangeCount) else { return nil }
        return writtenChangeCount
    }

    // Copy approval and paste ownership require the actual UTF-8 payload,
    // not Swift String's canonical-equivalence comparison.
    static func ownsText(_ text: String, on board: NSPasteboard, changeCount: Int) -> Bool {
        guard let actual = board.string(forType: .string) else { return false }
        return actual.utf8.elementsEqual(text.utf8) && board.changeCount == changeCount
    }

    static func restoreSnapshot(
        _ snapshot: ClipboardSnapshot, on board: NSPasteboard, expectedChangeCount: Int, fallback: String?
    ) {
        var items: [NSPasteboardItem] = []
        for representations in snapshot {
            let item = NSPasteboardItem()
            for representation in representations {
                guard item.setData(representation.data, forType: representation.type) else { return }
            }
            items.append(item)
        }
        guard board.changeCount == expectedChangeCount else { return }
        let clearedChangeCount = board.clearContents()
        guard board.changeCount == clearedChangeCount else { return }
        if !items.isEmpty, !board.writeObjects(items), let fallback, board.changeCount == clearedChangeCount {
            board.setString(fallback, forType: .string)
        }
    }

    // Bound the bytes retained for restoration. AppKit can still materialize
    // an individual lazy representation before its size is known.
    static func capture(_ board: NSPasteboard, maximumBytes: Int = 64 * 1024 * 1024) -> ClipboardSnapshot? {
        guard maximumBytes >= 0 else { return nil }
        let changeCount = board.changeCount
        guard let items = board.pasteboardItems else {
            return (board.types ?? []).isEmpty && board.changeCount == changeCount ? [] : nil
        }
        // Reject promises across all items before requesting any data from a
        // provider. Promised files cannot be restored by copying their bytes.
        let types = items.map { $0.types }
        guard
            types.allSatisfy({ itemTypes in
                !itemTypes.isEmpty
                    && itemTypes.allSatisfy { !$0.rawValue.hasPrefix("com.apple.pasteboard.promised-") }
            }), board.changeCount == changeCount
        else { return nil }

        var remainingBytes = maximumBytes
        var snapshot: ClipboardSnapshot = []
        for (item, itemTypes) in zip(items, types) {
            var representations: [ClipboardRepresentation] = []
            for type in itemTypes {
                guard board.changeCount == changeCount,
                    let data = item.data(forType: type),
                    data.count <= remainingBytes
                else { return nil }
                remainingBytes -= data.count
                representations.append(ClipboardRepresentation(type: type, data: data))
            }
            snapshot.append(representations)
        }
        return board.changeCount == changeCount ? snapshot : nil
    }
}

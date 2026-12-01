import AppKit
import ApplicationServices
import Carbon
import VoicePanelCore

@MainActor
final class DictationDeliveryService {
    private struct ClipboardRepresentation {
        let type: NSPasteboard.PasteboardType
        let data: Data
    }

    private typealias ClipboardSnapshot = [[ClipboardRepresentation]]
    private var requestedAccessibility = false
    private var settleGate = PasteSettleGate()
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

    @discardableResult
    func copy(_ text: String) -> Bool {
        waitForPreviousPaste()
        restorationTask?.cancel()
        restoration.invalidate()
        return writeText(text) != nil
    }

    /// Copy remains the fallback for an unavailable target or denied permission.
    func paste(_ text: String, to target: DictationTarget?, restore: Bool) -> DictationDeliveryOutcome {
        guard !text.isEmpty else { return .failed }
        waitForPreviousPaste()
        guard let target, target == Self.foregroundTarget() else {
            return DictationDeliveryOutcome(copied: copy(text))
        }
        if let bundle = NSWorkspace.shared.frontmostApplication?.bundleURL,
            ChromiumPasteCompatibility.requiresCopyFallback(applicationBundle: bundle)
        {
            return DictationDeliveryOutcome(copied: copy(text))
        }
        let trusted = AXIsProcessTrusted()
        if !trusted, !requestedAccessibility {
            requestedAccessibility = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        guard target.permitsPaste(to: Self.foregroundTarget(), trusted: trusted),
            let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
            let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else {
            return DictationDeliveryOutcome(copied: copy(text))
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
        let stillForeground = target == Self.foregroundTarget()
        let ownsClipboard = board.string(forType: .string) == text && board.changeCount == writtenChangeCount
        let outcome = DictationDeliveryOutcome.afterWrite(
            ownsClipboard: ownsClipboard, targetMatches: stillForeground
        ) {
            down.postToPid(target.processID)
            up.postToPid(target.processID)
        }
        guard outcome == .pasteSubmitted else { return outcome }
        settleGate.record(at: ProcessInfo.processInfo.systemUptime)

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

    private func waitForPreviousPaste() {
        let remaining = settleGate.remaining(at: ProcessInfo.processInfo.systemUptime)
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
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
        guard board.string(forType: .string) == text, board.changeCount == writtenChangeCount else { return nil }
        return writtenChangeCount
    }

    private static func restoreSnapshot(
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

    private static func capture(_ board: NSPasteboard) -> ClipboardSnapshot? {
        let changeCount = board.changeCount
        guard let items = board.pasteboardItems else {
            return (board.types ?? []).isEmpty && board.changeCount == changeCount ? [] : nil
        }
        var snapshot: ClipboardSnapshot = []
        for item in items {
            guard !item.types.isEmpty else { return nil }
            var representations: [ClipboardRepresentation] = []
            for type in item.types {
                // File promises depend on a live provider and cannot be
                // faithfully recreated by copying their advertised bytes.
                guard !type.rawValue.hasPrefix("com.apple.pasteboard.promised-"),
                    let data = item.data(forType: type)
                else { return nil }
                representations.append(ClipboardRepresentation(type: type, data: data))
            }
            snapshot.append(representations)
        }
        return board.changeCount == changeCount ? snapshot : nil
    }
}

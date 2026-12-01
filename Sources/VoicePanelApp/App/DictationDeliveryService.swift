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
        restorationTask?.cancel()
        restoration.invalidate()
        return writeText(text)
    }

    /// Copy remains the fallback for an unavailable target or denied permission.
    func paste(_ text: String, to target: DictationTarget?, restore: Bool) -> DictationDeliveryOutcome {
        guard !text.isEmpty else { return .failed }
        guard let target, target == Self.foregroundTarget() else {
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
        restorationTask?.cancel()
        let snapshot: ClipboardSnapshot?
        if restore {
            snapshot = restoration.begin(changeCount: board.changeCount) { Self.capture(board) }
            guard snapshot != nil else {
                return DictationDeliveryOutcome(copied: copy(text))
            }
        } else {
            restoration.invalidate()
            snapshot = nil
        }
        guard writeText(text) else { return .failed }
        let writtenChangeCount = board.changeCount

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

        if let snapshot {
            let generation = restoration.record(snapshot: snapshot, changeCount: writtenChangeCount)
            restorationTask = Task { [weak self] in
                // Allow asynchronous clipboard consumers (including browsers)
                // time to read the pasteboard. Native validation is required.
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, let self else { return }
                guard let original = self.restoration.take(generation: generation, changeCount: board.changeCount)
                else { return }
                var items: [NSPasteboardItem] = []
                for representations in original {
                    let item = NSPasteboardItem()
                    for representation in representations {
                        guard item.setData(representation.data, forType: representation.type) else { return }
                    }
                    items.append(item)
                }
                guard board.changeCount == writtenChangeCount else { return }
                let clearedChangeCount = board.clearContents()
                if !items.isEmpty, !board.writeObjects(items), board.changeCount == clearedChangeCount {
                    board.setString(text, forType: .string)
                }
            }
        }
        return outcome
    }

    private func writeText(_ text: String) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(text, forType: .string)
    }

    private static func capture(_ board: NSPasteboard) -> ClipboardSnapshot? {
        let changeCount = board.changeCount
        guard let items = board.pasteboardItems else {
            return (board.types ?? []).isEmpty && board.changeCount == changeCount ? [] : nil
        }
        var snapshot: ClipboardSnapshot = []
        for item in items {
            var representations: [ClipboardRepresentation] = []
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                representations.append(ClipboardRepresentation(type: type, data: data))
            }
            snapshot.append(representations)
        }
        return board.changeCount == changeCount ? snapshot : nil
    }
}

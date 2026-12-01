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
        return DictationTarget(processID: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
    }

    @discardableResult
    func copy(_ text: String) -> Bool {
        restorationTask?.cancel()
        restoration.invalidate()
        return writeText(text)
    }

    /// Returns true only if a paste event was submitted to the captured app.
    /// Copy remains the fallback for an unavailable target or denied permission.
    func paste(_ text: String, to target: DictationTarget?, restore: Bool) -> Bool {
        guard !text.isEmpty else { return false }
        guard let target, target == Self.foregroundTarget() else {
            copy(text)
            return false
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
            copy(text)
            return false
        }

        let board = NSPasteboard.general
        restorationTask?.cancel()
        let snapshot: ClipboardSnapshot?
        if restore {
            snapshot = restoration.begin(changeCount: board.changeCount) { Self.capture(board) }
            guard snapshot != nil else {
                copy(text)
                return false
            }
        } else {
            restoration.invalidate()
            snapshot = nil
        }
        guard writeText(text) else { return false }
        let writtenChangeCount = board.changeCount
        guard target == Self.foregroundTarget() else { return false }

        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(target.processID)
        up.postToPid(target.processID)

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
                board.clearContents()
                if !items.isEmpty, !board.writeObjects(items) {
                    _ = self.writeText(text)
                }
            }
        }
        return true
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

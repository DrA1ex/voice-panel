import Foundation
import VoicePanelCore

let dictationDeliveryChecks: [CheckCase] = [
    CheckCase(name: "clipboard restores all original representations only once") {
        var state = ClipboardRestoreState<[Data]>()
        let original = [Data("old".utf8), Data([0, 1, 255])]
        let snapshot = state.begin(changeCount: 1) { original }
        try expectEqual(snapshot, original)
        let token = state.record(snapshot: original, changeCount: 2)
        try expectEqual(state.take(generation: token, changeCount: 2), original)
        try expectEqual(state.take(generation: token, changeCount: 2), nil)
    },
    CheckCase(name: "rapid pastes preserve original and reject stale callbacks") {
        var state = ClipboardRestoreState<String>()
        let first = state.record(snapshot: "original", changeCount: 2)
        let original = state.begin(changeCount: 2) { "first paste" }
        try expectEqual(original, "original")
        let second = state.record(snapshot: original ?? "", changeCount: 3)
        try expectEqual(state.take(generation: first, changeCount: 3), nil)
        try expectEqual(state.take(generation: second, changeCount: 3), "original")
    },
    CheckCase(name: "external clipboard edits and explicit copy are never overwritten") {
        var state = ClipboardRestoreState<String>()
        let first = state.record(snapshot: "old", changeCount: 2)
        try expectEqual(state.take(generation: first, changeCount: 3), nil)
        _ = state.record(snapshot: "old", changeCount: 4)
        try expectEqual(state.begin(changeCount: 5) { "external" }, "external")
        let second = state.record(snapshot: "external", changeCount: 6)
        state.invalidate()
        try expectEqual(state.take(generation: second, changeCount: 6), nil)
    },
    CheckCase(name: "paste requires original app process and Accessibility permission") {
        let target = DictationTarget(processID: 10, bundleIdentifier: "org.example.browser")
        try expect(target.permitsPaste(to: target, trusted: true), "matching target")
        try expect(!target.permitsPaste(to: target, trusted: false), "denied permission")
        try expect(!target.permitsPaste(to: nil, trusted: true), "missing target")
        let relaunched = DictationTarget(processID: 11, bundleIdentifier: target.bundleIdentifier)
        try expect(!target.permitsPaste(to: relaunched, trusted: true), "changed process")
        let different = DictationTarget(processID: 10, bundleIdentifier: "org.example.other")
        try expect(!target.permitsPaste(to: different, trusted: true), "changed identity")
        let first = DictationTarget(
            processID: 10, bundleIdentifier: "org.example.browser", launchDate: Date(timeIntervalSince1970: 1)
        )
        let second = DictationTarget(
            processID: 10, bundleIdentifier: "org.example.browser", launchDate: Date(timeIntervalSince1970: 2)
        )
        try expect(!first.permitsPaste(to: second, trusted: true), "reused process identifier")
    },
    CheckCase(name: "rapid paste settles only for the remaining bounded interval") {
        var gate = PasteSettleGate()
        try expectEqual(gate.remaining(at: 10), 0)
        gate.record(at: 10)
        try expectApproximatelyEqual(gate.remaining(at: 10.03), 0.07, accuracy: 0.000001)
        try expectEqual(gate.remaining(at: 11), 0)
        gate.record(at: 11)
        try expectApproximatelyEqual(gate.remaining(at: 11.01), 0.09, accuracy: 0.000001)
    },
    CheckCase(name: "known Chromium clipboard race selects copy fallback by actual framework version") {
        let manager = FileManager.default
        let app = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let versions = app.appendingPathComponent("Contents/Frameworks/Browser Framework.framework/Versions")
        defer { try? manager.removeItem(at: app) }
        try manager.createDirectory(at: versions, withIntermediateDirectories: true)
        for version in ["154.0.1.2", "157.0.1.2", "155.invalid.0.1", "A"] {
            try manager.createDirectory(at: versions.appendingPathComponent(version), withIntermediateDirectories: true)
        }
        try expect(!ChromiumPasteCompatibility.requiresCopyFallback(applicationBundle: app), "unaffected version")
        for version in ["155.0.1.2", "156.0.1.2"] {
            let affected = versions.appendingPathComponent(version)
            try manager.createDirectory(at: affected, withIntermediateDirectories: true)
            try expect(ChromiumPasteCompatibility.requiresCopyFallback(applicationBundle: app), version)
            try manager.removeItem(at: affected)
        }
        try expect(!ChromiumPasteCompatibility.requiresCopyFallback(applicationBundle: app), "affected version removed")
    },
    CheckCase(name: "queued deliveries preserve order and cancellation preserves a submitted paste's settle window") {
        var queue = PasteDeliveryQueue<String>()
        queue.enqueue("first")
        try expectEqual(queue.takeReady(at: 10), "first")
        queue.recordPaste(at: 10)
        queue.enqueue("second")
        queue.enqueue("third")
        try expectEqual(queue.takeReady(at: 10.02), nil)
        try expectApproximatelyEqual(queue.remaining(at: 10.02), 0.08, accuracy: 0.000001)
        try expectEqual(queue.takeReady(at: 10.11), "second")
        queue.recordPaste(at: 10.11)
        try expectEqual(queue.takeReady(at: 10.15), nil)
        try expectEqual(queue.takeReady(at: 10.22), "third")

        queue.recordPaste(at: 11)
        queue.enqueue("cancelled")
        queue.cancelPending()
        try expectEqual(queue.remaining(at: 11.01), 0)
        queue.enqueue("next session")
        try expectEqual(queue.takeReady(at: 11.02), nil)
        try expectEqual(queue.takeReady(at: 11.11), "next session")
    },
    CheckCase(name: "clipboard ownership and target are checked before submitting paste") {
        var submissions = 0
        let lost = DictationDeliveryOutcome.afterWrite(ownsClipboard: false, targetMatches: true) {
            submissions += 1
        }
        try expectEqual(lost, .failed)
        let changed = DictationDeliveryOutcome.afterWrite(ownsClipboard: true, targetMatches: false) {
            submissions += 1
        }
        try expectEqual(changed, .copied)
        try expectEqual(submissions, 0)
        let sent = DictationDeliveryOutcome.afterWrite(ownsClipboard: true, targetMatches: true) {
            submissions += 1
        }
        try expectEqual(sent, .pasteSubmitted)
        try expectEqual(submissions, 1)
        try expectEqual(DictationDeliveryOutcome(copied: false), .failed)
        try expectEqual(DictationDeliveryOutcome(copied: true), .copied)
    },
]

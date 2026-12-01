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
    },
]

import VoicePanelCore

let hotKeyReleaseTailPolicyChecks: [CheckCase] = [
    CheckCase(name: "Hot-key release tail defaults to three hundred milliseconds") {
        try expectApproximatelyEqual(
            HotKeyReleaseTailPolicy.defaultDuration,
            0.3,
            accuracy: 0.000_001
        )
    },

    CheckCase(name: "Disabled hot-key release tail stops immediately") {
        try expectApproximatelyEqual(
            HotKeyReleaseTailPolicy.effectiveDuration(
                isEnabled: false,
                configuredDuration: 0.3
            ),
            0,
            accuracy: 0.000_001
        )
    },

    CheckCase(name: "Hot-key release tail duration is bounded") {
        try expectApproximatelyEqual(
            HotKeyReleaseTailPolicy.effectiveDuration(
                isEnabled: true,
                configuredDuration: 5
            ),
            2,
            accuracy: 0.000_001
        )
        try expectApproximatelyEqual(
            HotKeyReleaseTailPolicy.effectiveDuration(
                isEnabled: true,
                configuredDuration: -1
            ),
            0,
            accuracy: 0.000_001
        )
    },

    CheckCase(name: "Push-to-talk release tail covers preparation and listening") {
        for phase in [RecordingControlPhase.preparing, .listening] {
            try expectApproximatelyEqual(
                HotKeyReleaseTailPolicy.scheduledDuration(
                    isEnabled: true,
                    configuredDuration: 0.3,
                    phase: phase,
                    source: .hotKeyHold
                ),
                0.3,
                accuracy: 0.000_001
            )
        }
    },

    CheckCase(name: "Release tail does not delay unrelated recording controls") {
        try expectApproximatelyEqual(
            HotKeyReleaseTailPolicy.scheduledDuration(
                isEnabled: true,
                configuredDuration: 0.3,
                phase: .listening,
                source: .menu
            ),
            0,
            accuracy: 0.000_001
        )
        try expectApproximatelyEqual(
            HotKeyReleaseTailPolicy.scheduledDuration(
                isEnabled: true,
                configuredDuration: 0.3,
                phase: .finalizing,
                source: .hotKeyHold
            ),
            0,
            accuracy: 0.000_001
        )
    },

    CheckCase(name: "Adaptive tail waits for fresh quiet audio and finishes at base") {
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 10)
        tail.observe(captureRange: 9.8..<10, isQuiet: true)
        try expect(!tail.shouldFinish(at: 10.2, captureAvailable: true), "old audio is not fresh")
        tail.observe(captureRange: 10..<10.2, isQuiet: true)
        try expect(!tail.shouldFinish(at: 10.18, captureAvailable: true), "base must elapse")
        try expect(tail.shouldFinish(at: 10.2, captureAvailable: true), "200 ms versus 300 ms fixed")
    },

    CheckCase(name: "Adaptive tail protects speech and short gaps then ends after quiet") {
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 10)
        tail.observe(captureRange: 10..<10.16, isQuiet: false)
        tail.observe(captureRange: 10.16..<10.22, isQuiet: true)
        try expect(!tail.shouldFinish(at: 10.22, captureAvailable: true), "short pause is not the end")
        tail.observe(captureRange: 10.22..<10.32, isQuiet: false)
        tail.observe(captureRange: 10.32..<10.44, isQuiet: true)
        try expect(tail.shouldFinish(at: 10.44, captureAvailable: true), "speech plus 120 ms quiet")
    },

    CheckCase(name: "Adaptive tail handles delayed, duplicate and missing audio") {
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 10)
        tail.observe(captureRange: 10..<10.08, isQuiet: true)
        tail.observe(captureRange: 10..<10.08, isQuiet: true)
        tail.observe(captureRange: 10.19..<10.21, isQuiet: true)
        try expect(!tail.shouldFinish(at: 10.3, captureAvailable: true), "missing interval is not quiet")
        tail.observe(captureRange: 10.21..<10.31, isQuiet: true)
        try expect(tail.shouldFinish(at: 10.4, captureAvailable: true), "fresh delayed audio accepted")
    },

    CheckCase(name: "Adaptive tail discards quiet evidence across an input handoff") {
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 10)
        tail.observe(captureRange: 10..<10.21, isQuiet: true)
        try expect(tail.shouldFinish(at: 10.21, captureAvailable: true), "old input was quiet")
        tail.invalidateCaptureEvidence()
        try expect(tail.isActive, "handoff must preserve the release deadline")
        try expect(!tail.shouldFinish(at: 10.22, captureAvailable: true), "old quiet cannot stop new input")
        tail.observe(captureRange: 10.22..<10.30, isQuiet: true)
        try expect(!tail.shouldFinish(at: 10.30, captureAvailable: true), "new input needs fresh quiet")
        tail.observe(captureRange: 10.30..<10.34, isQuiet: true)
        try expect(tail.shouldFinish(at: 10.34, captureAvailable: true), "new quiet is sufficient")

        tail.begin(at: 20)
        tail.observe(captureRange: 20..<20.5, isQuiet: false)
        tail.invalidateCaptureEvidence()
        try expect(tail.shouldFinish(at: 20.7, captureAvailable: true), "handoff cannot extend deadline")
    },

    CheckCase(name: "Adaptive tail has a hard deadline even when buffers stop arriving") {
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 10)
        tail.observe(captureRange: 10..<10.6, isQuiet: false)
        try expect(!tail.shouldFinish(at: 10.58, captureAvailable: true), "not before cap")
        try expect(tail.shouldFinish(at: 10.6, captureAvailable: true), "continuous speech cap")
        tail.begin(at: 20)
        try expect(!tail.shouldFinish(at: 20.6, captureAvailable: true), "allow delayed delivery")
        try expect(tail.shouldFinish(at: 20.7, captureAvailable: true), "hard wall-clock bound")
    },

    CheckCase(name: "Adaptive tail cancels on re-press and stops on unavailable capture") {
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 10)
        tail.observe(captureRange: 10..<10.2, isQuiet: true)
        tail.cancel()
        try expect(!tail.isActive, "reset invalidates the release")
        try expect(!tail.shouldFinish(at: 11, captureAvailable: false), "cancelled release cannot stop")
        tail.begin(at: 12)
        try expect(!tail.shouldFinish(at: 12.1, captureAvailable: false), "allow preparation to start")
        try expect(tail.shouldFinish(at: 12.2, captureAvailable: false), "device unavailable")
    },
]

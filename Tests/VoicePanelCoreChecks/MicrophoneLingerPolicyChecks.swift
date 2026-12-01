import VoicePanelCore

let microphoneLingerPolicyChecks: [CheckCase] = [
    CheckCase(name: "No idle retention or buffering before explicit linger") {
        let policy = MicrophoneLingerPolicy()
        try expect(!policy.canReuse(at: 10, permissionGranted: true, sameDevice: true), "inactive")
        try expect(!policy.mayBuffer(at: 10), "no idle audio")
        try expect(!policy.shouldClose(at: 10, permissionGranted: true, inputAvailable: true), "nothing open")
    },

    CheckCase(name: "Linger expires at ten seconds without extending on idle activity") {
        var policy = MicrophoneLingerPolicy()
        policy.begin(at: 10, bufferPrePressAudio: false)
        try expect(policy.canReuse(at: 19.99, permissionGranted: true, sameDevice: true), "still open")
        try expect(!policy.mayBuffer(at: 19.99), "linger alone must discard PCM")
        try expect(policy.shouldClose(at: 20, permissionGranted: true, inputAvailable: true), "expired")
        try expect(!policy.canReuse(at: 20, permissionGranted: true, sameDevice: true), "cannot reuse")
    },

    CheckCase(name: "Device loss or denied permission prevents reuse and closes idle capture") {
        var policy = MicrophoneLingerPolicy()
        policy.begin(at: 10, bufferPrePressAudio: true)
        try expect(policy.mayBuffer(at: 11), "separate opt-in enables the ring")
        try expect(!policy.canReuse(at: 11, permissionGranted: false, sameDevice: true), "permission")
        try expect(!policy.canReuse(at: 11, permissionGranted: true, sameDevice: false), "device mismatch")
        try expect(policy.shouldClose(at: 11, permissionGranted: false, inputAvailable: true), "permission lost")
        try expect(policy.shouldClose(at: 11, permissionGranted: true, inputAvailable: false), "input lost")
        policy.clear()
        try expect(!policy.mayBuffer(at: 11), "disable, sleep or cancellation clears the opt-in")
        try expect(!policy.canReuse(at: 11, permissionGranted: true, sameDevice: true), "old window cleared")
    },

    CheckCase(name: "A new completed recording arms a fresh bounded window") {
        var policy = MicrophoneLingerPolicy()
        policy.begin(at: 10, bufferPrePressAudio: true)
        policy.clear()
        policy.begin(at: 30, bufferPrePressAudio: false)
        try expect(policy.canReuse(at: 39.9, permissionGranted: true, sameDevice: true), "fresh deadline")
        try expect(!policy.mayBuffer(at: 39.9), "new opt-in snapshot")
        try expect(policy.shouldClose(at: 40, permissionGranted: true, inputAvailable: true), "fresh expiry")
    },

    CheckCase(name: "Delayed audio from a previous recording cannot enter the idle ring") {
        var policy = MicrophoneLingerPolicy()
        policy.begin(at: 10, bufferPrePressAudio: true)
        try expect(!policy.containsCaptureStart(9.999), "old recording")
        try expect(policy.containsCaptureStart(10), "idle starts at the stop boundary")
        try expect(!policy.containsCaptureStart(20), "expired window")
        policy.clear()
        try expect(!policy.containsCaptureStart(10.1), "no old window after clear")
    },

    CheckCase(name: "Late live buffers cannot send pre-press PCM to recording callbacks") {
        try expectEqual(
            MicrophoneLingerPolicy.framesAtOrAfter(10, captureRange: 9.8..<9.9, frameCount: 100),
            nil
        )
        try expectEqual(
            MicrophoneLingerPolicy.framesAtOrAfter(10, captureRange: 9.95..<10.05, frameCount: 100),
            50..<100
        )
        try expectEqual(
            MicrophoneLingerPolicy.framesAtOrAfter(10, captureRange: 10.1..<10.2, frameCount: 100),
            0..<100
        )
        try expectEqual(
            MicrophoneLingerPolicy.framesAtOrAfter(.nan, captureRange: 10.1..<10.2, frameCount: 100),
            nil
        )
    },

    CheckCase(name: "Pre-press ring slices leading PCM at exactly the allowed cutoff") {
        var ring = MicrophonePrePressBuffer<String>()
        ring.append("old", frameCount: 100, captureRange: 9.5..<9.6)
        ring.append("leading", frameCount: 100, captureRange: 9.75..<9.85)
        ring.append("before", frameCount: 100, captureRange: 9.9..<10.0)
        ring.append("after", frameCount: 100, captureRange: 10.0..<10.1)
        let slices = ring.take(requestedAt: 10, includeBeforeRequest: true)
        try expectEqual(slices.map { $0.buffer }, ["leading", "before", "after"])
        try expectEqual(slices.map { $0.frames }, [50..<100, 0..<100, 0..<100])
        try expectEqual(slices.map { $0.prePressFrames }, [50, 100, 0])
        try expect(ring.take(requestedAt: 10, includeBeforeRequest: true).isEmpty, "drain once")
    },

    CheckCase(name: "Menu capture excludes pre-press samples even with buffering enabled") {
        var ring = MicrophonePrePressBuffer<String>()
        ring.append("straddling", frameCount: 100, captureRange: 9.95..<10.05)
        let slices = ring.take(requestedAt: 10, includeBeforeRequest: false)
        try expectEqual(slices.map { $0.frames }, [50..<100])
        try expectEqual(slices.map { $0.prePressFrames }, [0])
    },

    CheckCase(name: "Ring is bounded by recent time and a hard buffer count") {
        var ring = MicrophonePrePressBuffer<Int>()
        for index in 0..<200 {
            let start = Double(index) / 1_000
            ring.append(index, frameCount: 10, captureRange: start..<(start + 0.001))
        }
        let slices = ring.take(requestedAt: 0.2, includeBeforeRequest: true)
        try expectEqual(slices.count, 64)
        try expectEqual(slices.first?.buffer, 136)
        ring.append(1, frameCount: 100, captureRange: 1.0..<1.1)
        ring.append(2, frameCount: 100, captureRange: 2.0..<2.1)
        let recent = ring.take(requestedAt: 2.1, includeBeforeRequest: true)
        try expectEqual(recent.map { $0.buffer }, [2])
    },

    CheckCase(name: "Clock discontinuity and cancellation discard the old idle ring") {
        var ring = MicrophonePrePressBuffer<Int>()
        ring.append(1, frameCount: 100, captureRange: 9.8..<9.9)
        ring.append(2, frameCount: 100, captureRange: 9.7..<9.8)
        let slices = ring.take(requestedAt: 9.85, includeBeforeRequest: true)
        try expectEqual(slices.map { $0.buffer }, [2])
        ring.append(3, frameCount: 100, captureRange: 9.8..<9.9)
        ring.clear()
        try expect(ring.take(requestedAt: 10, includeBeforeRequest: true).isEmpty, "no old PCM after clear")
    },
]

import VoicePanelCore

private enum CombinedInputFailure: Error {
    case processed
}

let microphoneLingerPolicyChecks: [CheckCase] = [
    CheckCase(name: "Voice processing and its raw fallback cannot reuse or retain a lingering microphone") {
        for enabled in [false, true] {
            for requested in [false, true] {
                for active in [false, true] {
                    try expectEqual(
                        MicrophoneLingerPolicy.allowsRawLinger(
                            enabled: enabled, requestsVoiceProcessing: requested, usesVoiceProcessing: active
                        ),
                        enabled && !requested && !active
                    )
                }
            }
        }
        var attempts: [String] = []
        let actual: String = try AudioInputProcessingPolicy.start(
            preferProcessed: true,
            processed: {
                attempts.append("processed")
                throw CombinedInputFailure.processed
            },
            raw: {
                attempts.append("raw")
                return "raw"
            },
            onFallback: { _ in attempts.append("fallback") }
        )
        try expectEqual(actual, "raw")
        try expectEqual(attempts, ["processed", "fallback", "raw"])
        try expect(
            !MicrophoneLingerPolicy.allowsRawLinger(enabled: true, requestsVoiceProcessing: true),
            "raw fallback must not bypass the next requested processed start"
        )
    },

    CheckCase(name: "Processed fallback retains original session identity until a new recording") {
        var mode = AudioInputProcessingPolicy.SessionMode(requestsVoiceProcessing: true)
        var attempts: [String] = []
        let actual: String = try AudioInputProcessingPolicy.start(
            preferProcessed: mode.prefersProcessed,
            processed: {
                attempts.append("processed")
                throw CombinedInputFailure.processed
            },
            raw: {
                attempts.append("raw")
                return "raw"
            },
            onFallback: { _ in mode.fallBackToRaw() }
        )
        try expectEqual(actual, "raw")
        try expectEqual(mode, .rawFallback)
        try expect(mode.requestsVoiceProcessing, "fallback must preserve the original request")
        try expect(!mode.prefersProcessed, "do not retry the failed processed graph")
        try expect(
            !MicrophoneLingerPolicy.allowsRawLinger(
                enabled: true, requestsVoiceProcessing: mode.requestsVoiceProcessing, usesVoiceProcessing: false
            ),
            "the capture owner must reject retention even if the current preference changed"
        )
        let reconnected: String = try AudioInputProcessingPolicy.start(
            preferProcessed: mode.prefersProcessed,
            processed: {
                attempts.append("processed")
                return "processed"
            },
            raw: {
                attempts.append("raw")
                return "raw"
            },
            onFallback: { _ in mode.fallBackToRaw() }
        )
        try expectEqual(reconnected, "raw")
        try expectEqual(attempts, ["processed", "raw", "raw"])
        mode = .init(requestsVoiceProcessing: false)
        try expect(
            MicrophoneLingerPolicy.allowsRawLinger(
                enabled: true, requestsVoiceProcessing: mode.requestsVoiceProcessing),
            "a genuinely new raw session may retain the microphone"
        )
    },

    CheckCase(name: "Only fresh post-release PCM from the new session can finish its adaptive tail") {
        var ring = MicrophonePrePressBuffer<Int>()
        ring.append(1, frameCount: 100, captureRange: 9.8..<9.9)
        ring.append(2, frameCount: 100, captureRange: 9.9..<10.0)
        let adopted = ring.take(requestedAt: 10, includeBeforeRequest: true)
        try expectEqual(adopted.map { $0.prePressFrames }, [100, 100])
        var tail = HotKeyReleaseTailPolicy.Adaptive()
        tail.begin(at: 11)
        tail.observe(captureRange: 9.8..<10, isQuiet: true)
        try expect(!tail.shouldFinish(at: 11.2, captureAvailable: true), "idle audio cannot finish a tail")

        let gate = AudioInputStartupGate<Range<Double>>()
        gate.deliver(
            11..<11.2, copy: { $0 },
            accept: { tail.observe(captureRange: $0, isQuiet: true) }
        )
        try expect(!tail.shouldFinish(at: 11.2, captureAvailable: true), "unverified startup cannot finish a tail")
        gate.discard()
        try expect(!gate.activate(accept: { tail.observe(captureRange: $0, isQuiet: true) }), "failed input")
        try expect(!tail.shouldFinish(at: 11.2, captureAvailable: true), "discarded startup is not evidence")

        tail.observe(captureRange: 11.2..<11.34, isQuiet: true)
        try expect(tail.shouldFinish(at: 11.34, captureAvailable: true), "fresh quiet from raw fallback")
        tail.invalidateCaptureEvidence()
        try expect(!tail.shouldFinish(at: 11.35, captureAvailable: true), "device handoff invalidates old quiet")
        tail.cancel()
        try expect(!tail.shouldFinish(at: 12, captureAvailable: false), "cancelled session cannot stop the next")
    },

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

    CheckCase(name: "Warm ring preserves exact sample identity across request and buffer boundaries") {
        for rate in [16_000, 44_100, 48_000] {
            for chunkSize in [512, 1_024] {
                for offset in [0.0, 0.25, 0.5, 0.99] {
                    for includeBeforeRequest in [false, true] {
                        var ring = MicrophonePrePressBuffer<[Int]>()
                        let end = rate * 2 / 5
                        let pressFrame = rate * 3 / 10 + 3
                        for start in stride(from: 0, to: end, by: chunkSize) {
                            let stop = min(start + chunkSize, end)
                            ring.append(
                                Array(start..<stop), frameCount: stop - start,
                                captureRange: (Double(start) / Double(rate))..<(Double(stop) / Double(rate))
                            )
                        }
                        let request = (Double(pressFrame) + offset) / Double(rate)
                        let firstLive = pressFrame + (offset > 0 ? 1 : 0)
                        let prefix = includeBeforeRequest ? rate / 5 : 0
                        let slices = ring.take(requestedAt: request, includeBeforeRequest: includeBeforeRequest)
                        let actual = slices.flatMap { Array($0.buffer[$0.frames]) }
                        let live = slices.flatMap {
                            Array($0.buffer[($0.frames.lowerBound + $0.prePressFrames)..<$0.frames.upperBound])
                        }
                        try expectEqual(actual, Array((firstLive - prefix)..<end))
                        try expectEqual(live, Array(firstLive..<end))
                        try expectEqual(slices.reduce(0) { $0 + $1.prePressFrames }, prefix)
                        try expect(ring.take(requestedAt: request, includeBeforeRequest: true).isEmpty, "drain once")
                    }
                }
            }
        }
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

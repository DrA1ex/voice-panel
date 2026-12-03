import VoicePanelCore

private enum InputStartFailure: Error, Equatable {
    case processed
    case raw
}

let audioInputProcessingPolicyChecks: [CheckCase] = [
    CheckCase(name: "Bluetooth playback bypasses duplex graph and failed routes are remembered") {
        var memory = AudioInputProcessingPolicy.FailureMemory()
        let bluetooth = AudioInputProcessingPolicy.Route(input: 2, output: 4, bluetoothOutput: true)
        let builtIn = AudioInputProcessingPolicy.Route(input: 2, output: 3, bluetoothOutput: false)
        try expect(memory.blockReason(for: bluetooth) != nil, "Do not open a duplex graph for Bluetooth playback")
        try expectEqual(memory.blockReason(for: builtIn), nil)
        memory.rememberFailure(on: builtIn)
        try expect(memory.blockReason(for: builtIn) != nil, "Do not repeatedly open a failed route")
        let next = AudioInputProcessingPolicy.Route(input: 5, output: 3, bluetoothOutput: false)
        try expectEqual(memory.blockReason(for: next), nil)
        try expectEqual(memory.blockReason(for: builtIn), nil)
        memory.rememberFailure(on: builtIn)
        memory.reset()
        try expectEqual(memory.blockReason(for: builtIn), nil)
    },
    CheckCase(name: "Raw microphone remains the default and never starts the processed graph") {
        var attempts: [String] = []
        let result = try AudioInputProcessingPolicy.start(
            preferProcessed: false,
            processed: {
                attempts.append("processed")
                return "processed"
            },
            raw: {
                attempts.append("raw")
                return "raw"
            },
            onFallback: { _ in attempts.append("fallback") }
        )
        try expectEqual(result, "raw")
        try expectEqual(attempts, ["raw"])
    },

    CheckCase(name: "Successful processed input does not open a second raw microphone") {
        var attempts: [String] = []
        let result = try AudioInputProcessingPolicy.start(
            preferProcessed: true,
            processed: {
                attempts.append("processed")
                return "processed"
            },
            raw: {
                attempts.append("raw")
                return "raw"
            },
            onFallback: { _ in attempts.append("fallback") }
        )
        try expectEqual(result, "processed")
        try expectEqual(attempts, ["processed"])
    },

    CheckCase(name: "Processed input refusal returns the raw input when it succeeds") {
        var attempts: [String] = []
        let result: String = try AudioInputProcessingPolicy.start(
            preferProcessed: true,
            processed: {
                attempts.append("processed")
                throw InputStartFailure.processed
            },
            raw: {
                attempts.append("raw")
                return "raw"
            },
            onFallback: { _ in attempts.append("fallback") }
        )
        try expectEqual(result, "raw")
        try expectEqual(attempts, ["processed", "fallback", "raw"])
    },

    CheckCase(name: "Processed input refusal falls back exactly once and raw failure propagates") {
        var attempts: [String] = []
        do {
            let _: Int = try AudioInputProcessingPolicy.start(
                preferProcessed: true,
                processed: {
                    attempts.append("processed")
                    throw InputStartFailure.processed
                },
                raw: {
                    attempts.append("raw")
                    throw InputStartFailure.raw
                },
                onFallback: { _ in attempts.append("fallback") }
            )
            throw CheckFailure(description: "raw failure was swallowed")
        } catch let error as InputStartFailure {
            try expectEqual(error, .raw)
        }
        try expectEqual(attempts, ["processed", "fallback", "raw"])
    },

    CheckCase(name: "Startup audio is held until the device is verified and drained in order") {
        let gate = AudioInputStartupGate<Int>()
        var accepted: [Int] = []
        gate.deliver(1, copy: { $0 }, accept: { accepted.append($0) })
        gate.deliver(2, copy: { $0 }, accept: { accepted.append($0) })
        try expectEqual(accepted, [])
        try expect(gate.activate(accept: { accepted.append($0) }), "startup should succeed")
        gate.deliver(3, copy: { _ in nil }, accept: { accepted.append($0) })
        try expectEqual(accepted, [1, 2, 3])
    },

    CheckCase(name: "Failed or overflowing startup never delivers unverified audio") {
        for overflow in [false, true] {
            let gate = AudioInputStartupGate<Int>(maximumPendingBuffers: 1)
            var accepted: [Int] = []
            gate.deliver(1, copy: { $0 }, accept: { accepted.append($0) })
            if overflow {
                gate.deliver(2, copy: { $0 }, accept: { accepted.append($0) })
            } else {
                gate.discard()
            }
            try expect(!gate.activate(accept: { accepted.append($0) }), "failed gate cannot activate")
            gate.deliver(3, copy: { $0 }, accept: { accepted.append($0) })
            try expectEqual(accepted, [])
        }
    },

    CheckCase(name: "A failed startup PCM copy rejects the entire processed attempt") {
        let gate = AudioInputStartupGate<Int>()
        var accepted: [Int] = []
        gate.deliver(1, copy: { $0 }, accept: { accepted.append($0) })
        gate.deliver(2, copy: { _ in nil }, accept: { accepted.append($0) })
        try expect(!gate.activate(accept: { accepted.append($0) }), "copy failure must not clip opening audio")
        try expectEqual(accepted, [])
    },
]

import Foundation

@main
struct ReadinessTrialChecks {
    enum Failure: Error { case probe }

    @MainActor
    static func main() async throws {
        let speech: [Float] = [0.1, -0.2, 0.3]
        for duration in [0, 1, 8] {
            var events: [String] = []
            var clock = 0.0
            let result = try await ReadinessTrial.run(
                speech: speech, probeDuration: duration,
                load: {
                    events.append("load")
                    clock += 2
                    return 42
                },
                infer: { runtime, samples in
                    precondition(runtime == 42)
                    if samples == speech {
                        events.append("speech")
                        clock += 0.5
                        return "Привет world"
                    }
                    precondition(samples.count == 16_000 * duration && samples.allSatisfy { $0 == 0 })
                    events.append("probe")
                    clock += 3
                    return "not speech"
                }, now: { clock },
                idle: {
                    events.append("idle")
                    clock += 5
                })
            let expected =
                ["load"] + (duration > 0 ? ["probe"] : []) + ["idle", "speech", "speech", "speech"]
            precondition(events == expected)
            precondition(result.loadSeconds == 2)
            precondition(result.probeSeconds == (duration > 0 ? 3 : nil))
            precondition(result.probeProducedText == (duration > 0 ? true : nil))
            precondition(
                result.passes == Array(repeating: .init(seconds: 0.5, text: "Привет world"), count: 3))
        }
        do {
            _ = try await ReadinessTrial.run(
                speech: speech, probeDuration: 9,
                load: { () -> Int in fatalError("must not load") },
                infer: { _, _ in fatalError("must not infer") }, idle: {})
            fatalError("invalid duration accepted")
        } catch ReadinessTrial.TrialError.invalidProbeDuration {}
        do {
            _ = try await ReadinessTrial.run(
                speech: speech, probeDuration: 1,
                load: { 42 }, infer: { _, _ in throw Failure.probe },
                idle: { fatalError("must not run idle after failure") })
            fatalError("probe failure ignored")
        } catch Failure.probe {}
        let cancelled = Task { @MainActor in
            try await ReadinessTrial.run(
                speech: speech, probeDuration: 1,
                load: { 42 }, infer: { _, _ in fatalError("must not infer") }, idle: {})
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            fatalError("cancel ignored")
        } catch is CancellationError {}
        print("Readiness trial checks passed (cold, 1s, 8s, invalid, failure, cancellation).")
    }
}

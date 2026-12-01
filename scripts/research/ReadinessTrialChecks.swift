import Foundation

@main
struct ReadinessTrialChecks {
    enum Failure: Error { case probe }
    final class Runtime {}

    @MainActor
    static func main() async throws {
        let speech: [Float] = [0.1, -0.2, 0.3]
        for duration in [0, 1, 2, 8] {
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
        // Cancel from inside each stage, including a native operation that returns
        // normally after its cancellation signal was sent.
        for stage in ["load", "probe", "idle", "speech"] {
            let task = Task { @MainActor in
                var events: [String] = []
                func record(_ event: String) {
                    events.append(event)
                    if event == stage { withUnsafeCurrentTask { $0?.cancel() } }
                }
                do {
                    _ = try await ReadinessTrial.run(
                        speech: speech, probeDuration: 1,
                        load: {
                            record("load")
                            return Runtime()
                        },
                        infer: { _, samples in
                            record(samples == speech ? "speech" : "probe")
                            return ""
                        }, idle: { record("idle") })
                    fatalError("cancellation ignored")
                } catch is CancellationError {
                    let all = ["load", "probe", "idle", "speech"]
                    precondition(events == Array(all.prefix(through: all.firstIndex(of: stage)!)))
                }
            }
            try await task.value
        }
        // A report must not keep native runtime ownership across model switches.
        weak var previous: Runtime?
        for _ in 0..<3 {
            let result = try await ReadinessTrial.run(
                speech: speech, probeDuration: 1,
                load: {
                    precondition(previous == nil)
                    let runtime = Runtime()
                    previous = runtime
                    return runtime
                },
                infer: { runtime, samples in
                    precondition(previous === runtime)
                    return samples == speech ? "speech" : "   "
                }, idle: { precondition(previous != nil) })
            precondition(previous == nil)
            precondition(result.probeProducedText == false)
        }
        print("Readiness trial checks passed (baseline, probes, failure, cancellation, model lifetime).")
    }
}

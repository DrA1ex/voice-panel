import Foundation

struct ReadinessTrial {
    static let supportedProbeDurations = [0, 1, 2, 8]

    struct Pass: Codable, Equatable {
        let seconds: Double
        let text: String
    }

    struct Result: Codable, Equatable {
        let loadSeconds: Double
        let probeSeconds: Double?
        let probeProducedText: Bool?
        let passes: [Pass]
    }

    enum TrialError: Error {
        case invalidProbeDuration
    }

    // The returned result owns no runtime. One trial finishes before another loads.
    @MainActor
    static func run<Runtime>(
        speech: [Float],
        probeDuration: Int,
        load: @MainActor () async throws -> Runtime,
        infer: @MainActor (Runtime, [Float]) async throws -> String,
        now: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime },
        idle: @MainActor () async throws -> Void
    ) async throws -> Result {
        guard supportedProbeDurations.contains(probeDuration) else { throw TrialError.invalidProbeDuration }
        try Task.checkCancellation()
        let loadStart = now()
        let runtime = try await load()
        let loadSeconds = now() - loadStart
        try Task.checkCancellation()

        var probeSeconds: Double?
        var probeProducedText: Bool?
        if probeDuration > 0 {
            let silence = [Float](repeating: 0, count: 16_000 * probeDuration)
            let start = now()
            let text = try await infer(runtime, silence)
            probeSeconds = now() - start
            probeProducedText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        try Task.checkCancellation()
        try await idle()
        var passes: [Pass] = []
        for _ in 0..<3 {
            try Task.checkCancellation()
            let start = now()
            let text = try await infer(runtime, speech)
            try Task.checkCancellation()
            passes.append(Pass(seconds: now() - start, text: text))
        }
        return Result(
            loadSeconds: loadSeconds, probeSeconds: probeSeconds,
            probeProducedText: probeProducedText, passes: passes)
    }
}

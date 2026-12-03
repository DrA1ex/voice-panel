import Foundation
import VoicePanelCore

/// Owns the child on a serial executor, separate from UI and recognition.
private actor NaturalizationRuntimeSession {
    private var process: NaturalizationHelperProcess?
    private var generation: UUID?

    func run(
        prompt: String, helperPath: String, modelPath: String, generation requestedGeneration: UUID
    ) -> CustomOutputTransformation.Execution {
        guard !Task.isCancelled else { return .cancelled }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(TextNaturalization.timeoutMilliseconds))
        if generation != requestedGeneration {
            close()
            generation = requestedGeneration
        }
        do {
            if process == nil {
                process = try NaturalizationHelperProcess(executablePath: helperPath, arguments: [modelPath])
            }
            guard let process else { return .failed }
            let result = process.request(prompt, deadline: deadline) { Task.isCancelled }
            if case .success = result { return result }
            close()
            return result
        } catch {
            close()
            return .failed
        }
    }

    func close(generation expectedGeneration: UUID) {
        guard generation == expectedGeneration else { return }
        close()
    }

    private func close() {
        process?.unload()
        process = nil
        generation = nil
    }
}

/// Keeps one selected model resident between dictations. Each generation
/// uses a fresh llama context inside the private, bundled helper.
@MainActor
final class LocalTextNaturalizer {
    private let runtime = NaturalizationRuntimeSession()
    private var generation = UUID()
    private var worker: Task<CustomOutputTransformation.Execution, Never>?
    private var idleTask: Task<Void, Never>?
    private var lastCompletion: ContinuousClock.Instant?
    private var policy: NaturalizationUnloadPolicy = .recommended

    func setUnloadPolicy(_ policy: NaturalizationUnloadPolicy) {
        self.policy = policy
        scheduleIdleUnload()
    }

    func unload() {
        idleTask?.cancel()
        idleTask = nil
        lastCompletion = nil
        worker?.cancel()
        worker = nil
        let previous = generation
        generation = UUID()
        let runtime = runtime
        Task { await runtime.close(generation: previous) }
    }

    func run(
        original: String, configuration: TextNaturalization.Configuration
    ) async -> TextNaturalization.Result {
        func fallback(_ outcome: TextNaturalization.Outcome) -> TextNaturalization.Result {
            TextNaturalization.Result(text: original, outcome: outcome)
        }
        guard !Task.isCancelled else { return fallback(.cancelled) }
        guard let prompt = TextNaturalization.prompt(original: original, configuration: configuration)
        else { return fallback(.skipped) }
        let model = configuration.model
        guard worker == nil, NaturalizationModelManager.isInstalled(model),
            let helper = Bundle.main.url(forAuxiliaryExecutable: "voicepanel-naturalizer"),
            FileManager.default.isExecutableFile(atPath: helper.path)
        else { return fallback(.unavailable) }

        idleTask?.cancel()
        idleTask = nil
        lastCompletion = nil
        let current = generation
        let modelPath = NaturalizationModelManager.modelURL(model).path
        let runtime = runtime
        let task = Task {
            await runtime.run(
                prompt: prompt, helperPath: helper.path, modelPath: modelPath, generation: current
            )
        }
        worker = task
        let execution = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard generation == current else { return fallback(.cancelled) }
        worker = nil
        guard !Task.isCancelled, !task.isCancelled else {
            unload()
            return fallback(.cancelled)
        }
        switch execution {
        case .cancelled: return fallback(.cancelled)
        case .timedOut: return fallback(.timedOut)
        case .failed: return fallback(.unavailable)
        case .success(let data):
            lastCompletion = .now
            scheduleIdleUnload()
            return TextNaturalization.evaluate(original: original, configuration: configuration, response: data)
        }
    }

    private func scheduleIdleUnload() {
        idleTask?.cancel()
        idleTask = nil
        guard worker == nil, let lastCompletion, let deadline = policy.deadline(after: lastCompletion)
        else { return }
        if deadline <= .now {
            unload()
            return
        }
        idleTask = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.unload()
        }
    }
}

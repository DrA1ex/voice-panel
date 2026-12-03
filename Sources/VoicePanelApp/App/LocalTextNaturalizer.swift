import Foundation
import VoicePanelCore

/// The signed bundled helper uses statically linked llama.cpp, not a local server.
enum LocalTextNaturalizer {
    static func run(
        original: String, configuration: TextNaturalization.Configuration
    ) async -> TextNaturalization.Result {
        func fallback(_ outcome: TextNaturalization.Outcome) -> TextNaturalization.Result {
            TextNaturalization.Result(text: original, outcome: outcome)
        }
        guard !Task.isCancelled else { return fallback(.cancelled) }
        guard let prompt = TextNaturalization.prompt(original: original, configuration: configuration)
        else { return fallback(.skipped) }
        let model = configuration.model
        guard NaturalizationModelManager.isInstalled(model),
            let helper = Bundle.main.url(forAuxiliaryExecutable: "voicepanel-naturalizer"),
            FileManager.default.isExecutableFile(atPath: helper.path)
        else { return fallback(.unavailable) }

        let modelPath = NaturalizationModelManager.modelURL(model).path
        let worker = Task.detached(priority: .userInitiated) {
            LocalOutputScriptRunner.runProcess(
                input: prompt, executablePath: helper.path, arguments: [modelPath],
                timeoutMilliseconds: TextNaturalization.timeoutMilliseconds
            ) { Task.isCancelled }
        }
        let execution = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return fallback(.cancelled) }
        switch execution {
        case .cancelled: return fallback(.cancelled)
        case .timedOut: return fallback(.timedOut)
        case .failed: return fallback(.unavailable)
        case .success(let data):
            return TextNaturalization.evaluate(original: original, configuration: configuration, response: data)
        }
    }
}

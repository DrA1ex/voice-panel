import CryptoKit
import Foundation
import VoicePanelCore

private struct FixtureManifest: Decodable {
    struct Fixture: Decodable {
        let id: String
        let audio: String
        let sha256: String
        let referenceTranscript: String
    }

    let generator: String
    let fixtures: [Fixture]
}

private struct BenchmarkMetadata: Encodable {
    let model: String
    let compute: String
    let threads: Int
    let modelLoadSeconds: TimeInterval
    let operatingSystem: String
    let processorCount: Int
    let memoryBytes: UInt64
    let fixtureGenerator: String
}

@main
@MainActor
enum HeadlessASRBenchmark {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else {
            throw NSError(domain: "Expected MODEL MANIFEST OUTPUT_DIRECTORY", code: 1)
        }
        let modelURL = URL(fileURLWithPath: args[1])
        let manifestURL = URL(fileURLWithPath: args[2])
        let output = URL(fileURLWithPath: args[3], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let manifest = try JSONDecoder().decode(
            FixtureManifest.self, from: Data(contentsOf: manifestURL)
        )
        let compute = WhisperRuntimeConfiguration(requestedComputeMode: .cpu, flashAttention: false)
        let prepared = WhisperPreparedRuntimeFiles(
            modelFileURL: modelURL,
            runtimeModelURL: modelURL,
            configuration: compute
        )
        let clock = ContinuousClock()
        let started = clock.now
        let runtime = try await WhisperRuntime.load(model: .tiny, preparedFiles: prepared) { _ in }
        let load = started.duration(to: clock.now).components
        let loadSeconds = Double(load.seconds) + Double(load.attoseconds) / 1e18
        let inference = WhisperInferenceConfiguration(
            numberOfThreads: 4,
            usesCustomDecoding: false,
            decodingStrategy: .greedy,
            greedyBestOf: 1,
            beamSize: 1,
            initialPrompt: "",
            boundaryStrategy: .standard,
            overlapDuration: 0.2,
            contextPromptMode: .legacyFixedWords
        )
        var vad = VoiceActivityDetector.Configuration.balanced
        vad.adaptiveThreshold = false
        vad.manualThresholdDB = -40
        let segmentation = AudioSegmenter.Configuration(
            maximumChunkDuration: 5
        )
        let executor = WhisperBoundaryBenchmarkExecutor(
            vadConfiguration: vad,
            segmenterConfiguration: segmentation,
            detectionMode: .energy,
            inferenceConfiguration: inference,
            languageCode: "auto",
            hallucinationGuardConfiguration: .init(isEnabled: true),
            neuralSpeechDetector: nil,
            transcribe: { samples, language, config, prompt, metadata in
                try await runtime.transcribe(
                    samples: samples,
                    languageCode: language,
                    configuration: config,
                    initialPrompt: prompt,
                    metadataLevel: metadata
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let process = ProcessInfo.processInfo
        try encoder.encode(
            BenchmarkMetadata(
                model: "ggml-tiny.bin",
                compute: "CPU",
                threads: 4,
                modelLoadSeconds: loadSeconds,
                operatingSystem: process.operatingSystemVersionString,
                processorCount: process.processorCount,
                memoryBytes: process.physicalMemory,
                fixtureGenerator: manifest.generator
            )
        ).write(to: output.appendingPathComponent("metadata.json"))

        // All variants run serially against identical decoded PCM and one
        // resident runtime. Reverse ordering on the second pass to expose
        // order effects. These are offline timings, not paced live latency.
        for fixture in manifest.fixtures {
            let audio = manifestURL.deletingLastPathComponent().appendingPathComponent(fixture.audio)
            let sourceBytes = try Data(contentsOf: audio)
            let actualHash = SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined()
            guard actualHash == fixture.sha256 else {
                throw NSError(domain: "Fixture SHA-256 mismatch: \(fixture.id)", code: 2)
            }
            let snapshot = output.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
            try sourceBytes.write(to: snapshot, options: .atomic)
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let decoded = try await AudioFileDecoder.decode(url: snapshot) { _ in }
            var runs: [RecognitionValidationRun] = []
            for pass in 0..<2 {
                let variants: [WhisperBenchmarkVariant] = pass == 0
                    ? [.standard, .shortWholeUtterance] : [.shortWholeUtterance, .standard]
                for variant in variants {
                    let entry = WhisperBenchmarkMatrixEntry(
                        variant: variant,
                        audioConfiguration: .init(edgePadding: 0, maximumChunkDurationOffset: 0)
                    )
                    let execution = try await executor.execute(entry: entry, samples: decoded.samples)
                    let target = RecognitionValidationTarget(
                        engine: "Whisper",
                        model: "tiny",
                        modelSize: "multilingual",
                        compute: "CPU",
                        profile: "Research fixed energy VAD",
                        language: "auto",
                        configuration: [
                            "variant": variant.id,
                            "pass": String(pass + 1),
                            "threads": "4",
                            "vadThresholdDB": "-40",
                            "maxChunkSeconds": "5",
                            "hallucinationGuard": "true",
                            "fixtureSHA256": actualHash,
                            "inferenceCount": String(execution.inferenceCount),
                        ]
                    )
                    runs.append(
                        RecognitionValidationRun(
                            target: target,
                            sampleDuration: decoded.duration,
                            processingDurations: [execution.processingDuration],
                            transcript: execution.transcript,
                            pipelineSummary: execution.pipelineSummary,
                            boundaryDiagnostics: execution.diagnostics
                        )
                    )
                    print("\(fixture.id) \(variant.id) pass \(pass + 1): \(execution.processingDuration)s, \(execution.inferenceCount) calls")
                }
            }
            let report = RecognitionValidationReport(
                environment: RecognitionValidationEnvironment(
                    hardware: "GitHub Actions macOS runner",
                    operatingSystem: process.operatingSystemVersionString,
                    microphone: "Imported synthetic WAV",
                    environmentProfile: "Fixed energy VAD"
                ),
                referenceTranscript: fixture.referenceTranscript,
                notes: "Synthetic fixture SHA-256: \(fixture.sha256); offline CPU benchmark only.",
                runs: runs
            )
            // The independently reviewed #18 report adds this optional field.
            // Keep the research branch independent until #18 is integrated.
            let encoded = try encoder.encode(report)
            guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                throw NSError(domain: "Expected report JSON object", code: 3)
            }
            object["sourceAudioSHA256"] = actualHash
            try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent(fixture.id + ".json"))
        }
    }
}

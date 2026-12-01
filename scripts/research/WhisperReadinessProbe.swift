import Darwin
import Foundation
import VoicePanelCore

// Only these application plumbing dependencies are substituted. The actual
// WhisperRuntime, catalog and configuration files are compiled unchanged.
struct WhisperPreparedRuntimeFiles: Sendable {
    let modelFileURL: URL
    let runtimeModelURL: URL
    let configuration: WhisperRuntimeConfiguration
}

enum RecognitionEngineError: Error {
    case inferenceFailed
}

final class DiagnosticLogger: @unchecked Sendable {
    static let shared = DiagnosticLogger()
    func beginModelLoad(engine: String, modelID: String, modelURL: URL) -> UUID { UUID() }
    func endModelLoad(token: UUID, engine: String, modelID: String, result: String) {}
    func info(_ message: String, metadata: [String: String] = [:]) {}
    func error(_ message: String, metadata: [String: String] = [:]) {}
}

private enum ProbeError: Error {
    case invalidArguments
    case invalidPCM
    case unknownModel(String)
    case resourceMeasurementFailed
}

private struct ResourceSnapshot: Codable {
    let uptimeSeconds: Double
    let cpuSeconds: Double
    let peakRSSBytes: Int64
    let residentRSSBytes: Int64

    static func capture() throws -> Self {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else {
            throw ProbeError.resourceMeasurementFailed
        }
        let cpu = Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)
            + (Double(usage.ru_utime.tv_usec) + Double(usage.ru_stime.tv_usec)) / 1_000_000
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "rss=", "-p", String(ProcessInfo.processInfo.processIdentifier)]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
            let rss = Int64(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
            rss >= 0
        else { throw ProbeError.resourceMeasurementFailed }
        return Self(
            uptimeSeconds: ProcessInfo.processInfo.systemUptime, cpuSeconds: cpu,
            peakRSSBytes: Int64(usage.ru_maxrss), residentRSSBytes: rss * 1024)
    }
}

private struct ModelReport: Codable {
    let model: String
    let modelPath: String
    let modelBytes: UInt64
    let trial: ReadinessTrial.Result
    let idleBefore: ResourceSnapshot
    let idleAfter: ResourceSnapshot
    let afterTrial: ResourceSnapshot
}

private struct Report: Encodable {
    let schema = 1
    let os: String
    let physicalMemoryBytes: UInt64
    let compute: String
    let threads: Int
    let language: String
    let probeDuration: Int
    let peakRSSScope = "processLifetime"
    let idleDuration: Int
    let samplePath: String
    let sampleCount: Int
    let runs: [ModelReport]
}

@main
struct WhisperReadinessProbe {
    // Limit speech input to 30 seconds; no model downloads, user defaults,
    // microphone, history, clipboard or production diagnostic files.
    private static func readPCM(_ url: URL) throws -> [Float] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 30 * 16_000 * 2 + 1) ?? Data()
        guard data.count >= 2, data.count <= 30 * 16_000 * 2, data.count.isMultiple(of: 2)
        else { throw ProbeError.invalidPCM }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            stride(from: 0, to: bytes.count, by: 2).map { index in
                let value = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
                return Float(Int16(bitPattern: value)) / 32_768
            }
        }
    }

    @MainActor
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 8,
            let probe = Int(args[1]), ReadinessTrial.supportedProbeDurations.contains(probe),
            let idle = Int(args[2]), (1...300).contains(idle),
            let threads = Int(args[3]), (1...16).contains(threads),
            let compute = WhisperComputeMode(rawValue: args[4]), [.cpu, .metal].contains(compute),
            !args[5].isEmpty
        else { throw ProbeError.invalidArguments }
        let scratch = URL(fileURLWithPath: args[0], isDirectory: true)
        let language = args[5]
        let sample = URL(fileURLWithPath: args[6]).standardizedFileURL
        let speech = try readPCM(sample)
        let configuration = WhisperInferenceConfiguration(
            numberOfThreads: threads, usesCustomDecoding: false, decodingStrategy: .greedy,
            greedyBestOf: 1, beamSize: 1, initialPrompt: "", boundaryStrategy: .standard,
            overlapDuration: 0, contextPromptMode: .legacyFixedWords)
        var reports: [ModelReport] = []
        for path in args.dropFirst(7) {
            let modelURL = URL(fileURLWithPath: path).standardizedFileURL
            guard let model = WhisperModelID.allCases.first(where: { $0.filename == modelURL.lastPathComponent })
            else { throw ProbeError.unknownModel(modelURL.lastPathComponent) }
            let attributes = try FileManager.default.attributesOfItem(atPath: modelURL.resolvingSymlinksInPath().path)
            guard let size = attributes[.size] as? NSNumber else { throw ProbeError.unknownModel(path) }

            // Like the production CPU/Metal path, use an alias without an adjacent
            // Core ML encoder. Only our private scratch directory can be removed.
            let aliasDirectory = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: aliasDirectory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: aliasDirectory) }
            let alias = aliasDirectory.appendingPathComponent(model.filename)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: modelURL)
            let files = WhisperPreparedRuntimeFiles(
                modelFileURL: modelURL.resolvingSymlinksInPath(), runtimeModelURL: alias,
                configuration: WhisperRuntimeConfiguration(requestedComputeMode: compute, flashAttention: true))
            var idleBefore: ResourceSnapshot?
            var idleAfter: ResourceSnapshot?
            let trial = try await ReadinessTrial.run(
                speech: speech, probeDuration: probe,
                load: {
                    try await WhisperRuntime.load(model: model, preparedFiles: files, progress: { _ in })
                },
                infer: { runtime, samples in
                    let result = try await runtime.transcribe(
                        samples: samples, languageCode: language, configuration: configuration,
                        initialPrompt: "", metadataLevel: .segments)
                    return result.text
                },
                idle: {
                    idleBefore = try ResourceSnapshot.capture()
                    try await Task.sleep(nanoseconds: UInt64(idle) * 1_000_000_000)
                    idleAfter = try ResourceSnapshot.capture()
                })
            guard let idleBefore, let idleAfter else { throw ProbeError.resourceMeasurementFailed }
            reports.append(ModelReport(
                model: model.rawValue, modelPath: modelURL.path, modelBytes: size.uint64Value,
                trial: trial, idleBefore: idleBefore, idleAfter: idleAfter,
                afterTrial: try ResourceSnapshot.capture()))
        }
        let report = Report(
            os: ProcessInfo.processInfo.operatingSystemVersionString,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            compute: compute.rawValue, threads: threads, language: language, probeDuration: probe,
            idleDuration: idle, samplePath: sample.path, sampleCount: speech.count, runs: reports)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }
}

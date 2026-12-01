import CryptoKit
import Foundation

private enum ProvenanceCheckError: Error {
    case failed(String)
}

@main
struct AudioBenchmarkProvenanceChecks {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source-\(UUID().uuidString).wav")
        let fixture = makeWAV(samples: [-32768, -4096, 0, 4096, 32767])
        let expected = SHA256.hash(data: fixture).map { String(format: "%02x", $0) }.joined()
        let reference: [Float] = [-1, -0.125, 0, 0.125, Float(32767) / 32768]
        try fixture.write(to: source)

        // Modify the original after the memory read and before the PCM parse.
        let replacement = Data("replacement source".utf8)
        let imported = try await AudioFileDecoder.decodeBenchmarkSample(url: source) { progress in
            if progress == 0 { try? replacement.write(to: source, options: .atomic) }
        }
        guard try Data(contentsOf: source) == replacement,
            imported.sourceAudioSHA256 == expected,
            imported.audio.samples == reference,
            imported.audio.sampleRate == 16_000
        else { throw ProvenanceCheckError.failed("Benchmark identity diverged from decoded audio") }

        try fixture.write(to: source)
        let oversized = try BenchmarkPCMFile.read(url: source, maximumBytes: fixture.count - 1)
        let exact = try BenchmarkPCMFile.read(url: source, maximumBytes: fixture.count)
        guard oversized == nil, exact == fixture,
            try BenchmarkPCMFile.decode(Data(fixture.dropLast())) == nil
        else { throw ProvenanceCheckError.failed("Byte limit or malformed RIFF was accepted") }

        // Cancellation is checked between the read and parsing.
        do {
            _ = try await AudioFileDecoder.decodeBenchmarkSample(url: source) { progress in
                if progress == 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            throw ProvenanceCheckError.failed("Cancelled fixture import returned a result")
        } catch is CancellationError {
            // Expected.
        }

        try await checkParentCancellation(source: source)

        // A noncanonical WAV is still a valid general import, but not verified.
        let other = makeWAV(samples: Array(repeating: 4096, count: 8_000), rate: 8_000)
        try other.write(to: source)
        let unverified = try await AudioFileDecoder.decodeBenchmarkSample(url: source) { _ in }
        guard unverified.sourceAudioSHA256 == nil, !unverified.audio.samples.isEmpty else {
            throw ProvenanceCheckError.failed("General decoder did not retain unverified import")
        }

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard names == [source.lastPathComponent] else {
            throw ProvenanceCheckError.failed("Import left additional audio in the source directory")
        }
        // Check the previous snapshot location pattern as well, using a unique
        // source name so unrelated temporary files cannot trigger this check.
        let temporary = FileManager.default.temporaryDirectory
        let directories = try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)
        for candidate in directories where UUID(uuidString: candidate.lastPathComponent) != nil {
            guard candidate.standardizedFileURL != directory.standardizedFileURL else { continue }
            let copy = candidate.appendingPathComponent(source.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: copy.path) else {
                throw ProvenanceCheckError.failed("Import left a private temporary audio copy")
            }
        }
        print("Audio benchmark provenance, bounds, cancellation and memory-only checks passed.")
    }

    private static func checkParentCancellation(source: URL) async throws {
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let observation = AsyncStream<Bool>.makeStream()
        let task = Task {
            try await AudioFileDecoder.decodeBenchmarkSample(url: source) { progress in
                guard progress == 0 else { return }
                entered.signal()
                let released = proceed.wait(timeout: .now() + 5) == .success
                observation.continuation.yield(released && Task.isCancelled)
                observation.continuation.finish()
            }
        }
        let started = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success)
            }
        }
        task.cancel()
        proceed.signal()
        guard started else {
            _ = try? await task.value
            observation.continuation.finish()
            throw ProvenanceCheckError.failed("Import did not reach the cancellation gate")
        }
        do {
            _ = try await task.value
            throw ProvenanceCheckError.failed("Cancelled parent import returned a result")
        } catch is CancellationError {
            // Expected.
        }
        var events = observation.stream.makeAsyncIterator()
        guard await events.next() == true else {
            throw ProvenanceCheckError.failed("Parent cancellation did not reach the file reader")
        }
    }

    private static func makeWAV(samples: [Int16], rate: UInt32 = 16_000) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(rate)
        append(rate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(samples.count * 2))
        for sample in samples { append(sample) }
        return data
    }
}

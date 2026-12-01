import AVFoundation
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

        let source = directory.appendingPathComponent("sample.wav")
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000),
            let channel = buffer.floatChannelData?[0]
        else { throw ProvenanceCheckError.failed("Could not allocate audio fixture") }
        buffer.frameLength = 8_000
        for index in 0..<Int(buffer.frameLength) {
            channel[index] = index.isMultiple(of: 2) ? 0.125 : -0.125
        }
        try writeAudio(buffer: buffer, url: source)
        let original = try Data(contentsOf: source)
        let expected = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        let reference = try await AudioFileDecoder.decode(url: source) { _ in }

        // Mutation of the original after decoding begins must not change the
        // bytes or identity of the private snapshot being decoded.
        let replacement = Data("replacement source".utf8)
        let imported = try await AudioFileDecoder.decodeBenchmarkSample(url: source) { _ in
            try? replacement.write(to: source, options: .atomic)
        }
        guard try Data(contentsOf: source) == replacement,
            imported.sourceAudioSHA256 == expected,
            imported.audio.samples == reference.samples,
            imported.audio.sampleRate == reference.sampleRate,
            !imported.audio.samples.isEmpty
        else { throw ProvenanceCheckError.failed("Benchmark identity diverged from decoded audio") }
        print("Audio benchmark provenance behavioral check passed.")
    }

    private static func writeAudio(buffer: AVAudioPCMBuffer, url: URL) throws {
        let file = try AVAudioFile(
            forWriting: url,
            settings: buffer.format.settings,
            commonFormat: buffer.format.commonFormat,
            interleaved: buffer.format.isInterleaved
        )
        try file.write(from: buffer)
    }
}

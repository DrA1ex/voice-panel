import Foundation

/// Canonical in-memory source audio: 16 kHz, mono, signed 16-bit little-endian PCM WAV.
/// No filesystem path is needed for either playback or retranscription.
public enum HistoryAudioPCM {
    public static let sampleRate: Double = 16_000
    public static let headerBytes = 44

    public static func encode(samples: [Float], maximumBytes: Int) -> Data? {
        guard maximumBytes >= headerBytes,
            !samples.isEmpty,
            samples.count <= (maximumBytes - headerBytes) / 2,
            samples.count <= (Int(UInt32.max) - 36) / 2
        else { return nil }
        return wav(fromPCM: pcmData(samples))
    }

    public static func decode(_ wav: Data) -> [Float]? {
        guard wav.count > headerBytes,
            (wav.count - headerBytes).isMultiple(of: 2),
            wav.count - headerBytes <= Int(UInt32.max) - 36,
            wav.prefix(headerBytes) == header(pcmBytes: wav.count - headerBytes)
        else { return nil }

        return wav.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var samples: [Float] = []
            samples.reserveCapacity((wav.count - headerBytes) / 2)
            for offset in stride(from: headerBytes, to: wav.count, by: 2) {
                let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                samples.append(Float(Int16(bitPattern: bits)) / 32_768)
            }
            return samples
        }
    }

    fileprivate static func pcmData(_ samples: [Float]) -> Data {
        let values = samples.map { sample -> Int16 in
            guard sample.isFinite else { return 0 }
            let scaled = (max(-1, min(1, sample)) * 32_768).rounded()
            return Int16(clamping: Int(scaled)).littleEndian
        }
        return values.withUnsafeBytes { Data($0) }
    }

    fileprivate static func wav(fromPCM pcm: Data) -> Data {
        header(pcmBytes: pcm.count) + pcm
    }

    private static func header(pcmBytes: Int) -> Data {
        var data = Data("RIFF".utf8)
        append(UInt32(36 + pcmBytes), to: &data)
        data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16), to: &data)
        append(UInt16(1), to: &data)
        append(UInt16(1), to: &data)
        append(UInt32(sampleRate), to: &data)
        append(UInt32(sampleRate * 2), to: &data)
        append(UInt16(2), to: &data)
        append(UInt16(16), to: &data)
        data.append(Data("data".utf8))
        append(UInt32(pcmBytes), to: &data)
        return data
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

/// One bounded recording, owned by a single dictation session. Closing the
/// buffer invalidates late callbacks. Overflow discards the entire audio rather
/// than silently presenting a truncated recording as the original.
public final class HistoryAudioCaptureBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumPCMBytes: Int
    private var pcm: Data? = Data()
    private var resampler = StreamingLinearAudioResampler(targetSampleRate: HistoryAudioPCM.sampleRate)

    public init(maximumBytes: Int) {
        maximumPCMBytes = min(
            max(0, maximumBytes - min(maximumBytes, HistoryAudioPCM.headerBytes)),
            Int(UInt32.max) - 36
        )
    }

    public func append(samples: [Float], sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }

        guard let byteCount = pcm?.count, !samples.isEmpty else { return }
        let remainingSamples = (maximumPCMBytes - byteCount) / 2
        let estimate = Double(samples.count) * HistoryAudioPCM.sampleRate / sampleRate
        guard sampleRate.isFinite, sampleRate > 0,
            estimate.isFinite, estimate <= Double(remainingSamples) + 2
        else {
            discardLocked()
            return
        }

        let normalized = resampler.process(samples: samples, from: sampleRate)
        guard normalized.count <= remainingSamples else {
            discardLocked()
            return
        }
        pcm?.append(HistoryAudioPCM.pcmData(normalized))
    }

    public func finish() -> Data? {
        lock.lock()
        defer {
            discardLocked()
            lock.unlock()
        }

        guard let pcm, !pcm.isEmpty else { return nil }
        return HistoryAudioPCM.wav(fromPCM: pcm)
    }

    public func discard() {
        lock.lock()
        defer { lock.unlock() }
        discardLocked()
    }

    private func discardLocked() {
        pcm = nil
        resampler = StreamingLinearAudioResampler(targetSampleRate: HistoryAudioPCM.sampleRate)
    }
}

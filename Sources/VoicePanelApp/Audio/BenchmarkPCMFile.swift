import Foundation

/// A verified fixture is canonical 16 kHz, mono, signed little-endian PCM16 WAV.
/// Other imports keep their existing decoder and have no source-file identity.
enum BenchmarkPCMFile {
    static let maximumBytes = 32 * 1_024 * 1_024

    static func read(url: URL, maximumBytes: Int = maximumBytes) throws -> Data? {
        guard maximumBytes > 0 else { return nil }
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var bytes = Data()
        while true {
            try Task.checkCancellation()
            let count = min(65_536, maximumBytes - bytes.count + 1)
            guard let next = try input.read(upToCount: count), !next.isEmpty else { break }
            guard next.count <= maximumBytes - bytes.count else { return nil }
            bytes.append(next)
        }
        try Task.checkCancellation()
        return bytes
    }

    static func decode(_ bytes: Data) throws -> [Float]? {
        try Task.checkCancellation()
        guard bytes.count >= 12, bytes.count <= maximumBytes else { return nil }
        return try bytes.withUnsafeBytes { raw -> [Float]? in
            func u16(_ offset: Int) -> UInt16 {
                UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
            }
            func u32(_ offset: Int) -> UInt32 {
                UInt32(u16(offset)) | (UInt32(u16(offset + 2)) << 16)
            }
            // RIFF, WAVE, fmt , data as little-endian FourCC values.
            guard u32(0) == 0x4646_4952, u32(8) == 0x4556_4157,
                Int(u32(4)) == raw.count - 8
            else { return nil }

            var formatSeen = false
            var audioRange: Range<Int>?
            var offset = 12
            while offset < raw.count {
                try Task.checkCancellation()
                guard raw.count - offset >= 8 else { return nil }
                let kind = u32(offset)
                let size = Int(u32(offset + 4))
                let start = offset + 8
                guard size <= raw.count - start else { return nil }
                let end = start + size
                switch kind {
                case 0x2074_6D66:
                    guard !formatSeen, size >= 16,
                        u16(start) == 1, u16(start + 2) == 1,
                        u32(start + 4) == 16_000, u32(start + 8) == 32_000,
                        u16(start + 12) == 2, u16(start + 14) == 16
                    else { return nil }
                    formatSeen = true
                case 0x6174_6164:
                    guard audioRange == nil, size > 0, size.isMultiple(of: 2) else { return nil }
                    audioRange = start..<end
                default:
                    break
                }
                let padding = size % 2
                guard padding <= raw.count - end else { return nil }
                offset = end + padding
            }
            guard formatSeen, let audioRange else { return nil }
            var samples: [Float] = []
            samples.reserveCapacity(audioRange.count / 2)
            for position in stride(from: audioRange.lowerBound, to: audioRange.upperBound, by: 2) {
                if samples.count.isMultiple(of: 16_384) { try Task.checkCancellation() }
                samples.append(Float(Int16(bitPattern: u16(position))) / 32_768)
            }
            try Task.checkCancellation()
            return samples
        }
    }
}

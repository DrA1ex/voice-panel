import Foundation

/// Immutable encrypted source audio, separate from the frequently updated transcript index.
/// The caller owns authorization, key rotation and the lifetime of the retained record IDs.
public final class TranscriptHistoryAudioRepository: @unchecked Sendable {
    public enum StoreResult: Equatable, Sendable {
        case stored
        case alreadyStored
        case capacityExceeded
    }

    public enum StorageError: Error {
        case invalidKey
        case invalidPayload
    }

    private static let magic = Data("VPA1".utf8)
    private static let overhead = 4 + 28 + 36
    private let directory: URL
    private let key: Data
    private let maximumRecordingBytes: Int
    private let maximumStorageBytes: Int
    private let lock = NSLock()

    public init(
        directory: URL,
        key: Data,
        maximumRecordingBytes: Int,
        maximumStorageBytes: Int
    ) throws {
        guard key.count == 32 else { throw StorageError.invalidKey }
        guard maximumRecordingBytes > 0,
            maximumRecordingBytes <= Int(Int32.max) - Self.overhead,
            maximumStorageBytes >= 0
        else { throw StorageError.invalidPayload }
        self.directory = directory
        self.key = key
        self.maximumRecordingBytes = maximumRecordingBytes
        self.maximumStorageBytes = maximumStorageBytes
    }

    @discardableResult
    public func store(_ audio: Data, for id: UUID) throws -> StoreResult {
        lock.lock()
        defer { lock.unlock() }

        let url = fileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) { return .alreadyStored }
        guard !audio.isEmpty, audio.count <= maximumRecordingBytes else {
            return .capacityExceeded
        }

        let required = audio.count + Self.overhead
        var available = maximumStorageBytes
        for (_, existingURL) in try files() {
            let size = try fileSize(existingURL)
            guard size <= available else { return .capacityExceeded }
            available -= size
        }
        guard required <= available else { return .capacityExceeded }

        // Include record identity inside the authenticated plaintext so swapping
        // ciphertext between record filenames cannot substitute another recording.
        let plaintext = Data(id.uuidString.utf8) + audio
        let encrypted = Self.magic + (try AESGCMCompat.seal(plaintext, key: key))
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try encrypted.write(to: url, options: .atomic)
        return .stored
    }

    public func load(for id: UUID) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }

        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let size = try fileSize(url)
        guard size > Self.overhead, size <= maximumRecordingBytes + Self.overhead else {
            throw StorageError.invalidPayload
        }
        let encrypted = try Data(contentsOf: url)
        guard encrypted.count == size, encrypted.starts(with: Self.magic) else {
            throw StorageError.invalidPayload
        }
        let plaintext = try AESGCMCompat.open(
            Data(encrypted.dropFirst(Self.magic.count)),
            key: key
        )
        let identity = Data(id.uuidString.utf8)
        guard plaintext.starts(with: identity), plaintext.count > identity.count else {
            throw StorageError.invalidPayload
        }
        return Data(plaintext.dropFirst(identity.count))
    }

    /// Remove recordings whose transcript no longer exists, including orphaned
    /// files after an interrupted write. The caller supplies authoritative IDs.
    public func prune(keeping ids: Set<UUID>) throws {
        lock.lock()
        defer { lock.unlock() }
        for (id, url) in try files() where !ids.contains(id) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".vpa")
    }

    private func files() throws -> [(UUID, URL)] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).compactMap { url in
            guard url.pathExtension == "vpa",
                let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
            else { return nil }
            return (id, url)
        }
    }

    private func fileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
            let size = values.fileSize, size >= 0
        else { throw StorageError.invalidPayload }
        return size
    }
}

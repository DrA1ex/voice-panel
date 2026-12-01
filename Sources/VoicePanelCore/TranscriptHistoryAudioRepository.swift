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
        case invalidNamespace
        case invalidPayload
    }

    private static let magic = Data("VPA1".utf8)
    private static let overhead = 4 + 28 + 36
    private let directory: URL
    private let namespace: String
    private let key: Data
    private let maximumRecordingBytes: Int
    private let maximumStorageBytes: Int
    private let lock = NSLock()

    public init(
        directory: URL,
        namespace: String = "",
        key: Data,
        maximumRecordingBytes: Int,
        maximumStorageBytes: Int
    ) throws {
        guard key.count == 32 else { throw StorageError.invalidKey }
        guard Self.validNamespace(namespace) else { throw StorageError.invalidNamespace }
        guard maximumRecordingBytes > 0,
            maximumRecordingBytes <= Int(Int32.max) - Self.overhead,
            maximumStorageBytes >= 0
        else { throw StorageError.invalidPayload }
        self.directory = directory
        self.namespace = namespace
        self.key = key
        self.maximumRecordingBytes = maximumRecordingBytes
        self.maximumStorageBytes = maximumStorageBytes
    }

    @discardableResult
    public func store(_ audio: Data, for id: UUID) throws -> StoreResult {
        lock.lock()
        defer { lock.unlock() }
        return try storeLocked(audio, for: id)
    }

    private func storeLocked(_ audio: Data, for id: UUID, replacing oldURL: URL? = nil) throws -> StoreResult {
        let url = fileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try fileSize(url)
            return .alreadyStored
        }
        guard !audio.isEmpty, audio.count <= maximumRecordingBytes else {
            return .capacityExceeded
        }

        let required = audio.count + Self.overhead
        var available = maximumStorageBytes
        for existingURL in try files() {
            if existingURL.standardizedFileURL == oldURL?.standardizedFileURL { continue }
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
        return try loadLocked(for: id)
    }

    private func loadLocked(for id: UUID) throws -> Data? {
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

    /// Recover audio from another key generation in the same store. The old
    /// ciphertext counts as replacement capacity, not additional retained data.
    /// The caller serializes archive recovery with ordinary history mutations.
    /// If interrupted after the new atomic write, retry verifies the new copy
    /// before removing the old one.
    public func recover(from source: TranscriptHistoryAudioRepository, for id: UUID) throws -> StoreResult? {
        guard directory.standardizedFileURL == source.directory.standardizedFileURL,
            namespace != source.namespace
        else { throw StorageError.invalidNamespace }
        guard let audio = try source.load(for: id) else { return nil }

        let result: StoreResult
        lock.lock()
        do {
            defer { lock.unlock() }
            result = try storeLocked(audio, for: id, replacing: source.fileURL(for: id))
            if result == .alreadyStored, try loadLocked(for: id) != audio {
                throw StorageError.invalidPayload
            }
        }
        if result != .capacityExceeded {
            try source.remove(for: id)
        }
        return result
    }

    private func remove(for id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.removeItem(at: fileURL(for: id))
    }

    /// Remove recordings whose transcript no longer exists, including orphaned
    /// files after an interrupted write. The caller supplies authoritative IDs.
    public func prune(keeping ids: Set<UUID>) throws {
        lock.lock()
        defer { lock.unlock() }
        for url in try files() {
            guard let identity = Self.identity(for: url), identity.namespace == namespace,
                !ids.contains(identity.id)
            else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }

    public func availableRecordIDs() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }

        var ids = Set<UUID>()
        for url in try files() {
            guard let identity = Self.identity(for: url), identity.namespace == namespace else { continue }
            _ = try fileSize(url)
            ids.insert(identity.id)
        }
        return ids
    }

    /// The caller must retain every key namespace that still has a recovery
    /// archive. Storage accounting always includes all namespaces in the directory.
    public func pruneObsoleteNamespaces(keeping namespaces: Set<String>) throws {
        lock.lock()
        defer { lock.unlock() }

        for url in try files() {
            guard let identity = Self.identity(for: url), !namespaces.contains(identity.namespace)
            else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }

    private func fileURL(for id: UUID) -> URL {
        let prefix = namespace.isEmpty ? "" : namespace + "--"
        return directory.appendingPathComponent(prefix + id.uuidString.lowercased() + ".vpa")
    }

    private func files() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "vpa" }
    }

    private static func validNamespace(_ namespace: String) -> Bool {
        namespace.utf8.count <= 64 && !namespace.contains("--")
            && namespace.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
    }

    private static func identity(for url: URL) -> (namespace: String, id: UUID)? {
        let parts = url.deletingPathExtension().lastPathComponent.components(separatedBy: "--")
        if parts.count == 1, let id = UUID(uuidString: parts[0]) { return ("", id) }
        guard parts.count == 2, validNamespace(parts[0]), !parts[0].isEmpty,
            let id = UUID(uuidString: parts[1])
        else { return nil }
        return (parts[0], id)
    }

    private func fileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
            let size = values.fileSize, size >= 0
        else { throw StorageError.invalidPayload }
        return size
    }
}

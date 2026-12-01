import AVFoundation
import Combine
import Foundation
import VoicePanelCore

@MainActor
final class HistoryModel: ObservableObject {
    @Published private(set) var records: [TranscriptHistoryRecord] = []
    @Published var searchText = ""
    @Published private(set) var lastError: String?
    @Published private(set) var isUnlocked = false
    @Published private(set) var isUnlocking = false
    @Published private(set) var isRecoveringHistory = false
    @Published private(set) var recoverableArchiveCount = 0
    @Published private(set) var canStartNewEncryptedHistory = false
    @Published private(set) var sourceAudioRecordIDs: Set<UUID> = []
    @Published private(set) var playingAudioRecordID: UUID?

    var onRetryAudio: ((UUID, Data) -> Bool)?
    static let maximumSourceAudioBytes = 32 * 1024 * 1024
    private static let maximumSourceAudioStorageBytes = 256 * 1024 * 1024
    private var audioPlayer: AVAudioPlayer?
    private var audioPlaybackCompletionTask: Task<Void, Never>?

    private var repository: TranscriptHistoryRepository?
    private let settings: AppSettings
    private let authenticator: HistoryAccessAuthenticator
    private let legacyFileURL: URL
    private let activeKeyIdentifierFileURL: URL
    private let recoveryArchiveStore: TranscriptHistoryRecoveryArchiveStore
    private var activeKeyIdentifier: String
    private var cancellables = Set<AnyCancellable>()
    private var unlockGeneration = UUID()
    private var allowsAutomaticRepositoryAccess = true

    private static let plaintextLegacyArchiveIdentifier = "plaintext-legacy-v0"

    init(
        settings: AppSettings,
        repository: TranscriptHistoryRepository? = nil,
        authenticator: HistoryAccessAuthenticator? = nil
    ) {
        self.settings = settings
        self.authenticator = authenticator ?? HistoryAccessAuthenticator()
        legacyFileURL = Self.applicationSupportDirectory().appendingPathComponent("history.json")
        activeKeyIdentifierFileURL = Self.defaultActiveKeyIdentifierFileURL()
        activeKeyIdentifier = Self.loadActiveKeyIdentifier(from: activeKeyIdentifierFileURL)
        recoveryArchiveStore = TranscriptHistoryRecoveryArchiveStore(
            directoryURL: Self.defaultRecoveryDirectoryURL()
        )

        if let repository {
            self.repository = repository
        } else {
            self.repository = nil
            do {
                let openedRepository = try Self.openRepository(
                    keyIdentifier: activeKeyIdentifier,
                    allowsInteraction: false
                )
                self.repository = openedRepository
            } catch {
                allowsAutomaticRepositoryAccess = false
            }
        }
        try? persistActiveKeyIdentifier(activeKeyIdentifier)

        if settings.historyStorageMode == .encrypted {
            migrateLegacyHistoryIfNeeded()
            applyRetentionPolicy()
        } else {
            removeAllStoredHistory()
        }
        refreshRecoverableArchiveCount()

        configureObservers()
    }

    #if DEBUG
        init(
            previewSettings settings: AppSettings,
            records: [TranscriptHistoryRecord] = [],
            isUnlocked: Bool = true
        ) {
            self.settings = settings
            authenticator = HistoryAccessAuthenticator()

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("VoicePanel-Preview-History-\(UUID().uuidString)", isDirectory: true)
            legacyFileURL = directory.appendingPathComponent("history.json")
            activeKeyIdentifierFileURL = directory.appendingPathComponent("history.key-id")
            recoveryArchiveStore = TranscriptHistoryRecoveryArchiveStore(
                directoryURL: directory.appendingPathComponent("History Recovery", isDirectory: true)
            )
            activeKeyIdentifier = "preview-history-key"

            let repository = TranscriptHistoryRepository(
                fileURL: directory.appendingPathComponent("history.enc"),
                encryptionKey: Data(repeating: 0x42, count: 32)
            )
            self.repository = repository
            _ = try? repository.replaceAll(records)
            self.records = records.sorted { $0.createdAt > $1.createdAt }
            self.isUnlocked = isUnlocked
        }

        init(uiTestSettings settings: AppSettings, directoryURL: URL) {
            self.settings = settings
            authenticator = HistoryAccessAuthenticator()

            try? FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            legacyFileURL = directoryURL.appendingPathComponent("history.json")
            activeKeyIdentifierFileURL = directoryURL.appendingPathComponent("history.key-id")
            recoveryArchiveStore = TranscriptHistoryRecoveryArchiveStore(
                directoryURL: directoryURL.appendingPathComponent("History Recovery", isDirectory: true)
            )
            activeKeyIdentifier = "00000000-0000-0000-0000-000000000001"

            let repository = TranscriptHistoryRepository(
                fileURL: directoryURL.appendingPathComponent("history.enc"),
                encryptionKey: Self.loadOrCreateUITestEncryptionKey(in: directoryURL)
            )
            self.repository = repository
            isUnlocked = settings.historyStorageMode == .encrypted

            if settings.historyStorageMode == .encrypted {
                migrateLegacyHistoryIfNeeded()
                applyRetentionPolicy()
            } else {
                removeAllStoredHistory()
            }
            refreshRecoverableArchiveCount()
            configureObservers()
        }
    #endif

    var storageEnabled: Bool {
        settings.historyStorageMode == .encrypted
    }

    var retainsSourceAudio: Bool {
        storageEnabled && settings.historyAudioRetentionEnabled
    }

    var canRetrySourceAudio: Bool {
        onRetryAudio != nil
    }

    var canResetEncryptedHistory: Bool {
        storageEnabled && !isUnlocked && !isUnlocking && canStartNewEncryptedHistory
    }

    var canRecoverPreviousHistory: Bool {
        storageEnabled && recoverableArchiveCount > 0
    }

    var filteredRecords: [TranscriptHistoryRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return records }
        return records.filter {
            $0.text.localizedCaseInsensitiveContains(query)
                || $0.languageIdentifier.localizedCaseInsensitiveContains(query)
        }
    }

    func unlock() async {
        guard storageEnabled, !isUnlocked, !isUnlocking else { return }
        isUnlocking = true
        allowsAutomaticRepositoryAccess = false
        canStartNewEncryptedHistory = false
        lastError = nil
        let currentUnlockGeneration = UUID()
        unlockGeneration = currentUnlockGeneration
        defer { isUnlocking = false }

        do {
            try await authenticator.authenticate()
        } catch {
            guard unlockGeneration == currentUnlockGeneration, storageEnabled else { return }
            lock()
            lastError = error.localizedDescription
            return
        }

        guard unlockGeneration == currentUnlockGeneration, storageEnabled else { return }

        do {
            let repository: TranscriptHistoryRepository
            if let existingRepository = self.repository {
                repository = existingRepository
            } else {
                repository = try Self.openRepository(
                    keyIdentifier: activeKeyIdentifier,
                    allowsInteraction: true
                )
                self.repository = repository
            }
            migrateLegacyHistoryIfNeeded()
            records = try retainedRecordsForCurrentPolicy(repository: repository)
            isUnlocked = true
            allowsAutomaticRepositoryAccess = true
            canStartNewEncryptedHistory = false
            lastError = nil
            synchronizeSourceAudio(retaining: records, repository: repository)
        } catch {
            lock()
            allowsAutomaticRepositoryAccess = false
            canStartNewEncryptedHistory = true
            lastError =
                "The encrypted history could not be opened after authentication: "
                + error.localizedDescription
        }
    }

    func lock() {
        stopSourceAudio()
        sourceAudioRecordIDs = []
        unlockGeneration = UUID()
        authenticator.cancel()
        repository?.invalidateCache()
        records = []
        searchText = ""
        isUnlocked = false
    }

    @discardableResult
    func upsert(_ record: TranscriptHistoryRecord) -> Bool {
        guard storageEnabled else { return false }
        do {
            let repository = try repositoryForWrite()
            defer {
                if !isUnlocked {
                    repository.invalidateCache()
                }
            }
            let updatedRecords = try repository.upsert(record)
            if isUnlocked { records = updatedRecords }
            lastError = nil
            applyRetentionPolicy()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func storeSourceAudio(_ audio: Data, id: UUID) {
        guard retainsSourceAudio else { return }
        do {
            let repository = try repositoryForWrite()
            defer {
                if !isUnlocked { repository.invalidateCache() }
            }
            guard try repository.load().contains(where: { $0.id == id }) else { return }
            let audioRepository = try sourceAudioRepository(repository, keyIdentifier: activeKeyIdentifier)
            switch try audioRepository.store(audio, for: id) {
            case .stored, .alreadyStored:
                if isUnlocked { sourceAudioRecordIDs.insert(id) }
            case .capacityExceeded:
                lastError = "Source audio was not saved because the encrypted audio storage limit was reached."
            }
        } catch {
            lastError = "Source audio could not be saved: " + error.localizedDescription
        }
    }

    func playSourceAudio(id: UUID) {
        stopSourceAudio()
        do {
            let audio = try readSourceAudio(id: id)
            let player = try AVAudioPlayer(data: audio)
            guard player.play() else { throw HistorySourceAudioError.playbackFailed }
            audioPlayer = player
            playingAudioRecordID = id
            lastError = nil
            let duration = player.duration
            audioPlaybackCompletionTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                guard let self, !Task.isCancelled, self.playingAudioRecordID == id else { return }
                self.stopSourceAudio()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stopSourceAudio() {
        audioPlaybackCompletionTask?.cancel()
        audioPlaybackCompletionTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        playingAudioRecordID = nil
    }

    func retrySourceAudio(id: UUID) {
        guard let onRetryAudio else { return }
        do {
            let audio = try readSourceAudio(id: id)
            stopSourceAudio()
            guard onRetryAudio(id, audio) else {
                lastError = "VoicePanel is busy. Finish or cancel the current session before retrying."
                return
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func readSourceAudio(id: UUID) throws -> Data {
        guard storageEnabled, isUnlocked, let repository,
            records.contains(where: { $0.id == id })
        else { throw HistorySourceAudioError.requiresUnlock }
        let audioRepository = try sourceAudioRepository(repository, keyIdentifier: activeKeyIdentifier)
        guard let audio = try audioRepository.load(for: id) else {
            throw HistorySourceAudioError.notAvailable
        }
        return audio
    }

    func updateText(id: UUID, text: String) {
        guard storageEnabled, let repository else { return }
        defer {
            if !isUnlocked {
                repository.invalidateCache()
            }
        }
        do {
            let existing: TranscriptHistoryRecord?
            if let unlockedRecord = records.first(where: { $0.id == id }) {
                existing = unlockedRecord
            } else {
                existing = try repository.load().first(where: { $0.id == id })
            }
            guard var updated = existing else { return }
            updated.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.updatedAt = Date()
            let updatedRecords = try repository.upsert(updated)
            if isUnlocked { records = updatedRecords }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func togglePinned(id: UUID) {
        guard isUnlocked, let repository,
            var updated = records.first(where: { $0.id == id })
        else { return }
        updated.isPinned.toggle()
        updated.updatedAt = Date()
        do {
            records = try repository.upsert(updated)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func delete(id: UUID) {
        guard isUnlocked, let repository else { return }
        do {
            records = try repository.remove(id: id)
            lastError = nil
            synchronizeSourceAudio(retaining: records, repository: repository)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func clearUnpinned() {
        guard isUnlocked, let repository else { return }
        do {
            records = try repository.removeAllUnpinned()
            lastError = nil
            synchronizeSourceAudio(retaining: records, repository: repository)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func resetEncryptedHistory() {
        guard storageEnabled else { return }
        lock()
        repository = nil

        do {
            let encryptedFileURL = Self.defaultEncryptedFileURL()
            _ = try recoveryArchiveStore.archive(
                fileAt: encryptedFileURL,
                keyIdentifier: activeKeyIdentifier
            )
            _ = try recoveryArchiveStore.archive(
                fileAt: legacyFileURL,
                keyIdentifier: Self.plaintextLegacyArchiveIdentifier
            )

            let rotation = HistoryEncryptionKeyStore.rotated()
            let key = try rotation.keyStore.loadOrCreateKey()
            try persistActiveKeyIdentifier(rotation.identifier)
            activeKeyIdentifier = rotation.identifier
            repository = TranscriptHistoryRepository(
                fileURL: encryptedFileURL,
                encryptionKey: key
            )
            records = []
            searchText = ""
            isUnlocked = true
            allowsAutomaticRepositoryAccess = true
            canStartNewEncryptedHistory = false
            lastError = nil
            refreshRecoverableArchiveCount()
        } catch {
            canStartNewEncryptedHistory = true
            lastError =
                "A new encrypted history store could not be created: "
                + error.localizedDescription
            refreshRecoverableArchiveCount()
        }
    }

    func recoverPreviousHistory() async {
        guard storageEnabled, !isRecoveringHistory else { return }
        isRecoveringHistory = true
        defer {
            isRecoveringHistory = false
            refreshRecoverableArchiveCount()
        }

        if !isUnlocked {
            await unlock()
        }
        guard isUnlocked, let repository else { return }

        do {
            let archives = try recoveryArchiveStore.archives()
            var recordSets = [try repository.load()]
            var recoveredArchives: [(TranscriptHistoryRecoveryArchive, TranscriptHistoryRepository, [TranscriptHistoryRecord])] = []
            var recoveryFailures: [String] = []

            for archive in archives {
                do {
                    let archiveRepository = TranscriptHistoryRepository(
                        fileURL: recoveryArchiveStore.fileURL(for: archive),
                        encryptionKey: try recoveryKey(for: archive)
                    )
                    let archiveRecords = try archiveRepository.load()
                    recordSets.append(archiveRecords)
                    recoveredArchives.append((archive, archiveRepository, archiveRecords))
                } catch {
                    recoveryFailures.append(error.localizedDescription)
                }
            }

            guard !recoveredArchives.isEmpty else {
                lastError = recoveryFailures.first.map {
                    "Previous history remains archived: \($0)"
                }
                return
            }

            _ = try repository.replaceAll(TranscriptHistoryMergePolicy.merge(recordSets))
            records = try retainedRecordsForCurrentPolicy(repository: repository)
            let retainedIDs = Set(records.map(\.id))
            var removedArchiveCount = 0
            for (archive, archiveRepository, archiveRecords) in recoveredArchives {
                do {
                    try recoverSourceAudio(
                        from: archiveRepository,
                        keyIdentifier: archive.keyIdentifier,
                        recordIDs: retainedIDs.intersection(archiveRecords.map(\.id)),
                        into: repository
                    )
                    try recoveryArchiveStore.remove(archive)
                    removedArchiveCount += 1
                } catch {
                    // The text may already be merged. Keep the original archive
                    // and key namespace until all retained source audio is recovered.
                    recoveryFailures.append(error.localizedDescription)
                }
            }
            if recoveryFailures.isEmpty {
                lastError = nil
            } else {
                lastError =
                    "Recovered \(removedArchiveCount) previous history archive(s). "
                    + "\(recoveryFailures.count) archive(s) remain unavailable. "
                    + (recoveryFailures.first ?? "")
            }
            synchronizeSourceAudio(retaining: records, repository: repository)
        } catch {
            lastError = "Previous history could not be recovered: \(error.localizedDescription)"
        }
    }

    func applyRetentionPolicy(now: Date = Date()) {
        guard storageEnabled else {
            removeAllStoredHistory()
            return
        }
        guard let repository else { return }
        defer {
            if !isUnlocked {
                repository.invalidateCache()
            }
        }
        do {
            let retainedRecords = try retainedRecordsForCurrentPolicy(now: now, repository: repository)
            if isUnlocked { records = retainedRecords }
            lastError = nil
            synchronizeSourceAudio(retaining: retainedRecords, repository: repository)
        } catch {
            if isUnlocked { records = [] }
            lastError = error.localizedDescription
        }
    }

    private func configureObservers() {
        settings.$historyStorageMode
            .dropFirst()
            .sink { [weak self] mode in self?.storageModeDidChange(mode) }
            .store(in: &cancellables)

        settings.$historyRetentionPreset
            .dropFirst()
            .sink { [weak self] _ in self?.applyRetentionPolicy() }
            .store(in: &cancellables)

        Timer.publish(every: 300, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.applyRetentionPolicy() }
            .store(in: &cancellables)
    }

    #if DEBUG
        private static func loadOrCreateUITestEncryptionKey(in directoryURL: URL) -> Data {
            let keyURL = directoryURL.appendingPathComponent("history.test-key")
            if let existing = try? Data(contentsOf: keyURL), existing.count == 32 {
                return existing
            }

            let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
            try? key.write(to: keyURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: keyURL.path
            )
            return key
        }
    #endif

    private func repositoryForWrite() throws -> TranscriptHistoryRepository {
        if let repository { return repository }
        guard allowsAutomaticRepositoryAccess else {
            throw HistoryAutomaticAccessError.requiresExplicitUnlock
        }
        do {
            let opened = try Self.openRepository(
                keyIdentifier: activeKeyIdentifier,
                allowsInteraction: false
            )
            repository = opened
            migrateLegacyHistoryIfNeeded()
            return opened
        } catch {
            allowsAutomaticRepositoryAccess = false
            throw error
        }
    }

    private func storageModeDidChange(_ mode: AppSettings.HistoryStorageMode) {
        switch mode {
        case .none:
            removeAllStoredHistory()
        case .encrypted:
            lock()
            allowsAutomaticRepositoryAccess = true
            migrateLegacyHistoryIfNeeded()
            applyRetentionPolicy()
        }
    }

    private func retainedRecordsForCurrentPolicy(
        now: Date = Date(),
        repository explicitRepository: TranscriptHistoryRepository? = nil
    ) throws -> [TranscriptHistoryRecord] {
        guard let repository = explicitRepository ?? repository else { return [] }
        switch settings.historyRetentionPreset {
        case .forever:
            return try repository.load()
        default:
            guard let interval = settings.historyRetentionPreset.retentionInterval else {
                return try repository.load()
            }
            return try repository.purgeExpired(before: now.addingTimeInterval(-interval))
        }
    }

    private var sourceAudioDirectory: URL {
        legacyFileURL.deletingLastPathComponent().appendingPathComponent("History Audio", isDirectory: true)
    }

    private func sourceAudioRepository(
        _ repository: TranscriptHistoryRepository,
        keyIdentifier: String
    ) throws -> TranscriptHistoryAudioRepository {
        try repository.makeAudioRepository(
            directory: sourceAudioDirectory,
            namespace: keyIdentifier,
            maximumRecordingBytes: Self.maximumSourceAudioBytes,
            maximumStorageBytes: Self.maximumSourceAudioStorageBytes
        )
    }

    private func synchronizeSourceAudio(
        retaining retainedRecords: [TranscriptHistoryRecord],
        repository: TranscriptHistoryRepository
    ) {
        guard FileManager.default.fileExists(atPath: sourceAudioDirectory.path) else {
            sourceAudioRecordIDs = []
            return
        }
        do {
            let audio = try sourceAudioRepository(repository, keyIdentifier: activeKeyIdentifier)
            let retainedIDs = Set(retainedRecords.map(\.id))
            let archivedNamespaces = Set(try recoveryArchiveStore.archives().map(\.keyIdentifier))
            if !archivedNamespaces.contains(activeKeyIdentifier) {
                try audio.prune(keeping: retainedIDs)
            }
            try audio.pruneObsoleteNamespaces(keeping: archivedNamespaces.union([activeKeyIdentifier]))
            let available = try audio.availableRecordIDs().intersection(retainedIDs)
            if let playingAudioRecordID, !available.contains(playingAudioRecordID) {
                stopSourceAudio()
            }
            if isUnlocked { sourceAudioRecordIDs = available }
        } catch {
            lastError = "Encrypted audio cleanup failed: " + error.localizedDescription
        }
    }

    private func recoverSourceAudio(
        from archiveRepository: TranscriptHistoryRepository,
        keyIdentifier: String,
        recordIDs: Set<UUID>,
        into repository: TranscriptHistoryRepository
    ) throws {
        guard keyIdentifier != activeKeyIdentifier,
            keyIdentifier != Self.plaintextLegacyArchiveIdentifier,
            FileManager.default.fileExists(atPath: sourceAudioDirectory.path)
        else { return }
        let archivedAudio = try sourceAudioRepository(archiveRepository, keyIdentifier: keyIdentifier)
        let activeAudio = try sourceAudioRepository(repository, keyIdentifier: activeKeyIdentifier)
        let available = try archivedAudio.availableRecordIDs().intersection(recordIDs)
        for id in available {
            guard let audio = try archivedAudio.load(for: id) else { continue }
            switch try activeAudio.store(audio, for: id) {
            case .stored:
                break
            case .alreadyStored:
                guard try activeAudio.load(for: id) != nil else {
                    throw HistorySourceAudioError.notAvailable
                }
            case .capacityExceeded:
                throw HistorySourceAudioError.capacityExceeded
            }
        }
    }

    private func recoveryKey(for archive: TranscriptHistoryRecoveryArchive) throws -> Data? {
        guard archive.keyIdentifier != Self.plaintextLegacyArchiveIdentifier else { return nil }
        SystemPromptFocusCoordinator.willBegin()
        defer { SystemPromptFocusCoordinator.didEnd() }
        return try HistoryEncryptionKeyStore.forIdentifier(archive.keyIdentifier).loadExistingKey()
    }

    private func refreshRecoverableArchiveCount() {
        recoverableArchiveCount = (try? recoveryArchiveStore.archives().count) ?? 0
    }

    private func persistActiveKeyIdentifier(_ identifier: String) throws {
        let directoryURL = activeKeyIdentifierFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try Data(identifier.utf8).write(to: activeKeyIdentifierFileURL, options: .atomic)
        HistoryEncryptionKeyStore.activate(identifier)
    }

    private func migrateLegacyHistoryIfNeeded() {
        guard let repository,
            FileManager.default.fileExists(atPath: legacyFileURL.path)
        else { return }
        do {
            let legacyRepository = TranscriptHistoryRepository(fileURL: legacyFileURL)
            let legacyRecords = try legacyRepository.load()
            let encryptedRecords = try repository.load()
            var merged = Dictionary(uniqueKeysWithValues: encryptedRecords.map { ($0.id, $0) })
            for record in legacyRecords where merged[record.id] == nil {
                merged[record.id] = record
            }
            _ = try repository.replaceAll(Array(merged.values))
            try FileManager.default.removeItem(at: legacyFileURL)
            lastError = nil
        } catch {
            lastError = "Could not migrate the previous transcript history: \(error.localizedDescription)"
        }
    }

    private func removeAllStoredHistory() {
        lock()
        do {
            let encryptedFileURL = Self.defaultEncryptedFileURL()
            if let repository {
                _ = try repository.removeAll()
            } else if FileManager.default.fileExists(atPath: encryptedFileURL.path) {
                try FileManager.default.removeItem(at: encryptedFileURL)
            }
            try recoveryArchiveStore.removeAll()
            if FileManager.default.fileExists(atPath: sourceAudioDirectory.path) {
                try FileManager.default.removeItem(at: sourceAudioDirectory)
            }
            if FileManager.default.fileExists(atPath: legacyFileURL.path) {
                try FileManager.default.removeItem(at: legacyFileURL)
            }
            canStartNewEncryptedHistory = false
            lastError = nil
            recoverableArchiveCount = 0
        } catch {
            lastError = error.localizedDescription
        }
    }

    private static func openRepository(
        keyIdentifier: String,
        allowsInteraction: Bool
    ) throws -> TranscriptHistoryRepository {
        let encryptedFileURL = defaultEncryptedFileURL()
        let keyStore = HistoryEncryptionKeyStore.forIdentifier(keyIdentifier)
        let encryptionKey: Data
        if FileManager.default.fileExists(atPath: encryptedFileURL.path) {
            encryptionKey = try keyStore.loadExistingKey(allowsInteraction: allowsInteraction)
        } else {
            encryptionKey = try keyStore.loadOrCreateKey(allowsInteraction: allowsInteraction)
        }
        return TranscriptHistoryRepository(
            fileURL: encryptedFileURL,
            encryptionKey: encryptionKey
        )
    }

    private static func applicationSupportDirectory() -> URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("VoicePanel", isDirectory: true)
    }

    private static func defaultEncryptedFileURL() -> URL {
        applicationSupportDirectory().appendingPathComponent("history.enc")
    }

    private static func defaultRecoveryDirectoryURL() -> URL {
        applicationSupportDirectory().appendingPathComponent("History Recovery", isDirectory: true)
    }

    private static func defaultActiveKeyIdentifierFileURL() -> URL {
        applicationSupportDirectory().appendingPathComponent("history.key-id")
    }

    private static func loadActiveKeyIdentifier(from fileURL: URL) -> String {
        if let data = try? Data(contentsOf: fileURL),
            let identifier = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            HistoryEncryptionKeyStore.isValidIdentifier(identifier)
        {
            return identifier
        }
        return HistoryEncryptionKeyStore.activeIdentifier()
    }
}

private enum HistoryAutomaticAccessError: LocalizedError {
    case requiresExplicitUnlock

    var errorDescription: String? {
        "History remains locked. Unlock it explicitly to resume encrypted storage."
    }
}

private enum HistorySourceAudioError: LocalizedError {
    case requiresUnlock
    case notAvailable
    case playbackFailed
    case capacityExceeded

    var errorDescription: String? {
        switch self {
        case .requiresUnlock: return "Unlock history to access source audio."
        case .notAvailable: return "Source audio is no longer available."
        case .playbackFailed: return "Source audio could not be played."
        case .capacityExceeded: return "Free encrypted audio storage before retrying history recovery."
        }
    }
}

import Foundation
import VoicePanelCore

let transcriptHistoryRepositoryChecks: [CheckCase] = [
    CheckCase(name: "History upsert persists and updates a record") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let repository = TranscriptHistoryRepository(
            fileURL: directory.appendingPathComponent("history.json")
        )
        var record = TranscriptHistoryRecord(
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100),
            text: "First",
            duration: 2,
            languageIdentifier: "ru-RU",
            engineName: "Apple Speech"
        )

        try repository.upsert(record)
        record.text = "Updated"
        record.updatedAt = Date(timeIntervalSince1970: 110)
        try repository.upsert(record)

        let loaded = try repository.load()
        try expectEqual(loaded.count, 1)
        try expectEqual(loaded[0].text, "Updated")
    },

    CheckCase(name: "History purge keeps pinned records") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let repository = TranscriptHistoryRepository(
            fileURL: directory.appendingPathComponent("history.json")
        )
        let oldDate = Date(timeIntervalSince1970: 100)
        let unpinned = TranscriptHistoryRecord(
            createdAt: oldDate,
            updatedAt: oldDate,
            text: "Expired",
            duration: 1,
            languageIdentifier: "ru-RU",
            engineName: "Apple Speech"
        )
        let pinned = TranscriptHistoryRecord(
            createdAt: oldDate,
            updatedAt: oldDate,
            text: "Pinned",
            duration: 1,
            languageIdentifier: "ru-RU",
            engineName: "Apple Speech",
            isPinned: true
        )

        try repository.upsert(unpinned)
        try repository.upsert(pinned)
        let remaining = try repository.purgeExpired(before: Date(timeIntervalSince1970: 200))

        try expectEqual(remaining.map(\.text), ["Pinned"])
    },

    CheckCase(name: "Encrypted history never writes transcript plaintext") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("history.enc")
        let key = Data((0..<32).map(UInt8.init))
        let repository = TranscriptHistoryRepository(fileURL: fileURL, encryptionKey: key)
        let secretText = "private transcript marker"
        let record = TranscriptHistoryRecord(
            text: secretText,
            duration: 2,
            languageIdentifier: "en-US",
            engineName: "Test"
        )

        try repository.upsert(record)
        let storedData = try Data(contentsOf: fileURL)
        try expect(storedData.starts(with: Data("VPH1".utf8)), "encrypted history header is missing")
        try expect(
            !storedData.contains(Data(secretText.utf8)),
            "encrypted history must not contain transcript plaintext"
        )
        let decryptedRecords = try repository.load()
        try expectEqual(decryptedRecords.count, 1)
        try expectEqual(decryptedRecords[0].id, record.id)
        try expectEqual(decryptedRecords[0].text, secretText)

        let wrongKeyRepository = TranscriptHistoryRepository(
            fileURL: fileURL,
            encryptionKey: Data(repeating: 0xFF, count: 32)
        )
        var rejectedWrongKey = false
        do {
            _ = try wrongKeyRepository.load()
        } catch {
            rejectedWrongKey = true
        }
        try expect(rejectedWrongKey, "history unexpectedly decrypted with a different key")
    },

    CheckCase(name: "Encrypted history can be erased without its previous key") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("history.enc")
        let originalRepository = TranscriptHistoryRepository(
            fileURL: fileURL,
            encryptionKey: Data(repeating: 0x11, count: 32)
        )
        try originalRepository.upsert(
            TranscriptHistoryRecord(
                text: "old encrypted transcript",
                duration: 1,
                languageIdentifier: "en-US",
                engineName: "Test"
            )
        )

        let replacementRepository = TranscriptHistoryRepository(
            fileURL: fileURL,
            encryptionKey: Data(repeating: 0x22, count: 32)
        )
        try replacementRepository.removeAll()
        let replacementRecords = try replacementRepository.load()
        try expectEqual(replacementRecords, [])
    },

    CheckCase(name: "History reset archives the encrypted file with its key identifier") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("history.enc")
        let archiveStore = TranscriptHistoryRecoveryArchiveStore(
            directoryURL: directory.appendingPathComponent("Recovery", isDirectory: true)
        )
        let encryptedBytes = Data("VPH1-encrypted-payload".utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encryptedBytes.write(to: sourceURL)

        let archive = try archiveStore.archive(
            fileAt: sourceURL,
            keyIdentifier: "legacy-v1",
            now: Date(timeIntervalSince1970: 500)
        )
        try expect(archive != nil, "existing encrypted history was not archived")
        try expect(
            !FileManager.default.fileExists(atPath: sourceURL.path),
            "active history file remained after archival"
        )
        var archives = try archiveStore.archives()
        try expectEqual(archives.count, 1)
        try expectEqual(archives[0].keyIdentifier, "legacy-v1")
        let archivedBytes = try Data(contentsOf: archiveStore.fileURL(for: archives[0]))
        try expectEqual(archivedBytes, encryptedBytes)

        try Data("VPH1-newer-encrypted-payload".utf8).write(to: sourceURL)
        _ = try archiveStore.archive(
            fileAt: sourceURL,
            keyIdentifier: "rotated-key-id",
            now: Date(timeIntervalSince1970: 600)
        )
        archives = try archiveStore.archives()
        try expectEqual(archives.count, 2)
        try expect(
            archives.contains(where: { $0.keyIdentifier == "legacy-v1" })
                && archives.contains(where: { $0.keyIdentifier == "rotated-key-id" }),
            "a later key rotation replaced an earlier recovery reference"
        )

        for archive in archives {
            try archiveStore.remove(archive)
        }
        let remainingArchives = try archiveStore.archives()
        try expectEqual(remainingArchives, [])
    },

    CheckCase(name: "Recovered history merges without replacing newer current edits") {
        let sharedID = UUID()
        let current = TranscriptHistoryRecord(
            id: sharedID,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 300),
            text: "current edit",
            duration: 1,
            languageIdentifier: "en-US",
            engineName: "Current"
        )
        let olderRecoveredCopy = TranscriptHistoryRecord(
            id: sharedID,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 200),
            text: "older recovered edit",
            duration: 1,
            languageIdentifier: "en-US",
            engineName: "Previous"
        )
        let recoveredOnly = TranscriptHistoryRecord(
            createdAt: Date(timeIntervalSince1970: 400),
            updatedAt: Date(timeIntervalSince1970: 400),
            text: "recovered transcript",
            duration: 2,
            languageIdentifier: "ru-RU",
            engineName: "Previous"
        )

        let merged = TranscriptHistoryMergePolicy.merge([
            [current],
            [olderRecoveredCopy, recoveredOnly],
        ])
        try expectEqual(merged.count, 2)
        try expectEqual(merged.first(where: { $0.id == sharedID })?.text, "current edit")
        try expect(merged.contains(where: { $0.id == recoveredOnly.id }), "recovered record is missing")
    },
    CheckCase(name: "History cache notices an external atomic replacement") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("history.json")
        let firstRepository = TranscriptHistoryRepository(fileURL: fileURL)
        let secondRepository = TranscriptHistoryRepository(fileURL: fileURL)
        try firstRepository.upsert(
            TranscriptHistoryRecord(
                text: "First",
                duration: 1,
                languageIdentifier: "en-US",
                engineName: "Test"
            )
        )
        _ = try firstRepository.load()
        try secondRepository.upsert(
            TranscriptHistoryRecord(
                text: "Second",
                duration: 1,
                languageIdentifier: "en-US",
                engineName: "Test"
            )
        )

        let reloadedCount = try firstRepository.load().count
        try expectEqual(reloadedCount, 2)

        try FileManager.default.removeItem(at: fileURL)
        let countAfterExternalRemoval = try firstRepository.load().count
        try expectEqual(countAfterExternalRemoval, 0)
    },

    CheckCase(name: "History audio is encrypted, authenticated and immutable") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = Data(repeating: 42, count: 32)
        let repository = try TranscriptHistoryAudioRepository(
            directory: directory, key: key, maximumRecordingBytes: 1024, maximumStorageBytes: 4096
        )
        let id = UUID()
        let audio = Data("synthetic private audio marker".utf8)
        let stored = try repository.store(audio, for: id)
        try expectEqual(stored, .stored)
        let url = directory.appendingPathComponent(id.uuidString.lowercased() + ".vpa")
        let ciphertext = try Data(contentsOf: url)
        try expect(!ciphertext.contains(audio), "audio must not appear in plaintext")
        let reopened = try TranscriptHistoryAudioRepository(
            directory: directory, key: key, maximumRecordingBytes: 1024, maximumStorageBytes: 4096
        )
        let original = try reopened.load(for: id)
        try expectEqual(original, audio)
        let duplicate = try reopened.store(Data([1, 2, 3]), for: id)
        try expectEqual(duplicate, .alreadyStored)
        let unchanged = try Data(contentsOf: url)
        try expectEqual(unchanged, ciphertext)

        let wrongKey = try TranscriptHistoryAudioRepository(
            directory: directory, key: Data(repeating: 43, count: 32),
            maximumRecordingBytes: 1024, maximumStorageBytes: 4096
        )
        var rejected = false
        do {
            _ = try wrongKey.load(for: id)
        } catch {
            rejected = true
        }
        try expect(rejected, "wrong key must fail authentication")

        let otherID = UUID()
        let otherURL = directory.appendingPathComponent(otherID.uuidString.lowercased() + ".vpa")
        try ciphertext.write(to: otherURL)
        rejected = false
        do {
            _ = try reopened.load(for: otherID)
        } catch {
            rejected = true
        }
        try expect(rejected, "record identity must be authenticated")

        var damaged = ciphertext
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: url)
        rejected = false
        do {
            _ = try reopened.load(for: id)
        } catch {
            rejected = true
        }
        try expect(rejected, "tampered ciphertext must be rejected")
    },
    CheckCase(name: "History audio respects recording and storage limits and prunes expired records") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try TranscriptHistoryAudioRepository(
            directory: directory, key: Data(repeating: 42, count: 32),
            maximumRecordingBytes: 32, maximumStorageBytes: 100
        )
        let first = UUID()
        let second = UUID()
        let audio = Data(repeating: 7, count: 32)
        let oversized = try repository.store(Data(repeating: 7, count: 33), for: first)
        try expectEqual(oversized, .capacityExceeded)
        let stored = try repository.store(audio, for: first)
        try expectEqual(stored, .stored)
        let overCapacity = try repository.store(audio, for: second)
        try expectEqual(overCapacity, .capacityExceeded)
        let missing = try repository.load(for: second)
        try expectEqual(missing, nil)
        try repository.prune(keeping: [first])
        let retained = try repository.load(for: first)
        try expectEqual(retained, audio)
        try repository.prune(keeping: [])
        let expired = try repository.load(for: first)
        try expectEqual(expired, nil)
        let storedAfterPrune = try repository.store(audio, for: second)
        try expectEqual(storedAfterPrune, .stored)
    },

    CheckCase(name: "History audio PCM encodes bounded playback data and decodes the original samples") {
        let input: [Float] = [-1, -0.5, 0, 0.5, 1, .nan]
        let encoded = HistoryAudioPCM.encode(samples: input, maximumBytes: 56)
        guard let encoded else { throw CheckFailure(description: "missing WAV") }
        try expectEqual(encoded.count, 56)
        let decoded = HistoryAudioPCM.decode(encoded)
        guard let decoded else { throw CheckFailure(description: "invalid WAV") }
        try expectEqual(decoded, [-1, -0.5, 0, 0.5, Float(32_767) / 32_768, 0])
        try expectEqual(HistoryAudioPCM.encode(samples: input, maximumBytes: 55), nil)
        var malformed = encoded
        malformed[22] = 2
        try expectEqual(HistoryAudioPCM.decode(malformed), nil)
        try expectEqual(HistoryAudioPCM.decode(Data(encoded.dropLast())), nil)
    },
    CheckCase(name: "History audio capture is bounded and ignores late or discarded callbacks") {
        let capture = HistoryAudioCaptureBuffer(maximumBytes: 52)
        capture.append(samples: [0, 0.5], sampleRate: 16_000)
        capture.append(samples: [-0.5, 0], sampleRate: 16_000)
        guard let audio = capture.finish() else {
            throw CheckFailure(description: "missing completed recording")
        }
        try expectEqual(HistoryAudioPCM.decode(audio), [0, 0.5, -0.5, 0])
        capture.append(samples: [1], sampleRate: 16_000)
        try expectEqual(capture.finish(), nil)

        let overflow = HistoryAudioCaptureBuffer(maximumBytes: 48)
        overflow.append(samples: [0, 0.5], sampleRate: 16_000)
        overflow.append(samples: [-0.5], sampleRate: 16_000)
        try expectEqual(overflow.finish(), nil)

        let cancelled = HistoryAudioCaptureBuffer(maximumBytes: 52)
        cancelled.append(samples: [0, 0.5], sampleRate: 16_000)
        cancelled.discard()
        cancelled.append(samples: [1], sampleRate: 16_000)
        try expectEqual(cancelled.finish(), nil)
    },
    CheckCase(name: "History audio capture preserves streaming resampling across input buffers") {
        let capture = HistoryAudioCaptureBuffer(maximumBytes: 1024)
        capture.append(samples: [0, 0.5], sampleRate: 8_000)
        capture.append(samples: [-0.5, 0], sampleRate: 8_000)
        guard let audio = capture.finish() else {
            throw CheckFailure(description: "missing resampled recording")
        }
        var reference = StreamingLinearAudioResampler(targetSampleRate: 16_000)
        let expected = reference.process(samples: [0, 0.5, -0.5, 0], from: 8_000)
        let expectedAudio = HistoryAudioPCM.encode(samples: expected, maximumBytes: 1024)
        try expectEqual(HistoryAudioPCM.decode(audio), expectedAudio.flatMap(HistoryAudioPCM.decode))
    },

    CheckCase(name: "History audio key rotation preserves archived audio and shares one storage cap") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audioDirectory = directory.appendingPathComponent("audio", isDirectory: true)
        let oldHistory = TranscriptHistoryRepository(
            fileURL: directory.appendingPathComponent("old.enc"),
            encryptionKey: Data(repeating: 1, count: 32)
        )
        let newHistory = TranscriptHistoryRepository(
            fileURL: directory.appendingPathComponent("new.enc"),
            encryptionKey: Data(repeating: 2, count: 32)
        )
        let oldAudio = try oldHistory.makeAudioRepository(
            directory: audioDirectory, namespace: "old",
            maximumRecordingBytes: 32, maximumStorageBytes: 200
        )
        let newAudio = try newHistory.makeAudioRepository(
            directory: audioDirectory, namespace: "new",
            maximumRecordingBytes: 32, maximumStorageBytes: 200
        )
        let audio = Data(repeating: 7, count: 32)
        let id = UUID()
        let stored = try oldAudio.store(audio, for: id)
        try expectEqual(stored, .stored)
        try newAudio.prune(keeping: [])
        let archived = try oldAudio.load(for: id)
        try expectEqual(archived, audio)
        let newIDs = try newAudio.availableRecordIDs()
        try expectEqual(newIDs, [])
        let copied = try newAudio.store(audio, for: id)
        try expectEqual(copied, .stored)
        let rejected = try newAudio.store(audio, for: UUID())
        try expectEqual(rejected, .capacityExceeded)
        try newAudio.pruneObsoleteNamespaces(keeping: ["new", "old"])
        let retainedArchive = try oldAudio.availableRecordIDs()
        try expectEqual(retainedArchive, [id])
        try newAudio.pruneObsoleteNamespaces(keeping: ["new"])
        let removedArchive = try oldAudio.availableRecordIDs()
        try expectEqual(removedArchive, [])
        let recovered = try newAudio.load(for: id)
        try expectEqual(recovered, audio)
    },
    CheckCase(name: "Plaintext legacy history cannot create an audio encryption store") {
        let repository = TranscriptHistoryRepository(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        var rejected = false
        do {
            _ = try repository.makeAudioRepository(
                directory: FileManager.default.temporaryDirectory, namespace: "legacy",
                maximumRecordingBytes: 32, maximumStorageBytes: 200
            )
        } catch {
            rejected = true
        }
        try expect(rejected, "audio retention must require encrypted history")
    },

    CheckCase(name: "History audio recovery does not require double the retained storage") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldAudio = try TranscriptHistoryAudioRepository(
            directory: directory, namespace: "old", key: Data(repeating: 1, count: 32),
            maximumRecordingBytes: 32, maximumStorageBytes: 100
        )
        let newAudio = try TranscriptHistoryAudioRepository(
            directory: directory, namespace: "new", key: Data(repeating: 2, count: 32),
            maximumRecordingBytes: 32, maximumStorageBytes: 100
        )
        let audio = Data(repeating: 7, count: 32)
        let id = UUID()
        let stored = try oldAudio.store(audio, for: id)
        try expectEqual(stored, .stored)
        let migrated = try newAudio.recover(from: oldAudio, for: id)
        try expectEqual(migrated, .stored)
        let oldCopy = try oldAudio.load(for: id)
        try expectEqual(oldCopy, nil)
        let newCopy = try newAudio.load(for: id)
        try expectEqual(newCopy, audio)
    },
    CheckCase(name: "History audio write failure does not alter an unrelated file") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let occupied = directory.appendingPathComponent("audio")
        let marker = Data("existing file".utf8)
        try marker.write(to: occupied)
        let repository = try TranscriptHistoryAudioRepository(
            directory: occupied, key: Data(repeating: 42, count: 32),
            maximumRecordingBytes: 32, maximumStorageBytes: 100
        )
        var rejected = false
        do {
            _ = try repository.store(Data(repeating: 7, count: 32), for: UUID())
        } catch {
            rejected = true
        }
        try expect(rejected, "write must fail instead of overwriting a non-directory")
        let unchanged = try Data(contentsOf: occupied)
        try expectEqual(unchanged, marker)
    },
    CheckCase(name: "History retry preserves original text and tracks raw text and model metadata") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = TranscriptHistoryRepository(
            fileURL: directory.appendingPathComponent("history.enc"),
            encryptionKey: Data(repeating: 42, count: 32)
        )
        let original = TranscriptHistoryRecord(
            text: "original final", duration: 1, languageIdentifier: "en-US",
            engineName: "Original", rawText: "original raw",
            modelIdentifier: "model-a", profileIdentifier: "recommended"
        )
        let retry = TranscriptHistoryRecord(
            text: "retry final", duration: 1, languageIdentifier: "en-US",
            engineName: "Retry", rawText: "retry raw",
            modelIdentifier: "model-b", profileIdentifier: "custom",
            sourceHistoryRecordID: original.id
        )
        try repository.upsert(original)
        try repository.upsert(retry)
        let loaded = try repository.load()
        try expectEqual(loaded.count, 2)
        try expectEqual(loaded.first(where: { $0.id == original.id })?.text, "original final")
        try expectEqual(loaded.first(where: { $0.id == retry.id })?.rawText, "retry raw")
        try expectEqual(loaded.first(where: { $0.id == retry.id })?.modelIdentifier, "model-b")
        try expectEqual(loaded.first(where: { $0.id == retry.id })?.profileIdentifier, "custom")
        try expectEqual(loaded.first(where: { $0.id == retry.id })?.sourceHistoryRecordID, original.id)
    },
    CheckCase(name: "History retry suppresses partial checkpoints, cancellation and failed final results") {
        let sourceID = UUID()
        try expect(
            !TranscriptHistoryRetryPolicy.shouldPersist(
                sourceHistoryRecordID: sourceID, isFinalResult: false, failedChunkCount: 0
            ), "a retry checkpoint must not create another history entry"
        )
        try expect(
            !TranscriptHistoryRetryPolicy.shouldPersist(
                sourceHistoryRecordID: sourceID, isFinalResult: true, failedChunkCount: 1
            ), "a partial failed retry must not be persisted"
        )
        try expect(
            TranscriptHistoryRetryPolicy.shouldPersist(
                sourceHistoryRecordID: sourceID, isFinalResult: true, failedChunkCount: 0
            ), "a successful retry must create a new history entry"
        )
        try expect(
            TranscriptHistoryRetryPolicy.shouldPersist(
                sourceHistoryRecordID: nil, isFinalResult: false, failedChunkCount: 1
            ), "ordinary recording recovery must remain unchanged"
        )
    },
    CheckCase(name: "History records without audio metadata remain compatible") {
        let legacy = """
            {
                "id": "00000000-0000-0000-0000-000000000001",
                "createdAt": "2026-01-01T00:00:00Z",
                "updatedAt": "2026-01-01T00:00:00Z",
                "text": "old transcript",
                "duration": 1.0,
                "languageIdentifier": "en-US",
                "engineName": "Original",
                "isPinned": false
            }
            """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(TranscriptHistoryRecord.self, from: Data(legacy.utf8))
        try expectEqual(record.text, "old transcript")
        try expectEqual(record.rawText, nil)
        try expectEqual(record.modelIdentifier, nil)
        try expectEqual(record.profileIdentifier, nil)
        try expectEqual(record.sourceHistoryRecordID, nil)
    },

    CheckCase(name: "History audio recovery never removes a conflicting archived recording") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldAudio = try TranscriptHistoryAudioRepository(
            directory: directory, namespace: "old", key: Data(repeating: 1, count: 32),
            maximumRecordingBytes: 32, maximumStorageBytes: 200
        )
        let newAudio = try TranscriptHistoryAudioRepository(
            directory: directory, namespace: "new", key: Data(repeating: 2, count: 32),
            maximumRecordingBytes: 32, maximumStorageBytes: 200
        )
        let id = UUID()
        let archived = Data([1, 2, 3])
        let conflicting = Data([4, 5, 6])
        _ = try oldAudio.store(archived, for: id)
        _ = try newAudio.store(conflicting, for: id)
        var rejected = false
        do {
            _ = try newAudio.recover(from: oldAudio, for: id)
        } catch TranscriptHistoryAudioRepository.StorageError.invalidPayload {
            rejected = true
        }
        try expect(rejected, "conflicting audio cannot be silently discarded")
        let oldCopy = try oldAudio.load(for: id)
        let newCopy = try newAudio.load(for: id)
        try expectEqual(oldCopy, archived)
        try expectEqual(newCopy, conflicting)

        try newAudio.prune(keeping: [])
        _ = try newAudio.store(archived, for: id)
        let recovered = try newAudio.recover(from: oldAudio, for: id)
        try expectEqual(recovered, .alreadyStored)
        let removedArchive = try oldAudio.load(for: id)
        let preserved = try newAudio.load(for: id)
        try expectEqual(removedArchive, nil)
        try expectEqual(preserved, archived)
    },
]

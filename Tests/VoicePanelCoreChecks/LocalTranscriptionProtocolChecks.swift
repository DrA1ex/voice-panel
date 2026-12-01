import Foundation
import VoicePanelCore

let localTranscriptionProtocolChecks: [CheckCase] = [
    CheckCase(name: "Local transcription authenticates framed requests before admission") {
        let token = LocalTranscriptionProtocol.makeCredential()
        let otherToken = LocalTranscriptionProtocol.makeCredential()
        try expectEqual(token.utf8.count, 64)
        try expect(!LocalTranscriptionProtocol.credentialMatches(token, expected: otherToken), "wrong token accepted")
        let request = LocalTranscriptionRequest(
            credential: token, command: .submit, requestID: UUID(), filePath: "/tmp/example.wav"
        )
        let frame = try LocalTranscriptionProtocol.encodeFrame(
            request, maximumBytes: LocalTranscriptionProtocol.maximumRequestBytes
        )
        let length = try LocalTranscriptionProtocol.payloadLength(
            header: Data(frame.prefix(4)), maximumBytes: LocalTranscriptionProtocol.maximumRequestBytes
        )
        let payload = Data(frame.dropFirst(4))
        try expectEqual(length, payload.count)
        let decoded = try LocalTranscriptionProtocol.decodeRequest(payload: payload, credential: token)
        try expectEqual(decoded, request)
        var rejected = false
        do {
            _ = try LocalTranscriptionProtocol.decodeRequest(payload: payload, credential: otherToken)
        } catch LocalTranscriptionProtocol.ProtocolError.unauthorized {
            rejected = true
        }
        try expect(rejected, "unauthenticated requests must not be accepted")
    },
    CheckCase(name: "Local transcription rejects oversized and malformed requests") {
        for header in [Data([0, 0, 0, 0]), Data([0, 0, 64, 1]), Data([0, 0, 0])] {
            var rejected = false
            do {
                _ = try LocalTranscriptionProtocol.payloadLength(
                    header: header, maximumBytes: LocalTranscriptionProtocol.maximumRequestBytes
                )
            } catch LocalTranscriptionProtocol.ProtocolError.invalidFrame {
                rejected = true
            }
            try expect(rejected, "invalid length was accepted")
        }
        let token = LocalTranscriptionProtocol.makeCredential()
        for request in [
            LocalTranscriptionRequest(credential: token, command: .submit, requestID: UUID(), filePath: "relative.wav"),
            LocalTranscriptionRequest(credential: token, command: .submit, requestID: UUID(), filePath: "/bad\0.wav"),
            LocalTranscriptionRequest(credential: token, command: .cancel, requestID: UUID(), filePath: "/tmp/file"),
        ] {
            var rejected = false
            do {
                let payload = try JSONEncoder().encode(request)
                _ = try LocalTranscriptionProtocol.decodeRequest(payload: payload, credential: token)
            } catch LocalTranscriptionProtocol.ProtocolError.invalidRequest {
                rejected = true
            }
            try expect(rejected, "invalid command fields were accepted")
        }
    },
    CheckCase(name: "Local transcription admits one owner and holds admission through cancellation") {
        var gate = LocalTranscriptionJobGate()
        let first = UUID()
        let second = UUID()
        try expectEqual(gate.admit(id: first, engineAvailable: false).status, .busy)
        try expectEqual(gate.admit(id: first, engineAvailable: true).status, .accepted)
        try expectEqual(gate.admit(id: first, engineAvailable: false).status, .running)
        try expectEqual(gate.admit(id: second, engineAvailable: true).status, .busy)
        let wrongCancel = gate.cancel(id: second)
        try expectEqual(wrongCancel.response.status, .notFound)
        try expect(!wrongCancel.shouldCancelEngine, "unrelated job must not cancel the engine")
        let cancel = gate.cancel(id: first)
        try expect(cancel.shouldCancelEngine, "active job must request cancellation")
        try expectEqual(cancel.response.status, .cancelling)
        try expect(!gate.cancel(id: first).shouldCancelEngine, "duplicate cancellation must not be sent")
        try expectEqual(gate.admit(id: second, engineAvailable: true).status, .busy)
        try expect(!gate.finish(id: second, outcome: .completed("stale")), "stale result must be ignored")
        try expect(gate.finish(id: first, outcome: .completed("late result")), "active completion was lost")
        let cancelled = gate.status(id: first)
        try expectEqual(cancelled.status, .cancelled)
        try expectEqual(cancelled.text, nil)
        try expectEqual(gate.admit(id: second, engineAvailable: true).status, .accepted)
    },
    CheckCase(name: "Local transcription results expire, are bounded and clear on disable") {
        var gate = LocalTranscriptionJobGate()
        let now = Date(timeIntervalSince1970: 100)
        let id = UUID()
        _ = gate.admit(id: id, engineAvailable: true, now: now)
        _ = gate.finish(id: id, outcome: .completed("private text"), now: now)
        try expectEqual(gate.status(id: id, now: now).text, "private text")
        try expectEqual(gate.admit(id: id, engineAvailable: true, now: now).status, .completed)
        try expectEqual(gate.status(id: id, now: now.addingTimeInterval(60)).status, .notFound)

        let oversized = UUID()
        _ = gate.admit(id: oversized, engineAvailable: true, now: now)
        _ = gate.finish(
            id: oversized,
            outcome: .completed(String(repeating: "x", count: LocalTranscriptionProtocol.maximumResultTextBytes + 1)),
            now: now
        )
        let result = gate.status(id: oversized, now: now)
        try expectEqual(result.status, .failed)
        try expectEqual(result.text, nil)

        var ids: [UUID] = []
        for _ in 0..<5 {
            let id = UUID()
            ids.append(id)
            _ = gate.admit(id: id, engineAvailable: true, now: now)
            _ = gate.finish(id: id, outcome: .completed("private text"), now: now)
        }
        try expectEqual(gate.status(id: ids[0], now: now).status, .notFound)
        try expectEqual(gate.status(id: ids[4], now: now).status, .completed)
        gate.clearTerminalResults()
        try expectEqual(gate.status(id: ids[4], now: now).status, .notFound)
    },
    CheckCase(name: "Local transcription input accepts only bounded regular files") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("audio.wav")
        let symlink = directory.appendingPathComponent("link.wav")
        let empty = directory.appendingPathComponent("empty.wav")
        try Data([1, 2, 3]).write(to: file)
        try Data().write(to: empty)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        try expectEqual(LocalTranscriptionInput.fileURL(path: file.path, maximumBytes: 3), file)
        try expectEqual(LocalTranscriptionInput.fileURL(path: file.path, maximumBytes: 2), nil)
        try expectEqual(LocalTranscriptionInput.fileURL(path: symlink.path), nil)
        try expectEqual(LocalTranscriptionInput.fileURL(path: directory.path), nil)
        try expectEqual(LocalTranscriptionInput.fileURL(path: empty.path), nil)
        try expectEqual(LocalTranscriptionInput.fileURL(path: "relative.wav"), nil)
    },
    CheckCase(name: "Disabling local transcription retires active admission and discards late private text") {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let token = LocalTranscriptionProtocol.makeCredential()
        let id = UUID()
        let request = LocalTranscriptionRequest(
            credential: token, command: .submit, requestID: id, filePath: file.path
        )
        var handler = LocalTranscriptionRequestHandler()
        try expectEqual(handler.handle(request, engineAvailable: false).status, .busy)
        try expectEqual(handler.handle(request, engineAvailable: true).status, .accepted)
        try expectEqual(handler.activeRequestID, id)
        try expectEqual(handler.disable(), id)
        try expectEqual(handler.disable(), nil)
        try expectEqual(handler.activeRequestID, id)
        try expect(handler.finish(id: id, outcome: .completed("private late result")), "lost termination")
        try expectEqual(handler.activeRequestID, nil)
        let status = handler.handle(
            LocalTranscriptionRequest(credential: token, command: .status, requestID: id),
            engineAvailable: true
        )
        try expectEqual(status.text, nil)
        try expectEqual(handler.handle(request, engineAvailable: true).status, .failed)
    },
]

#if os(macOS)
    import Darwin

    private final class SocketHandlerCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    let localTranscriptionSocketChecks: [CheckCase] = [
        CheckCase(name: "Local transcription Unix socket requires a credential and an exclusive private listener") {
            let directory = URL(fileURLWithPath: "/tmp/vp-api-\(UUID().uuidString.prefix(12))", isDirectory: true)
            let location = LocalTranscriptionSocketLocation(directory: directory)
            let counter = SocketHandlerCounter()
            let server = try LocalTranscriptionSocketServer(location: location) { request in
                counter.increment()
                return LocalTranscriptionResponse(status: .accepted, requestID: request.requestID)
            }
            defer {
                server.stop()
                // Server cleanup is asynchronous. Do not remove its lock or
                // directory while the cancellation handler may still own them.
                let timeout = Date().addingTimeInterval(4)
                while FileManager.default.fileExists(atPath: location.socket.path), Date() < timeout {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                try? FileManager.default.removeItem(at: directory)
            }
            let token = try LocalTranscriptionSocketClient.credential(at: location)
            let id = UUID()
            let invalid = LocalTranscriptionRequest(
                credential: LocalTranscriptionProtocol.makeCredential(), command: .status, requestID: id
            )
            let rejected = try LocalTranscriptionSocketClient.exchange(invalid, at: location)
            try expectEqual(rejected.status, .unauthorized)
            try expectEqual(counter.count, 0)

            let valid = LocalTranscriptionRequest(credential: token, command: .status, requestID: id)
            let accepted = try LocalTranscriptionSocketClient.exchange(valid, at: location)
            try expectEqual(accepted.status, .accepted)
            try expectEqual(accepted.requestID, id)
            try expectEqual(counter.count, 1)

            var secondRejected = false
            do {
                let second = try LocalTranscriptionSocketServer(location: location) { request in
                    LocalTranscriptionResponse(status: .failed, requestID: request.requestID)
                }
                second.stop()
            } catch {
                secondRejected = true
            }
            try expect(secondRejected, "second listener must not replace the first")

            try expect(chmod(location.credential.path, 0o644) == 0, "could not change fixture permission")
            var unsafeCredentialRejected = false
            do {
                _ = try LocalTranscriptionSocketClient.credential(at: location)
            } catch {
                unsafeCredentialRejected = true
            }
            try expect(unsafeCredentialRejected, "non-private credential was accepted")
            _ = chmod(location.credential.path, 0o600)
        },
        CheckCase(name: "Local transcription refuses an unsafe runtime directory") {
            let directory = URL(fileURLWithPath: "/tmp/vp-api-\(UUID().uuidString.prefix(12))", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            try expect(chmod(directory.path, 0o755) == 0, "could not change fixture permission")
            var rejected = false
            do {
                let server = try LocalTranscriptionSocketServer(
                    location: LocalTranscriptionSocketLocation(directory: directory)
                ) { request in
                    LocalTranscriptionResponse(status: .failed, requestID: request.requestID)
                }
                server.stop()
            } catch LocalTranscriptionSocketError.unsafePath {
                rejected = true
            }
            try expect(rejected, "listener accepted a publicly traversable directory")
        },
    ]
#else
    let localTranscriptionSocketChecks: [CheckCase] = []
#endif

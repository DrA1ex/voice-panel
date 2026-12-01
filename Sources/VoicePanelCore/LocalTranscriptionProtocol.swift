import Foundation

public enum LocalTranscriptionCommand: String, Codable, Sendable {
    case submit
    case status
    case cancel
}

public struct LocalTranscriptionRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let credential: String
    public let command: LocalTranscriptionCommand
    public let requestID: UUID
    public let filePath: String?

    public init(
        credential: String,
        command: LocalTranscriptionCommand,
        requestID: UUID,
        filePath: String? = nil
    ) {
        version = LocalTranscriptionProtocol.version
        self.credential = credential
        self.command = command
        self.requestID = requestID
        self.filePath = filePath
    }
}

public enum LocalTranscriptionStatus: String, Codable, Sendable {
    case accepted
    case running
    case cancelling
    case completed
    case cancelled
    case failed
    case busy
    case unauthorized
    case invalidRequest
    case notFound
}

public struct LocalTranscriptionResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let status: LocalTranscriptionStatus
    public let requestID: UUID?
    public let text: String?
    public let message: String?

    public init(
        status: LocalTranscriptionStatus,
        requestID: UUID? = nil,
        text: String? = nil,
        message: String? = nil
    ) {
        version = LocalTranscriptionProtocol.version
        self.status = status
        self.requestID = requestID
        self.text = text
        self.message = message
    }
}

public enum LocalTranscriptionProtocol {
    public static let version = 1
    public static let maximumRequestBytes = 16 * 1024
    public static let maximumResponseBytes = 4 * 1024 * 1024
    // JSON escaping can expand a string by six times (control characters).
    public static let maximumResultTextBytes = 512 * 1024
    public static let maximumFilePathBytes = 4_096
    public static let maximumFileBytes = 128 * 1024 * 1024
    public static let maximumDecodedSamples = 16_000 * 60 * 30

    public enum ProtocolError: Error, Equatable {
        case invalidFrame
        case invalidRequest
        case unauthorized
    }

    /// The Swift system random generator supplies cryptographically secure bytes.
    /// The transport stores this credential in a private, owner-only file.
    public static func makeCredential() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
    }

    public static func credentialMatches(_ candidate: String, expected: String) -> Bool {
        let expectedBytes = Array(expected.utf8)
        let candidateBytes = Array(candidate.utf8)
        guard expectedBytes.count == 64, candidateBytes.count == expectedBytes.count else { return false }
        var difference: UInt8 = 0
        for index in expectedBytes.indices {
            difference |= expectedBytes[index] ^ candidateBytes[index]
        }
        return difference == 0
    }

    /// The transport checks this length before allocating or reading a payload.
    public static func payloadLength(header: Data, maximumBytes: Int) throws -> Int {
        guard header.count == 4, maximumBytes > 0 else { throw ProtocolError.invalidFrame }
        let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0, Int(length) <= maximumBytes else { throw ProtocolError.invalidFrame }
        return Int(length)
    }

    public static func encodeFrame<T: Encodable>(_ value: T, maximumBytes: Int) throws -> Data {
        let payload = try JSONEncoder().encode(value)
        guard !payload.isEmpty, maximumBytes > 0,
            payload.count <= maximumBytes, payload.count <= Int(UInt32.max)
        else { throw ProtocolError.invalidFrame }
        var length = UInt32(payload.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + payload
    }

    public static func decodeRequest(payload: Data, credential: String) throws -> LocalTranscriptionRequest {
        guard !payload.isEmpty, payload.count <= maximumRequestBytes else {
            throw ProtocolError.invalidFrame
        }
        guard let request = try? JSONDecoder().decode(LocalTranscriptionRequest.self, from: payload) else {
            throw ProtocolError.invalidRequest
        }
        guard credentialMatches(request.credential, expected: credential) else {
            throw ProtocolError.unauthorized
        }
        guard request.version == version else { throw ProtocolError.invalidRequest }
        switch request.command {
        case .submit:
            guard let path = request.filePath,
                path.hasPrefix("/"), path.utf8.count <= maximumFilePathBytes,
                !path.utf8.contains(0)
            else { throw ProtocolError.invalidRequest }
        case .status, .cancel:
            guard request.filePath == nil else { throw ProtocolError.invalidRequest }
        }
        return request
    }
}

/// Check local file metadata before handing the input to the coordinator.
/// The decoder still independently enforces the decoded-sample limit.
public enum LocalTranscriptionInput {
    public static func fileURL(
        path: String,
        maximumBytes: Int = LocalTranscriptionProtocol.maximumFileBytes
    ) -> URL? {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
            path.utf8.count <= LocalTranscriptionProtocol.maximumFilePathBytes,
            maximumBytes > 0
        else { return nil }

        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? NSNumber,
            size.int64Value > 0, size.int64Value <= Int64(maximumBytes)
        else { return nil }
        return url
    }
}

public enum LocalTranscriptionOutcome: Equatable, Sendable {
    case completed(String)
    case failed
    case cancelled
}

/// A single owner (the app's main-actor service) serializes mutations. A cancel
/// request does not release admission until the coordinator reports termination.
public struct LocalTranscriptionJobGate: Sendable {
    public struct Cancellation: Equatable, Sendable {
        public let response: LocalTranscriptionResponse
        public let shouldCancelEngine: Bool
    }

    private struct ActiveJob: Sendable {
        let id: UUID
        var cancelling = false
    }

    private struct TerminalJob: Sendable {
        let response: LocalTranscriptionResponse
        let expiresAt: Date
    }

    private var active: ActiveJob?
    private var terminal: [TerminalJob] = []
    private static let maximumTerminalJobs = 4
    private static let resultLifetime: TimeInterval = 60

    public init() {}

    public var activeRequestID: UUID? { active?.id }

    public mutating func admit(id: UUID, engineAvailable: Bool, now: Date = Date()) -> LocalTranscriptionResponse {
        prune(now: now)
        if let existing = existingResponse(id: id) { return existing }
        guard active == nil, engineAvailable else {
            return LocalTranscriptionResponse(status: .busy, requestID: id)
        }
        active = ActiveJob(id: id)
        return LocalTranscriptionResponse(status: .accepted, requestID: id)
    }

    public mutating func status(id: UUID, now: Date = Date()) -> LocalTranscriptionResponse {
        prune(now: now)
        return existingResponse(id: id) ?? LocalTranscriptionResponse(status: .notFound, requestID: id)
    }

    public mutating func cancel(id: UUID, now: Date = Date()) -> Cancellation {
        prune(now: now)
        guard var job = active, job.id == id else {
            return Cancellation(
                response: existingResponse(id: id) ?? LocalTranscriptionResponse(status: .notFound, requestID: id),
                shouldCancelEngine: false
            )
        }
        let shouldCancel = !job.cancelling
        job.cancelling = true
        active = job
        return Cancellation(
            response: LocalTranscriptionResponse(status: .cancelling, requestID: id),
            shouldCancelEngine: shouldCancel
        )
    }

    @discardableResult
    public mutating func finish(
        id: UUID,
        outcome: LocalTranscriptionOutcome,
        now: Date = Date()
    ) -> Bool {
        guard let job = active, job.id == id else { return false }
        active = nil
        prune(now: now)

        let response: LocalTranscriptionResponse
        if job.cancelling || outcome == .cancelled {
            response = LocalTranscriptionResponse(status: .cancelled, requestID: id)
        } else {
            switch outcome {
            case .completed(let text) where text.utf8.count <= LocalTranscriptionProtocol.maximumResultTextBytes:
                response = LocalTranscriptionResponse(status: .completed, requestID: id, text: text)
            case .completed:
                response = LocalTranscriptionResponse(
                    status: .failed, requestID: id, message: "Transcription result exceeds the response limit."
                )
            case .failed, .cancelled:
                response = LocalTranscriptionResponse(status: .failed, requestID: id)
            }
        }
        terminal.append(TerminalJob(response: response, expiresAt: now.addingTimeInterval(Self.resultLifetime)))
        if terminal.count > Self.maximumTerminalJobs {
            terminal.removeFirst(terminal.count - Self.maximumTerminalJobs)
        }
        return true
    }

    public mutating func prune(now: Date = Date()) {
        terminal.removeAll { $0.expiresAt <= now }
    }

    /// Disabling the service clears retained text. The coordinator must already
    /// have acknowledged cancellation before resetting an active gate.
    public mutating func clearTerminalResults() {
        terminal.removeAll()
    }

    private func existingResponse(id: UUID) -> LocalTranscriptionResponse? {
        if let active, active.id == id {
            return LocalTranscriptionResponse(status: active.cancelling ? .cancelling : .running, requestID: id)
        }
        return terminal.first { $0.response.requestID == id }?.response
    }
}

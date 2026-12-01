#if os(macOS)
    import Darwin
    import Dispatch
    import Foundation

    public enum LocalTranscriptionSocketError: Error {
        case unsafePath
        case unavailable
        case timeout
        case disconnected
        case unauthorizedPeer
        case invalidResponse
    }

    /// The socket lives under a private per-user directory in a short, local
    /// filesystem path (macOS sockaddr_un has a 104-byte path limit).
    public struct LocalTranscriptionSocketLocation: Sendable {
        public let directory: URL

        public init(directory: URL = URL(fileURLWithPath: "/tmp/voicepanel-\(geteuid())", isDirectory: true)) {
            self.directory = directory
        }

        public var socket: URL { directory.appendingPathComponent("api.sock") }
        public var credential: URL { directory.appendingPathComponent("api.token") }
        fileprivate var lock: URL { directory.appendingPathComponent("api.lock") }

        fileprivate func validateDirectory(create: Bool) throws {
            if create, mkdir(directory.path, 0o700) != 0, errno != EEXIST {
                throw LocalTranscriptionSocketError.unavailable
            }
            try Self.validate(directory, type: mode_t(S_IFDIR), permissions: 0o700)
        }

        fileprivate static func validate(_ url: URL, type: mode_t, permissions: mode_t) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0,
                info.st_uid == geteuid(),
                info.st_mode & mode_t(S_IFMT) == type,
                info.st_mode & 0o777 == permissions
            else { throw LocalTranscriptionSocketError.unsafePath }
        }

        fileprivate static func removeExisting(_ url: URL, type: mode_t, permissions: mode_t) throws {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                guard errno == ENOENT else { throw LocalTranscriptionSocketError.unsafePath }
                return
            }
            try validate(url, type: type, permissions: permissions)
            guard unlink(url.path) == 0 else { throw LocalTranscriptionSocketError.unavailable }
        }
    }

    private enum LocalSocketIO {
        static let timeoutNanoseconds: UInt64 = 3_000_000_000

        static func address(_ url: URL) throws -> sockaddr_un {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array(url.path.utf8CString)
            let length = MemoryLayout.size(ofValue: address.sun_path)
            guard path.count <= length else { throw LocalTranscriptionSocketError.unsafePath }
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in
                for index in path.indices {
                    bytes[index] = UInt8(bitPattern: path[index])
                }
            }
            return address
        }

        static func withAddress<T>(
            _ address: inout sockaddr_un,
            _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
        ) -> T {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }

        static func configure(_ fd: Int32) throws {
            let flags = fcntl(fd, F_GETFL)
            var noSignal: Int32 = 1
            guard flags >= 0,
                fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw LocalTranscriptionSocketError.unavailable }
        }

        static func validatePeer(_ fd: Int32) throws {
            var user: uid_t = 0
            var group: gid_t = 0
            guard getpeereid(fd, &user, &group) == 0, user == geteuid() else {
                throw LocalTranscriptionSocketError.unauthorizedPeer
            }
        }

        static func deadline() -> UInt64 { DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds }

        static func wait(_ fd: Int32, event: Int16, deadline: UInt64) throws {
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { throw LocalTranscriptionSocketError.timeout }
                let milliseconds = Int32((deadline - now + 999_999) / 1_000_000)
                var descriptor = pollfd(fd: fd, events: event, revents: 0)
                let result = poll(&descriptor, 1, milliseconds)
                if result < 0, errno == EINTR { continue }
                if result == 0 { throw LocalTranscriptionSocketError.timeout }
                guard result > 0 else { throw LocalTranscriptionSocketError.disconnected }
                if descriptor.revents & event != 0 { return }
                throw LocalTranscriptionSocketError.disconnected
            }
        }

        static func readExactly(_ fd: Int32, count: Int, deadline: UInt64) throws -> Data {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { bytes in
                var offset = 0
                while offset < count {
                    try wait(fd, event: Int16(POLLIN), deadline: deadline)
                    let result = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                    if result < 0, errno == EINTR || errno == EAGAIN { continue }
                    guard result > 0 else { throw LocalTranscriptionSocketError.disconnected }
                    offset += result
                }
            }
            return data
        }

        static func readFrame(_ fd: Int32, maximumBytes: Int) throws -> Data {
            let deadline = deadline()
            let header = try readExactly(fd, count: 4, deadline: deadline)
            let length = try LocalTranscriptionProtocol.payloadLength(header: header, maximumBytes: maximumBytes)
            return try readExactly(fd, count: length, deadline: deadline)
        }

        static func writeFrame(_ fd: Int32, data: Data) throws {
            let deadline = deadline()
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    try wait(fd, event: Int16(POLLOUT), deadline: deadline)
                    let result = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if result < 0, errno == EINTR || errno == EAGAIN { continue }
                    guard result > 0 else { throw LocalTranscriptionSocketError.disconnected }
                    offset += result
                }
            }
        }
    }

    /// One serial listener; at most one accepted connection is being processed
    /// at a time. The kernel backlog bounds waiting clients. Each frame has a
    /// monotonic deadline, including partial reads. No network listener exists.
    public final class LocalTranscriptionSocketServer: @unchecked Sendable {
        public typealias Handler = @Sendable (LocalTranscriptionRequest) -> LocalTranscriptionResponse

        private let source: DispatchSourceRead
        private let credential: String
        private let handler: Handler

        public init(location: LocalTranscriptionSocketLocation = .init(), handler: @escaping Handler) throws {
            try location.validateDirectory(create: true)

            let lockFD = open(location.lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard lockFD >= 0 else { throw LocalTranscriptionSocketError.unsafePath }
            var lockInfo = stat()
            guard fstat(lockFD, &lockInfo) == 0,
                lockInfo.st_uid == geteuid(),
                lockInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                lockInfo.st_mode & 0o777 == 0o600,
                lockInfo.st_nlink == 1,
                flock(lockFD, LOCK_EX | LOCK_NB) == 0
            else {
                close(lockFD)
                throw LocalTranscriptionSocketError.unavailable
            }

            var listener: Int32 = -1
            var ownsSocket = false
            var ownsCredential = false
            do {
                try LocalTranscriptionSocketLocation.removeExisting(
                    location.socket, type: mode_t(S_IFSOCK), permissions: 0o600
                )
                try LocalTranscriptionSocketLocation.removeExisting(
                    location.credential, type: mode_t(S_IFREG), permissions: 0o600
                )

                listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                guard listener >= 0 else { throw LocalTranscriptionSocketError.unavailable }
                try LocalSocketIO.configure(listener)
                var address = try LocalSocketIO.address(location.socket)
                guard LocalSocketIO.withAddress(&address, { bind(listener, $0, $1) }) == 0 else {
                    throw LocalTranscriptionSocketError.unavailable
                }
                ownsSocket = true
                guard chmod(location.socket.path, 0o600) == 0, listen(listener, 4) == 0 else {
                    throw LocalTranscriptionSocketError.unavailable
                }

                let token = LocalTranscriptionProtocol.makeCredential()
                let tokenFD = open(
                    location.credential.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600
                )
                guard tokenFD >= 0 else { throw LocalTranscriptionSocketError.unavailable }
                ownsCredential = true
                let tokenBytes = Data(token.utf8)
                let written = tokenBytes.withUnsafeBytes { bytes in
                    Darwin.write(tokenFD, bytes.baseAddress!, bytes.count)
                }
                let modeResult = fchmod(tokenFD, 0o600)
                close(tokenFD)
                guard written == tokenBytes.count, modeResult == 0 else {
                    throw LocalTranscriptionSocketError.unavailable
                }

                let queue = DispatchQueue(label: "dev.voicepanel.local-transcription", qos: .utility)
                let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
                self.source = source
                credential = token
                self.handler = handler
                let fd = listener
                source.setEventHandler { [weak self] in self?.acceptConnection(listener: fd) }
                source.setCancelHandler {
                    close(fd)
                    unlink(location.socket.path)
                    unlink(location.credential.path)
                    close(lockFD)
                }
                source.resume()
            } catch {
                if listener >= 0 { close(listener) }
                if ownsSocket { unlink(location.socket.path) }
                if ownsCredential { unlink(location.credential.path) }
                close(lockFD)
                throw error
            }
        }

        deinit { source.cancel() }

        /// Asynchronous cleanup avoids blocking the main-actor coordinator
        /// while an already accepted request is being handled.
        public func stop() { source.cancel() }

        private func acceptConnection(listener: Int32) {
            guard !source.isCancelled else { return }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }

            do {
                try LocalSocketIO.configure(fd)
                try LocalSocketIO.validatePeer(fd)
                let payload = try LocalSocketIO.readFrame(
                    fd, maximumBytes: LocalTranscriptionProtocol.maximumRequestBytes
                )
                let response: LocalTranscriptionResponse
                do {
                    let request = try LocalTranscriptionProtocol.decodeRequest(payload: payload, credential: credential)
                    guard !source.isCancelled else { return }
                    response = handler(request)
                } catch LocalTranscriptionProtocol.ProtocolError.unauthorized {
                    response = LocalTranscriptionResponse(status: .unauthorized)
                } catch {
                    response = LocalTranscriptionResponse(status: .invalidRequest)
                }
                let frame = try LocalTranscriptionProtocol.encodeFrame(
                    response, maximumBytes: LocalTranscriptionProtocol.maximumResponseBytes
                )
                try LocalSocketIO.writeFrame(fd, data: frame)
            } catch {
                // No request payload, credential, path or transcript is logged.
                return
            }
        }
    }

    public enum LocalTranscriptionSocketClient {
        public static func credential(at location: LocalTranscriptionSocketLocation = .init()) throws -> String {
            try location.validateDirectory(create: false)
            let fd = open(location.credential.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw LocalTranscriptionSocketError.unavailable }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0,
                info.st_uid == geteuid(),
                info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                info.st_mode & 0o777 == 0o600,
                info.st_nlink == 1, info.st_size == 64
            else { throw LocalTranscriptionSocketError.unsafePath }
            var bytes = [UInt8](repeating: 0, count: 64)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            guard count == bytes.count,
                bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw LocalTranscriptionSocketError.unsafePath }
            return String(decoding: bytes, as: UTF8.self)
        }

        public static func exchange(
            _ request: LocalTranscriptionRequest,
            at location: LocalTranscriptionSocketLocation = .init()
        ) throws -> LocalTranscriptionResponse {
            try location.validateDirectory(create: false)
            try LocalTranscriptionSocketLocation.validate(
                location.socket, type: mode_t(S_IFSOCK), permissions: 0o600
            )
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw LocalTranscriptionSocketError.unavailable }
            defer { close(fd) }
            try LocalSocketIO.configure(fd)
            var address = try LocalSocketIO.address(location.socket)
            if LocalSocketIO.withAddress(&address, { connect(fd, $0, $1) }) != 0 {
                guard errno == EINPROGRESS || errno == EAGAIN else {
                    throw LocalTranscriptionSocketError.unavailable
                }
                try LocalSocketIO.wait(fd, event: Int16(POLLOUT), deadline: LocalSocketIO.deadline())
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
                    throw LocalTranscriptionSocketError.unavailable
                }
            }
            try LocalSocketIO.validatePeer(fd)
            let frame = try LocalTranscriptionProtocol.encodeFrame(
                request, maximumBytes: LocalTranscriptionProtocol.maximumRequestBytes
            )
            try LocalSocketIO.writeFrame(fd, data: frame)
            let payload = try LocalSocketIO.readFrame(fd, maximumBytes: LocalTranscriptionProtocol.maximumResponseBytes)
            let response = try JSONDecoder().decode(LocalTranscriptionResponse.self, from: payload)
            guard response.version == LocalTranscriptionProtocol.version,
                response.requestID == request.requestID
                    || response.status == .unauthorized || response.status == .invalidRequest
            else { throw LocalTranscriptionSocketError.invalidResponse }
            return response
        }
    }
#endif

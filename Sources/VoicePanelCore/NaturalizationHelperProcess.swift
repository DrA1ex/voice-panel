import Foundation

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// One child, one private socket, and one request at a time. Access from a
/// single executor. Closing the process also releases its model and GPU memory.
public final class NaturalizationHelperProcess {
    private var descriptor: Int32 = -1
    private var pid: pid_t?

    public enum ProcessError: Error {
        case unavailable
        case cancelled
        case timedOut
        case invalidFrame
    }

    public init(executablePath: String, arguments: [String]) throws {
        guard executablePath.hasPrefix("/"), !executablePath.contains("\0"),
            arguments.allSatisfy({ !$0.contains("\0") })
        else { throw ProcessError.unavailable }

        var sockets = [Int32](repeating: -1, count: 2)
        #if canImport(Darwin)
            let socketType = SOCK_STREAM
        #else
            let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        guard socketpair(AF_UNIX, socketType, 0, &sockets) == 0 else { throw ProcessError.unavailable }
        defer {
            for fd in sockets where fd >= 0 { _ = close(fd) }
        }
        let null = open("/dev/null", O_WRONLY)
        guard null >= 0 else { throw ProcessError.unavailable }
        defer { _ = close(null) }
        let descriptors = sockets + [null]
        guard descriptors.allSatisfy({ $0 > STDERR_FILENO && fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }),
            fcntl(sockets[0], F_SETFL, O_NONBLOCK) == 0
        else { throw ProcessError.unavailable }
        #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            guard setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw ProcessError.unavailable }
            var actions: posix_spawn_file_actions_t? = nil
            var attributes: posix_spawnattr_t? = nil
            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        #else
            var actions = posix_spawn_file_actions_t()
            var attributes = posix_spawnattr_t()
            let flags = Int16(POSIX_SPAWN_SETPGROUP)
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw ProcessError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw ProcessError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
            posix_spawnattr_setpgroup(&attributes, 0) == 0,
            posix_spawn_file_actions_adddup2(&actions, sockets[1], STDIN_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, sockets[1], STDOUT_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, null, STDERR_FILENO) == 0,
            descriptors.allSatisfy({ posix_spawn_file_actions_addclose(&actions, $0) == 0 })
        else { throw ProcessError.unavailable }

        var argv = ([executablePath] + arguments).map { strdup($0) }
        var env = [strdup("PATH=/usr/bin:/bin"), strdup("LANG=C.UTF-8")]
        defer {
            for value in argv + env { free(value) }
        }
        guard argv.allSatisfy({ $0 != nil }), env.allSatisfy({ $0 != nil }) else { throw ProcessError.unavailable }
        argv.append(nil)
        env.append(nil)
        var child: pid_t = 0
        guard posix_spawn(&child, executablePath, &actions, &attributes, &argv, &env) == 0
        else { throw ProcessError.unavailable }
        pid = child
        descriptor = sockets[0]
        sockets[0] = -1
    }

    deinit { unload() }

    public func unload() {
        if descriptor >= 0 {
            _ = close(descriptor)
            descriptor = -1
        }
        guard let child = pid else { return }
        pid = nil
        // Check ownership without reaping first; never signal a reused PID
        // if another reaper has already consumed the child.
        var info = siginfo_t()
        while waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
            if errno != EINTR { return }
        }
        _ = kill(-child, SIGKILL)
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0, errno == EINTR {}
    }

    public func request(
        _ prompt: String, deadline: ContinuousClock.Instant,
        isCancelled: () -> Bool = { false }
    ) -> CustomOutputTransformation.Execution {
        do {
            guard descriptor >= 0, !prompt.isEmpty, prompt.utf8.count <= 16_384 else {
                throw ProcessError.invalidFrame
            }
            var length = UInt32(prompt.utf8.count).bigEndian
            let frame = withUnsafeBytes(of: &length) { Data($0) } + Data(prompt.utf8)
            try transfer(frame, deadline: deadline, isCancelled: isCancelled)
            let header = try receive(count: 4, deadline: deadline, isCancelled: isCancelled)
            let count = try LocalTranscriptionProtocol.payloadLength(header: header, maximumBytes: 8_192)
            let result = try receive(count: count, deadline: deadline, isCancelled: isCancelled)
            if isCancelled() { throw ProcessError.cancelled }
            if ContinuousClock.now >= deadline { throw ProcessError.timedOut }
            return .success(result)
        } catch {
            // A partial frame cannot be reused. Kill and reap before returning.
            unload()
            switch error {
            case ProcessError.cancelled: return .cancelled
            case ProcessError.timedOut: return .timedOut
            default: return .failed
            }
        }
    }

    private func wait(
        for event: Int16, deadline: ContinuousClock.Instant, isCancelled: () -> Bool
    ) throws {
        while true {
            if isCancelled() { throw ProcessError.cancelled }
            if ContinuousClock.now >= deadline { throw ProcessError.timedOut }
            var fd = pollfd(fd: descriptor, events: event, revents: 0)
            let result = poll(&fd, 1, 10)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0, fd.revents & event != 0 else { throw ProcessError.unavailable }
            return
        }
    }

    private func transfer(
        _ data: Data, deadline: ContinuousClock.Instant, isCancelled: () -> Bool
    ) throws {
        #if canImport(Darwin)
            let flags: Int32 = 0
        #else
            let flags = Int32(MSG_NOSIGNAL)
        #endif
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(for: Int16(POLLOUT), deadline: deadline, isCancelled: isCancelled)
                let written = send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, flags)
                if written < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                guard written > 0 else { throw ProcessError.unavailable }
                offset += written
            }
        }
    }

    private func receive(
        count: Int, deadline: ContinuousClock.Instant, isCancelled: () -> Bool
    ) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                try wait(for: Int16(POLLIN), deadline: deadline, isCancelled: isCancelled)
                let received = recv(descriptor, bytes.baseAddress!.advanced(by: offset), count - offset, 0)
                if received < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                guard received > 0 else { throw ProcessError.unavailable }
                offset += received
            }
        }
        return data
    }
}

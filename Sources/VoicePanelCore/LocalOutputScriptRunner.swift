import Foundation

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Experimental synchronous runner. Invoke off the main actor. No shell is
/// inserted, and transcript bytes are sent only on stdin. This is not a sandbox.
public enum LocalOutputScriptRunner {
    public static func run(
        original: String,
        configuration: CustomOutputTransformation.Configuration,
        isCancelled: () -> Bool = { false }
    ) -> CustomOutputTransformation.Result {
        CustomOutputTransformation.evaluate(original: original, configuration: configuration) {
            guard !isCancelled() else { return .cancelled }
            return execute(original: original, configuration: configuration, isCancelled: isCancelled)
        }
    }

    /// Bounded stdin/stdout transport for an application-owned helper. The caller
    /// owns authorization and output validation; no shell is involved.
    public static func runProcess(
        input: String, executablePath: String, arguments: [String], timeoutMilliseconds: Int,
        isCancelled: () -> Bool = { false }
    ) -> CustomOutputTransformation.Execution {
        var configuration = CustomOutputTransformation.Configuration()
        configuration.executablePath = executablePath
        configuration.arguments = arguments
        configuration.timeoutMilliseconds = timeoutMilliseconds
        guard configuration.hasValidExecutableCommand, !input.isEmpty,
            input.utf8.count <= CustomOutputTransformation.maximumBytes, !input.contains("\0"),
            (100...30_000).contains(timeoutMilliseconds)
        else { return .failed }
        guard !isCancelled() else { return .cancelled }
        return execute(original: input, configuration: configuration, isCancelled: isCancelled)
    }

    private static func execute(
        original: String,
        configuration: CustomOutputTransformation.Configuration,
        isCancelled: () -> Bool
    ) -> CustomOutputTransformation.Execution {
        var input = [Int32](repeating: -1, count: 2)
        #if canImport(Darwin)
            let socketType = SOCK_STREAM
        #else
            let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        guard socketpair(AF_UNIX, socketType, 0, &input) == 0 else { return .failed }
        defer {
            for fd in input where fd >= 0 { _ = close(fd) }
        }
        var output = [Int32](repeating: -1, count: 2)
        guard pipe(&output) == 0 else { return .failed }
        defer {
            for fd in output where fd >= 0 { _ = close(fd) }
        }
        let null = open("/dev/null", O_WRONLY)
        guard null >= 0 else { return .failed }
        defer { _ = close(null) }
        let descriptors = input + output + [null]
        // Never accidentally replace a standard descriptor in the child actions.
        guard descriptors.allSatisfy({ $0 > STDERR_FILENO && fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }),
            fcntl(input[0], F_SETFL, O_NONBLOCK) == 0,
            fcntl(output[0], F_SETFL, O_NONBLOCK) == 0
        else { return .failed }
        #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            guard setsockopt(input[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { return .failed }
            let sendFlags: Int32 = 0
            var actions: posix_spawn_file_actions_t? = nil
            var attributes: posix_spawnattr_t? = nil
        #else
            let sendFlags = Int32(MSG_NOSIGNAL)
            var actions = posix_spawn_file_actions_t()
            var attributes = posix_spawnattr_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { return .failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return .failed }
        defer { posix_spawnattr_destroy(&attributes) }
        #if canImport(Darwin)
            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        #else
            let flags = Int16(POSIX_SPAWN_SETPGROUP)
        #endif
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
            posix_spawnattr_setpgroup(&attributes, 0) == 0,
            posix_spawn_file_actions_adddup2(&actions, input[1], STDIN_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, output[1], STDOUT_FILENO) == 0,
            posix_spawn_file_actions_adddup2(&actions, null, STDERR_FILENO) == 0,
            descriptors.allSatisfy({ posix_spawn_file_actions_addclose(&actions, $0) == 0 })
        else { return .failed }

        let argvStrings = [configuration.executablePath] + configuration.arguments
        var argv = argvStrings.map { strdup($0) }
        var env = [strdup("PATH=/usr/bin:/bin"), strdup("LANG=C.UTF-8")]
        defer {
            for value in argv + env { free(value) }
        }
        guard argv.allSatisfy({ $0 != nil }), env.allSatisfy({ $0 != nil }) else { return .failed }
        argv.append(nil)
        env.append(nil)
        var pid: pid_t = 0
        guard posix_spawn(&pid, configuration.executablePath, &actions, &attributes, &argv, &env) == 0
        else { return .failed }
        // The child's group exists until its leader is reaped. Kill before
        // waitpid to avoid leaving ordinary descendants or targeting a reused PID.
        var reaped = false
        defer {
            if !reaped {
                _ = kill(-pid, SIGKILL)
                _ = reap(pid)
            }
        }
        _ = close(input[1])
        input[1] = -1
        _ = close(output[1])
        output[1] = -1

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(configuration.timeoutMilliseconds))
        let bytes = Array(original.utf8)
        var offset = 0
        var inputFinished = false
        var outputFinished = false
        var leaderExited = false
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            if isCancelled() { return .cancelled }
            if clock.now >= deadline { return .timedOut }
            if !inputFinished {
                let written = bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    return send(input[0], base.advanced(by: offset), bytes.count - offset, sendFlags)
                }
                if written > 0 {
                    offset += written
                } else if written == 0 || !wouldBlock {
                    return .failed
                }
                if offset == bytes.count {
                    _ = shutdown(input[0], Int32(SHUT_WR))
                    inputFinished = true
                }
            }
            if !outputFinished {
                let received = buffer.withUnsafeMutableBytes { raw in
                    read(output[0], raw.baseAddress, raw.count)
                }
                if received > 0 {
                    guard result.count + received <= CustomOutputTransformation.maximumBytes else { return .failed }
                    result.append(contentsOf: buffer.prefix(received))
                } else if received == 0 {
                    outputFinished = true
                } else if !wouldBlock {
                    return .failed
                }
            }
            if !leaderExited {
                var info = siginfo_t()
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 {
                    if info.si_signo != 0 {
                        leaderExited = true
                        _ = kill(-pid, SIGKILL)
                    }
                } else if errno != EINTR {
                    // A host reaper may already have consumed the child. Never
                    // signal its numeric group after that identity is lost.
                    if errno == ECHILD { reaped = true }
                    return .failed
                }
            }
            if leaderExited && outputFinished {
                let status = reap(pid)
                reaped = true
                guard status == 0, inputFinished else { return .failed }
                return isCancelled() ? .cancelled : .success(result)
            }
            var fds: [pollfd] = []
            if !inputFinished { fds.append(pollfd(fd: input[0], events: Int16(POLLOUT), revents: 0)) }
            if !outputFinished { fds.append(pollfd(fd: output[0], events: Int16(POLLIN), revents: 0)) }
            if poll(&fds, nfds_t(fds.count), 10) < 0, errno != EINTR { return .failed }
        }
    }

    private static var wouldBlock: Bool { errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR }

    private static func reap(_ pid: pid_t) -> Int32? {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { return nil }
        }
        return status
    }
}

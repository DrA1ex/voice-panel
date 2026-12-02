import Darwin
import Dispatch
import Foundation
import VoicePanelCore

/// Client-only entry point: never constructs NSApplication or an ASR runtime.
enum LocalTranscriptionCLI {
    private final class InterruptFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    static func run(arguments: [String]) -> Int32 {
        guard arguments.count == 2,
            ["transcribe", "submit", "status", "cancel"].contains(arguments[0])
        else {
            stderrLine("Usage: VoicePanel --local-api transcribe|submit FILE")
            stderrLine("       VoicePanel --local-api status|cancel REQUEST_UUID")
            return 2
        }

        let command = arguments[0]
        do {
            let credential = try LocalTranscriptionSocketClient.credential()
            if command == "status" || command == "cancel" {
                guard let id = UUID(uuidString: arguments[1]) else {
                    stderrLine("Invalid request UUID.")
                    return 2
                }
                let response = try exchange(command == "status" ? .status : .cancel, id: id, credential: credential)
                return report(response)
            }

            let url = URL(fileURLWithPath: arguments[1], isDirectory: false).standardizedFileURL
            guard LocalTranscriptionInput.fileURL(path: url.path) != nil else {
                stderrLine("Input must be a nonempty regular file within the input size limit.")
                return 2
            }

            let id = UUID()
            if command == "submit" {
                let response = try exchange(.submit, id: id, credential: credential, path: url.path)
                if response.status == .accepted || response.status == .running {
                    print(id.uuidString)
                    return 0
                }
                return report(response)
            }
            return try transcribe(id: id, credential: credential, path: url.path)
        } catch {
            // Do not echo credentials, source paths or transcript content in errors.
            stderrLine("Local transcription service is unavailable or the request failed.")
            return 1
        }
    }

    private static func transcribe(id: UUID, credential: String, path: String) throws -> Int32 {
        let interrupted = InterruptFlag()
        signal(SIGINT, SIG_IGN)
        let signalSource = DispatchSource.makeSignalSource(
            signal: SIGINT, queue: DispatchQueue.global(qos: .userInitiated)
        )
        signalSource.setEventHandler { interrupted.set() }
        signalSource.resume()
        defer {
            signalSource.cancel()
            signal(SIGINT, SIG_DFL)
        }

        stderrLine("Request: \(id.uuidString)")
        var response: LocalTranscriptionResponse
        do {
            response = try exchange(.submit, id: id, credential: credential, path: path)
            while [.accepted, .running, .cancelling].contains(response.status) {
                if interrupted.isSet {
                    _ = try? exchange(.cancel, id: id, credential: credential)
                    return 130
                }
                Thread.sleep(forTimeInterval: 0.25)
                response = try exchange(.status, id: id, credential: credential)
            }
            if interrupted.isSet {
                _ = try? exchange(.cancel, id: id, credential: credential)
                return 130
            }
            return report(response)
        } catch {
            // A lost submit response may still correspond to an accepted job.
            _ = try? exchange(.cancel, id: id, credential: credential)
            if interrupted.isSet { return 130 }
            throw error
        }
    }

    private static func exchange(
        _ command: LocalTranscriptionCommand,
        id: UUID,
        credential: String,
        path: String? = nil
    ) throws -> LocalTranscriptionResponse {
        try LocalTranscriptionSocketClient.exchange(
            LocalTranscriptionRequest(credential: credential, command: command, requestID: id, filePath: path)
        )
    }

    private static func report(_ response: LocalTranscriptionResponse) -> Int32 {
        switch response.status {
        case .completed:
            print(response.text ?? "")
            return 0
        case .accepted, .running, .cancelling:
            stderrLine(response.status.rawValue)
            return 0
        case .cancelled:
            stderrLine("Cancelled.")
            return 130
        default:
            stderrLine(response.status.rawValue)
            return 1
        }
    }

    private static func stderrLine(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

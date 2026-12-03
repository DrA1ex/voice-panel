import Combine
import CryptoKit
import Foundation
import VoicePanelCore

@MainActor
final class NaturalizationModelManager: ObservableObject {
    static let shared = NaturalizationModelManager()

    @Published private(set) var installed: Set<NaturalizationModel> = []
    @Published private(set) var downloading: NaturalizationModel?
    @Published private(set) var status = ""
    private var installation: Task<Void, Never>?

    init() {
        refresh()
    }

    nonisolated static func modelURL(_ model: NaturalizationModel) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoicePanel/Models/Naturalization", isDirectory: true)
            .appendingPathComponent(model.filename)
    }

    nonisolated static func isInstalled(_ model: NaturalizationModel) -> Bool {
        let url = modelURL(model)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true, Int64(values.fileSize ?? 0) >= model.minimumBytes
        else { return false }
        return true
    }

    func refresh() {
        installed = Set(NaturalizationModel.allCases.filter { Self.isInstalled($0) })
    }

    func install(_ model: NaturalizationModel) {
        guard installation == nil, !Self.isInstalled(model) else { return }
        downloading = model
        status = "Downloading model…"
        installation = Task { [weak self] in
            guard let self else { return }
            defer {
                self.downloading = nil
                self.installation = nil
                self.refresh()
            }
            do {
                let (temporary, response) = try await URLSession.shared.download(from: model.downloadURL)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw InstallError.invalidDownload
                }
                try Task.checkCancellation()
                let destination = Self.modelURL(model)
                let directory = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let staging = directory.appendingPathComponent(".\(UUID().uuidString).gguf")
                try FileManager.default.moveItem(at: temporary, to: staging)
                defer { try? FileManager.default.removeItem(at: staging) }
                self.status = "Verifying model…"
                let verification = Task.detached(priority: .utility) {
                    try Self.verify(staging, model: model)
                }
                try await withTaskCancellationHandler {
                    try await verification.value
                } onCancel: {
                    verification.cancel()
                }
                try Task.checkCancellation()
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: destination)
                }
                self.status = "Model installed"
            } catch is CancellationError {
                self.status = "Download cancelled"
            } catch {
                self.status = Task.isCancelled ? "Download cancelled" : "Model installation failed"
            }
        }
    }

    func cancel() {
        installation?.cancel()
    }

    func remove(_ model: NaturalizationModel) {
        guard installation == nil else { return }
        do {
            try FileManager.default.removeItem(at: Self.modelURL(model))
            status = "Model removed"
        } catch {
            status = "Model removal failed"
        }
        refresh()
    }

    private enum InstallError: Error {
        case invalidDownload
    }

    nonisolated private static func verify(_ url: URL, model: NaturalizationModel) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var bytes: Int64 = 0
        while let block = try handle.read(upToCount: 1_048_576), !block.isEmpty {
            try Task.checkCancellation()
            bytes += Int64(block.count)
            hash.update(data: block)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard bytes >= model.minimumBytes, digest == model.sha256 else {
            throw InstallError.invalidDownload
        }
    }
}

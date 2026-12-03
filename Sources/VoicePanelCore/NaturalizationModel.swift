import Foundation

public enum NaturalizationModel: String, CaseIterable, Identifiable, Sendable {
    case fast = "qwen3-0.6b"
    case balanced = "qwen3-1.7b"
    case quality = "qwen3-4b"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fast: return "Fast · Qwen3 0.6B · 397 MB"
        case .balanced: return "Balanced · Qwen3 1.7B · 1.11 GB"
        case .quality: return "Quality · Qwen3 4B · 2.50 GB"
        }
    }

    public var filename: String {
        switch self {
        case .fast: return "Qwen3-0.6B-Q4_K_M.gguf"
        case .balanced: return "Qwen3-1.7B-Q4_K_M.gguf"
        case .quality: return "Qwen3-4B-Q4_K_M.gguf"
        }
    }

    public var sha256: String {
        switch self {
        case .fast: return "ac2d97712095a558e31573f62f466a3f9d93990898b0ec79d7c974c1780d524a"
        case .balanced: return "b139949c5bd74937ad8ed8c8cf3d9ffb1e99c866c823204dc42c0d91fa181897"
        case .quality: return "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"
        }
    }

    public var downloadURL: URL {
        let repository: String
        switch self {
        case .fast: repository = "unsloth/Qwen3-0.6B-GGUF"
        case .balanced: repository = "unsloth/Qwen3-1.7B-GGUF"
        case .quality: repository = "Qwen/Qwen3-4B-GGUF"
        }
        // The published bytes are pinned by SHA-256, independent of upstream branch changes.
        return URL(string: "https://huggingface.co/\(repository)/resolve/main/\(filename)")!
    }

    public var minimumBytes: Int64 {
        switch self {
        case .fast: return 390_000_000
        case .balanced: return 1_100_000_000
        case .quality: return 2_490_000_000
        }
    }
}

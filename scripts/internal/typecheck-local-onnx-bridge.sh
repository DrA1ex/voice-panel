#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"
SWIFTC="$SWIFTC_BIN"

cat > "$TMP_DIR/sherpa_onnx.swift" <<'SWIFT'
import Foundation

public struct SherpaOnnxFeatureConfig {
    public var sample_rate: Int32 = 0
    public var feature_dim: Int32 = 0
    public init() {}
}
public struct SherpaOnnxOfflineTransducerModelConfig {
    public var encoder: UnsafePointer<CChar>? = nil
    public var decoder: UnsafePointer<CChar>? = nil
    public var joiner: UnsafePointer<CChar>? = nil
    public init() {}
}
public struct SherpaOnnxOfflineQwen3ASRModelConfig {
    public var conv_frontend: UnsafePointer<CChar>? = nil
    public var encoder: UnsafePointer<CChar>? = nil
    public var decoder: UnsafePointer<CChar>? = nil
    public var tokenizer: UnsafePointer<CChar>? = nil
    public var max_total_len: Int32 = 0
    public var max_new_tokens: Int32 = 0
    public var temperature: Float = 0
    public var top_p: Float = 0
    public var seed: Int32 = 0
    public var hotwords: UnsafePointer<CChar>? = nil
    public init() {}
}
public struct SherpaOnnxOfflineModelConfig {
    public var transducer = SherpaOnnxOfflineTransducerModelConfig()
    public var qwen3_asr = SherpaOnnxOfflineQwen3ASRModelConfig()
    public var tokens: UnsafePointer<CChar>? = nil
    public var num_threads: Int32 = 0
    public var provider: UnsafePointer<CChar>? = nil
    public var debug: Int32 = 0
    public var model_type: UnsafePointer<CChar>? = nil
    public init() {}
}
public struct SherpaOnnxOfflineRecognizerConfig {
    public var feat_config = SherpaOnnxFeatureConfig()
    public var model_config = SherpaOnnxOfflineModelConfig()
    public var decoding_method: UnsafePointer<CChar>? = nil
    public var max_active_paths: Int32 = 0
    public var hotwords_score: Float = 0
    public init() {}
}
public struct SherpaOnnxOfflineRecognizerResult {
    public var text: UnsafePointer<CChar>? = nil
    public init() {}
}

public func SherpaOnnxCreateOfflineRecognizer(
    _ config: UnsafePointer<SherpaOnnxOfflineRecognizerConfig>?
) -> OpaquePointer? { OpaquePointer(bitPattern: 1) }
public func SherpaOnnxDestroyOfflineRecognizer(_ recognizer: OpaquePointer?) {}
public func SherpaOnnxCreateOfflineStream(_ recognizer: OpaquePointer?) -> OpaquePointer? {
    OpaquePointer(bitPattern: 2)
}
public func SherpaOnnxDestroyOfflineStream(_ stream: OpaquePointer?) {}
public func SherpaOnnxAcceptWaveformOffline(
    _ stream: OpaquePointer?,
    _ sampleRate: Int32,
    _ samples: UnsafePointer<Float>?,
    _ count: Int32
) {}
public func SherpaOnnxDecodeOfflineStream(_ recognizer: OpaquePointer?, _ stream: OpaquePointer?) {}
public func SherpaOnnxGetOfflineStreamResult(
    _ stream: OpaquePointer?
) -> UnsafePointer<SherpaOnnxOfflineRecognizerResult>? { nil }
public func SherpaOnnxDestroyOfflineRecognizerResult(
    _ result: UnsafePointer<SherpaOnnxOfflineRecognizerResult>?
) {}
SWIFT

cat > "$TMP_DIR/AppStubs.swift" <<'SWIFT'
import Foundation
import VoicePanelCore

final class DiagnosticLogger: @unchecked Sendable {
    static let shared = DiagnosticLogger()
    func beginModelLoad(engine: String, modelID: String, modelURL: URL) -> UUID { UUID() }
    func endModelLoad(token: UUID, engine: String, modelID: String, result: String) {}
}

enum RecognitionEngineError: Error {
    case modelCouldNotBeLoaded(String)
    case localONNXInferenceFailed(String)
}

enum RecognitionChunkOutcome {
    case completed(UUID)
    case failed(UUID, message: String)
}

enum RecognitionAudioInputMode {
    case continuousBuffers
    case vadChunks
}

struct RecognitionUpdate {
    let segment: TranscriptSegmentUpdate
    let shouldDimPartialText: Bool
}

struct RecognitionPerformanceMetrics {
    let engineName: String
    let queueDepth: Int
    let chunkDuration: TimeInterval
    let processingDuration: TimeInterval
}

protocol RecognitionEngine: AnyObject {
    var audioInputMode: RecognitionAudioInputMode { get }
    var finalizationTimeout: TimeInterval { get }
    var displayName: String { get }
    var onUpdate: ((RecognitionUpdate) -> Void)? { get set }
    var onFinished: (() -> Void)? { get set }
    var onMetrics: ((RecognitionPerformanceMetrics) -> Void)? { get set }
    var onChunkOutcome: ((RecognitionChunkOutcome) -> Void)? { get set }
    var onError: ((Error) -> Void)? { get set }
    func requestAuthorization() async throws
    func start(localeIdentifier: String) async throws
    func append(_ chunk: AudioChunk)
    func finish()
    func cancel()
    func cancelAndDrain() async
}
SWIFT

"$SWIFTC" "${VOICEPANEL_SWIFTC_ARGS[@]}" -emit-module -module-name sherpa_onnx \
    "$TMP_DIR/sherpa_onnx.swift" -emit-module-path "$TMP_DIR/sherpa_onnx.swiftmodule"
# Use the real Core API; only the external sherpa-onnx and app boundaries are stubbed.
cd "$ROOT_DIR"
"$SWIFT_BIN" build "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" --target VoicePanelCore >/dev/null
CORE_BIN_DIR="$(
    "$SWIFT_BIN" build "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" --show-bin-path
)"
CORE_MODULE="$CORE_BIN_DIR/Modules/VoicePanelCore.swiftmodule"
if [[ ! -e "$CORE_MODULE" ]]; then
    echo "VoicePanelCore module was not produced." >&2
    exit 1
fi
CORE_IMPORT_ARGS=(-I "$(dirname "$CORE_MODULE")")
CRYPTO_MODULE_MAP="$CORE_BIN_DIR/VoicePanelCryptoCompat.build/module.modulemap"
if [[ -f "$CRYPTO_MODULE_MAP" ]]; then
    CORE_IMPORT_ARGS+=(-Xcc "-fmodule-map-file=$CRYPTO_MODULE_MAP")
fi

"$SWIFTC" "${VOICEPANEL_SWIFTC_ARGS[@]}" -typecheck -swift-version 5 -I "$TMP_DIR" "${CORE_IMPORT_ARGS[@]}" \
    "$TMP_DIR/AppStubs.swift" \
    "$ROOT_DIR/Sources/VoicePanelApp/Models/LocalONNX/LocalONNXModelCatalog.swift" \
    "$ROOT_DIR/Sources/VoicePanelApp/Models/LocalONNX/LocalONNXRuntime.swift" \
    "$ROOT_DIR/Sources/VoicePanelApp/Recognition/LocalONNXRecognitionEngine.swift"

echo "Qwen3-ASR and Parakeet sherpa-onnx bridge type-check passed."

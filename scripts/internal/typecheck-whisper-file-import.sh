#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

EXECUTOR_FILE="$ROOT_DIR/Sources/VoicePanelApp/Recognition/WhisperFileImportExecutor.swift"
CHECK_FILE="$ROOT_DIR/Tests/VoicePanelAppChecks/WhisperFileImportExecutorChecks.swift"
OUTPUT_FILE="$TMP_DIR/whisper-file-import-checks"

[[ -f "$EXECUTOR_FILE" ]] || {
    echo "Whisper file import executor check failed: missing production executor" >&2
    exit 1
}

# Use the complete core module, like the existing native presentation checks.
# RecognitionEngine now uses TimedDraftToken and other shared core types.
cd "$ROOT_DIR"
"$SWIFT_BIN" build "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" --target VoicePanelCore >/dev/null
CORE_BIN_DIR="$("$SWIFT_BIN" build "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
CORE_OBJECTS=("$CORE_BIN_DIR"/VoicePanelCore.build/*.swift.o)

"$SWIFTC_BIN" \
    "${VOICEPANEL_SWIFTC_ARGS[@]}" \
    -swift-version 5 \
    -parse-as-library \
    -warnings-as-errors \
    -I "$CORE_BIN_DIR/Modules" \
    "$ROOT_DIR/Sources/VoicePanelApp/Recognition/RecognitionEngine.swift" \
    "$ROOT_DIR/Sources/VoicePanelApp/Audio/AudioFileDecoder.swift" \
    "$ROOT_DIR/Sources/VoicePanelApp/Audio/BenchmarkPCMFile.swift" \
    "$EXECUTOR_FILE" \
    "$CHECK_FILE" \
    "${CORE_OBJECTS[@]}" -o "$OUTPUT_FILE"

"$OUTPUT_FILE"


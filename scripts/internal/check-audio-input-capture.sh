#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Native input-only audio capture checks skipped outside macOS."
    exit 0
fi
source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
"$SWIFTC_BIN" "${VOICEPANEL_SWIFTC_ARGS[@]}" -swift-version 5 -warnings-as-errors \
    "$ROOT_DIR/Sources/VoicePanelApp/Audio/AudioInputCapture.swift" \
    "$ROOT_DIR/Tests/VoicePanelAppChecks/AudioInputCaptureChecks.swift" \
    -o "$TMP_DIR/AudioInputCaptureChecks"
"$TMP_DIR/AudioInputCaptureChecks"

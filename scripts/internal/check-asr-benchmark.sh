#!/usr/bin/env bash
# Native benchmark regressions; separate from the file-import executor harness.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ "$(uname -s)" == "Darwin" ]]; then
    "$SWIFTC_BIN" \
        "${VOICEPANEL_SWIFTC_ARGS[@]}" \
        -swift-version 5 \
        -parse-as-library \
        "$ROOT_DIR/Sources/VoicePanelApp/Audio/BenchmarkPCMFile.swift" \
        "$ROOT_DIR/Sources/VoicePanelApp/Audio/AudioFileDecoder.swift" \
        "$ROOT_DIR/Tests/VoicePanelAppChecks/AudioBenchmarkProvenanceChecks.swift" \
        -o "$TMP_DIR/audio-benchmark-provenance-checks"
    "$TMP_DIR/audio-benchmark-provenance-checks"

    "$SWIFTC_BIN" \
        "${VOICEPANEL_SWIFTC_ARGS[@]}" \
        -swift-version 5 \
        -parse-as-library \
        "$ROOT_DIR/Sources/VoicePanelApp/Models/BenchmarkOperation.swift" \
        "$ROOT_DIR/Tests/VoicePanelAppChecks/BenchmarkOperationChecks.swift" \
        -o "$TMP_DIR/benchmark-operation-checks"
    "$TMP_DIR/benchmark-operation-checks"
fi

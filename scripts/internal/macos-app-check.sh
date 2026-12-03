#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "macOS application type-check skipped outside macOS."
    exit 0
fi

source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"

cd "$ROOT_DIR"
# Compile DEBUG-only code as well as the production release configuration.
for configuration in release debug; do
    "$SWIFT_BIN" build \
        "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" \
        -c "$configuration" \
        --product VoicePanel \
        -Xswiftc -warnings-as-errors

    echo "macOS VoicePanel $configuration compilation passed with warnings as errors."
done

# Compile the native helper against the pinned llama.cpp API on a real macOS SDK.
NATURALIZER_BUILD_DIR="$(bash "$ROOT_DIR/scripts/internal/build-naturalizer.sh" "$VOICEPANEL_SWIFT_ARCH")"
lipo "$NATURALIZER_BUILD_DIR/helper/voicepanel-naturalizer" -verify_arch "$VOICEPANEL_SWIFT_ARCH"

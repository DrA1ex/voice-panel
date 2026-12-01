#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$(uname -s)" != Darwin ]]; then
    echo "Real Whisper readiness probe requires macOS." >&2
    exit 1
fi
if [[ $# -lt 7 ]]; then
    echo "Usage: bash $0 PROBE_SECONDS IDLE_SECONDS THREADS cpu|metal LANGUAGE SAMPLE_PCM MODEL.bin [MODEL.bin ...]" >&2
    exit 1
fi
: "${VOICEPANEL_CORE_BIN_DIR:?Set to the existing debug SwiftPM bin directory}"
: "${VOICEPANEL_WHISPER_FRAMEWORK_DIR:?Set to the directory containing the existing whisper.framework}"
source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"
core="$VOICEPANEL_CORE_BIN_DIR"
framework="$VOICEPANEL_WHISPER_FRAMEWORK_DIR"
research="$ROOT_DIR/scripts/research"
app="$ROOT_DIR/Sources/VoicePanelApp/Models"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [[ ! -d "$framework/whisper.framework" || ! -e "$core/Modules/VoicePanelCore.swiftmodule" ]]; then
    echo "Missing prebuilt Core module or whisper.framework; no downloads attempted." >&2
    exit 1
fi
objects=("$core"/VoicePanelCore.build/*.swift.o)
if [[ ! -f "${objects[0]}" ]]; then
    echo "Missing debug Core object files." >&2
    exit 1
fi
"$SWIFTC_BIN" "${VOICEPANEL_SWIFTC_ARGS[@]}" -swift-version 5 -O \
    -I "$core/Modules" -F "$framework" -framework whisper \
    -Xlinker -rpath -Xlinker "$framework" \
    "$app/WhisperModelCatalog.swift" "$app/WhisperRuntimeConfiguration.swift" "$app/WhisperRuntime.swift" \
    "$research/ReadinessTrial.swift" "$research/WhisperReadinessProbe.swift" "${objects[@]}" \
    -o "$tmp/probe"
"$tmp/probe" "$tmp" "$@"

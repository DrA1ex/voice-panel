#!/usr/bin/env bash
# Build a research executable in a private scratch package. Production
# VoicePanelMain.swift, Package.swift and all validation contracts stay intact.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT_DIR/scripts/internal/swift-toolchain-env.sh"
if [[ $# != 3 || "$(uname -s)" != Darwin ]]; then
    echo "Usage on macOS: $0 MODEL MANIFEST OUTPUT_DIRECTORY" >&2
    exit 2
fi
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
RESEARCH_SOURCES="$WORK_DIR/Sources/HeadlessASRBenchmark"
mkdir -p "$RESEARCH_SOURCES"
cp -R "$ROOT_DIR/Sources/VoicePanelCore" "$WORK_DIR/Sources/"
cp "$ROOT_DIR/scripts/research/HeadlessASRBenchmark.swift" "$RESEARCH_SOURCES/"
for path in \
    Audio/AudioFileDecoder.swift \
    Diagnostics/DiagnosticLogger.swift \
    Models/WhisperModelCatalog.swift \
    Models/WhisperModelManager.swift \
    Models/WhisperRuntimeConfiguration.swift \
    Models/WhisperRuntime.swift \
    Models/WhisperBoundaryBenchmarkExecutor.swift \
    Recognition/RecognitionEngine.swift \
    Recognition/WhisperBoundaryProcessor.swift
do
    cp "$ROOT_DIR/Sources/VoicePanelApp/$path" "$RESEARCH_SOURCES/"
done

# Reuse the production manifest's exact Whisper binary URL and checksum.
# Fail if its declaration changes rather than silently testing another runtime.
python3 - "$ROOT_DIR/Package.swift" "$WORK_DIR/Package.swift" <<'PY'
import pathlib
import re
import sys
source = pathlib.Path(sys.argv[1]).read_text()
match = re.search(r'\.binaryTarget\(\s*name: "WhisperFramework",\s*url: "([^"]+)",\s*checksum: "([a-f0-9]{64})"\s*\)', source)
if not match:
    raise SystemExit("Cannot locate the pinned production Whisper binary target")
url, checksum = match.groups()
manifest = """// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "VoicePanelASRResearch",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "HeadlessASRBenchmark", targets: ["HeadlessASRBenchmark"])],
    targets: [
        .target(name: "VoicePanelCore"),
        .binaryTarget(name: "WhisperFramework", url: "%s", checksum: "%s"),
        .executableTarget(
            name: "HeadlessASRBenchmark",
            dependencies: ["VoicePanelCore", "WhisperFramework"]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
""" % (url, checksum)
pathlib.Path(sys.argv[2]).write_text(manifest)
PY
"$SWIFT_BIN" build --package-path "$WORK_DIR" "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" \
    -c release --product HeadlessASRBenchmark -Xswiftc -warnings-as-errors
BIN_DIR="$("$SWIFT_BIN" build --package-path "$WORK_DIR" "${VOICEPANEL_SWIFT_BUILD_ARGS[@]}" -c release --show-bin-path)"
# SwiftPM places selected dynamic frameworks alongside the built executable.
# The additional framework lookup path is scoped to the research process.
DYLD_FRAMEWORK_PATH="$BIN_DIR" /usr/bin/time -l "$BIN_DIR/HeadlessASRBenchmark" "$@"

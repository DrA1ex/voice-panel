#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
ARCH="$1"
case "$ARCH" in arm64|x86_64) ;; *) exit 2 ;; esac
BUILD_DIR="${VOICEPANEL_NATURALIZER_BUILD_DIR:-$ROOT_DIR/.build/naturalizer-$ARCH}"
cmake -S "$ROOT_DIR/Native/Naturalizer" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 >&2
cmake --build "$BUILD_DIR" --target voicepanel-naturalizer --parallel 4 >&2
[[ -x "$BUILD_DIR/helper/voicepanel-naturalizer" ]]
printf '%s\n' "$BUILD_DIR"

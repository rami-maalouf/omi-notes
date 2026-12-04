#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./tools/prepare-opus.sh
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
slice="$(uname -m)"
xcrun --sdk macosx swiftc -D OMI_CODEC_TEST \
  -I "modules/apple/Opus.xcframework/ios-${slice}-simulator/Headers" \
  -L "$(pkg-config --variable=libdir opus)" -lopus \
  modules/apple/Audio.swift tools/AudioCheck.swift -o "$work/check"
"$work/check"

#!/bin/zsh
# Builds and runs a dev tool against the extension sources; the tool is this script's name (check.sh is a symlink):
#   render.sh <audio> <out.png> [progress] [hover]   preview → PNG, no Quick Look (LIGHT=1 for light mode)
#   check.sh <audio>...                             FLAC decoder vs AVAudioFile (must match), prints the cutoff
set -euo pipefail
cd "${0:A:h}"
tool=${0:t:r}
mkdir -p build
swiftc -sdk "$(xcrun --show-sdk-path --sdk macosx)" -target arm64-apple-macos14.0 -swift-version 5 -O \
  -module-name WaveformPreview Sources/Extension/*.swift Sources/Shared/*.swift Tools/$tool/main.swift -o build/$tool -suppress-warnings
exec build/$tool "$@"

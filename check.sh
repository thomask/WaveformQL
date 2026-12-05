#!/bin/zsh
# Checks the custom FLAC decoder against AVAudioFile and prints the detected cutoff. usage: ./check.sh <audio>...
set -euo pipefail
cd "${0:A:h}"
mkdir -p build
swiftc -O -swift-version 5 -module-name WaveformPreview Sources/Extension/*.swift Sources/Shared/*.swift \
  Tools/check/main.swift -o build/check 2>&1 | grep -E "error:" || true
exec build/check "$@"

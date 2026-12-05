#!/bin/zsh
# Renders the preview for an audio file to a PNG (no Quick Look involved). See Tools/render/main.swift for args.
set -euo pipefail
cd "${0:A:h}"
mkdir -p build
swiftc -sdk "$(xcrun --show-sdk-path --sdk macosx)" -target arm64-apple-macos14.0 -swift-version 5 -O \
  -module-name WaveformPreview Sources/Extension/*.swift Sources/Shared/*.swift Tools/render/main.swift -o build/render 2>&1 | grep -E "error" || true
exec build/render "$@"

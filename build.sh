#!/bin/zsh
# Builds WaveformQL.app (host app + Quick Look preview extension), installs it to ~/Applications and registers it.
set -euo pipefail
cd "${0:A:h}"

SDK=$(xcrun --show-sdk-path --sdk macosx)
TARGET=arm64-apple-macos14.0
IDENTITY="${IDENTITY:-Apple Development}"
APP=build/WaveformQL.app
APPEX=$APP/Contents/PlugIns/WaveformPreview.appex

rm -rf build
mkdir -p $APP/Contents/MacOS $APPEX/Contents/MacOS

# Extension
swiftc -sdk "$SDK" -target $TARGET -swift-version 5 -O \
  -application-extension -parse-as-library -module-name WaveformPreview \
  Sources/Extension/*.swift Sources/Shared/*.swift \
  -framework QuickLookUI -framework AVFoundation \
  -Xlinker -e -Xlinker _NSExtensionMain \
  -o $APPEX/Contents/MacOS/WaveformPreview
cp Resources/Extension-Info.plist $APPEX/Contents/Info.plist

# Host app
swiftc -sdk "$SDK" -target $TARGET -swift-version 5 -O \
  -module-name WaveformQL Sources/App/*.swift Sources/Shared/*.swift \
  -o $APP/Contents/MacOS/WaveformQL
cp Resources/App-Info.plist $APP/Contents/Info.plist

# Sign inside-out
codesign --force --options runtime --timestamp=none -s "$IDENTITY" \
  --entitlements Resources/Extension.entitlements $APPEX
codesign --force --options runtime --timestamp=none -s "$IDENTITY" $APP

# Install + register
mkdir -p ~/Applications
rm -rf ~/Applications/WaveformQL.app
cp -R $APP ~/Applications/
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$LSREG -f -R ~/Applications/WaveformQL.app
pluginkit -a ~/Applications/WaveformQL.app/Contents/PlugIns/WaveformPreview.appex
pluginkit -e use -i local.waveformql.preview
qlmanage -r >/dev/null 2>&1
qlmanage -r cache >/dev/null 2>&1
echo "Installed. Registered extensions:"
pluginkit -m -v -i local.waveformql.preview

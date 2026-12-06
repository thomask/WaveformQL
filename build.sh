#!/bin/zsh
# Builds WaveformQL.app (host app + Quick Look preview extension + its converter service), installs it to
# ~/Applications and registers it.
#   ./build.sh --release   universal (Apple silicon + Intel) build packed into build/WaveformQL-<version>.dmg, no install
set -euo pipefail
cd "${0:A:h}"

SDK=$(xcrun --show-sdk-path --sdk macosx)
RELEASE=$([[ "${1:-}" == --release ]] && echo 1 || echo 0)
ARCHS=(arm64); (( RELEASE )) && ARCHS=(arm64 x86_64)
IDENTITY="${IDENTITY:-Apple Development}"
APP=build/WaveformQL.app
APPEX=$APP/Contents/PlugIns/WaveformPreview.appex
XPC=$APPEX/Contents/XPCServices/Converter.xpc

rm -rf build
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources $APPEX/Contents/MacOS $XPC/Contents/MacOS

# compile <output> <swiftc args…>: one slice per architecture, joined into one binary
compile() {
  local out=$1; shift
  local slices=()
  for arch in $ARCHS; do
    swiftc -sdk "$SDK" -target $arch-apple-macos14.0 -swift-version 5 -O "$@" -o build/${out:t}-$arch
    slices+=(build/${out:t}-$arch)
  done
  lipo -create $slices -output $out
  rm $slices
}

# Extension
compile $APPEX/Contents/MacOS/WaveformPreview \
  -application-extension -parse-as-library -module-name WaveformPreview \
  Sources/Extension/*.swift Sources/Shared/*.swift \
  -framework QuickLookUI -framework AVFoundation \
  -Xlinker -e -Xlinker _NSExtensionMain
cp Resources/Extension-Info.plist $APPEX/Contents/Info.plist

# Converter service: unsandboxed, inside the extension so only the extension can reach it
compile $XPC/Contents/MacOS/WaveformQLConverter -module-name WaveformQLConverter Sources/Converter/*.swift Sources/Shared/*.swift
cp Resources/Converter-Info.plist $XPC/Contents/Info.plist

# Host app
compile $APP/Contents/MacOS/WaveformQL -module-name WaveformQL Sources/App/*.swift
cp Resources/App-Info.plist $APP/Contents/Info.plist
cp Resources/AppIcon.icns $APP/Contents/Resources/   # drawn by Tools/art
cp LICENSE $APP/Contents/Resources/                  # the GPL: binaries carry the license text

# Sign inside-out
SIGN=(-s "$IDENTITY")
if (( RELEASE )); then
  # Releases: the self-signed "WaveformQL" certificate (Tools/make-signing-identity.sh), so no personal name in the
  # app, yet the same signer every version. Loaded into a throwaway keychain: no prompts, login keychain untouched.
  P12=${WAVEFORMQL_P12:-$HOME/.config/waveformql/signing.p12}
  [[ -f $P12 ]] || { echo "No $P12: run Tools/make-signing-identity.sh once"; exit 1; }
  KC=$PWD/build/signing.keychain-db
  KCPW=$(uuidgen)
  security create-keychain -p $KCPW $KC
  trap "security delete-keychain $KC" EXIT
  security unlock-keychain -p $KCPW $KC
  security import $P12 -k $KC -P waveformql -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k $KCPW $KC >/dev/null
  SIGN=(--keychain $KC -s WaveformQL)
fi
codesign --force --options runtime --timestamp=none $SIGN $XPC
codesign --force --options runtime --timestamp=none $SIGN --entitlements Resources/Extension.entitlements $APPEX
codesign --force --options runtime --timestamp=none $SIGN $APP

if (( RELEASE )); then
  # Disk image: the app, an Applications shortcut to drag it onto, the background from Tools/art and the app icon as
  # the disk's icon. Not notarized: first open needs Privacy & Security → Open Anyway.
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/App-Info.plist)
  [[ -e /Volumes/WaveformQL ]] && { echo "Eject the WaveformQL disk first: its name is needed for the layout"; exit 1; }
  mkdir -p build/dmg/.background
  cp -R $APP build/dmg/
  ln -s /Applications build/dmg/Applications
  cp Resources/DMG-Background.tiff build/dmg/.background/background.tiff
  hdiutil create -quiet -volname WaveformQL -srcfolder build/dmg -fs HFS+ -format UDRW -ov build/rw.dmg
  DEV=$(hdiutil attach -readwrite -noverify -noautoopen build/rw.dmg | head -1 | awk '{print $1}')
  # The window layout lives in the disk's .DS_Store, which only Finder writes. The first time, macOS asks whether this
  # terminal may control Finder. Bounds: 640×400 content plus macOS 26's 32-point title bar.
  osascript <<'OSA'
tell application "Finder"
  tell disk "WaveformQL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 840, 552}
    set opts to icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "WaveformQL.app" of container window to {170, 190}
    set position of item "Applications" of container window to {470, 190}
    update without registering applications
    close
  end tell
end tell
OSA
  for _ in {1..20}; do [[ -f /Volumes/WaveformQL/.DS_Store ]] && break; /bin/sleep 0.5; done
  [[ -f /Volumes/WaveformQL/.DS_Store ]] || { hdiutil detach -quiet $DEV; echo "Finder didn't save the layout"; exit 1; }
  # Disk icon after the layout: Finder's scripting removes it.
  cp Resources/AppIcon.icns /Volumes/WaveformQL/.VolumeIcon.icns
  SetFile -a C /Volumes/WaveformQL
  sync
  hdiutil detach -quiet $DEV
  hdiutil convert -quiet build/rw.dmg -format UDZO -ov -o build/WaveformQL-$VERSION.dmg
  rm -rf build/dmg build/rw.dmg
  echo "Built build/WaveformQL-$VERSION.dmg"
  exit 0
fi

# Install + register
mkdir -p ~/Applications
rm -rf ~/Applications/WaveformQL.app
cp -R $APP ~/Applications/
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$LSREG -f -R ~/Applications/WaveformQL.app
pluginkit -a ~/Applications/WaveformQL.app/Contents/PlugIns/WaveformPreview.appex
pluginkit -e use -i io.github.thomask.waveformql.preview
qlmanage -r >/dev/null 2>&1
qlmanage -r cache >/dev/null 2>&1
echo "Installed. Registered extensions:"
pluginkit -m -v -i io.github.thomask.waveformql.preview

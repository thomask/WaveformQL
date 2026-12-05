#!/bin/zsh
# Builds WaveformQL.app (host app + Quick Look preview extension), installs it to ~/Applications and registers it.
#   ./build.sh --release   universal (Apple silicon + Intel) build packed into build/WaveformQL-<version>.dmg, no install
set -euo pipefail
cd "${0:A:h}"

SDK=$(xcrun --show-sdk-path --sdk macosx)
RELEASE=$([[ "${1:-}" == --release ]] && echo 1 || echo 0)
ARCHS=(arm64); (( RELEASE )) && ARCHS=(arm64 x86_64)
IDENTITY="${IDENTITY:-Apple Development}"
APP=build/WaveformQL.app
APPEX=$APP/Contents/PlugIns/WaveformPreview.appex

rm -rf build
mkdir -p $APP/Contents/MacOS $APPEX/Contents/MacOS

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

# Host app
compile $APP/Contents/MacOS/WaveformQL -module-name WaveformQL Sources/App/*.swift Sources/Shared/*.swift
cp Resources/App-Info.plist $APP/Contents/Info.plist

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
codesign --force --options runtime --timestamp=none $SIGN --entitlements Resources/Extension.entitlements $APPEX
codesign --force --options runtime --timestamp=none $SIGN $APP

if (( RELEASE )); then
  # Disk image with an Applications shortcut to drag onto. Not notarized: first open needs Privacy & Security → Open Anyway.
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/App-Info.plist)
  mkdir build/dmg
  cp -R $APP build/dmg/
  ln -s /Applications build/dmg/Applications
  hdiutil create -quiet -volname WaveformQL -srcfolder build/dmg -ov -format UDZO build/WaveformQL-$VERSION.dmg
  rm -rf build/dmg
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

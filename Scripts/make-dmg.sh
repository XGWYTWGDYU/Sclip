#!/bin/bash
# Packs a built Sclip.app into a disk image: Scripts/make-dmg.sh <Sclip.app> <output folder>
set -euo pipefail
app="$1"; output="$2"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
[ "$(lipo -archs "$app/Contents/MacOS/Sclip")" = arm64 ] || { echo "Sclip.app is not arm64 only" >&2; exit 1; }
[ "$(lipo -archs "$app/Contents/Frameworks/libonnxruntime.1.dylib")" = arm64 ] || { echo "ONNX Runtime is not arm64 only" >&2; exit 1; }
for file in LICENSE THIRD_PARTY_NOTICES.md Apache-2.0.txt ONNXRuntime-LICENSE.txt ONNXRuntime-ThirdPartyNotices.txt; do
  [ -s "$app/Contents/Resources/$file" ] || { echo "Missing license file: $file" >&2; exit 1; }
done
codesign --verify --deep --strict "$app"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
ditto "$app" "$staging/Sclip.app"
ln -s /Applications "$staging/Applications"
mkdir -p "$output"
dmg="$output/Sclip-$version-arm64.dmg"
hdiutil create -volname "Sclip $version" -srcfolder "$staging" -fs HFS+ -format UDZO -ov -quiet "$dmg"
hdiutil verify -quiet "$dmg"
(cd "$output" && shasum -a 256 "$(basename "$dmg")" | tee "$(basename "$dmg").sha256")

#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"
# SCLIP_BUILD_DIR moves everything that is built (intermediates and Sclip.app) to another disk.
if [ -n "${SCLIP_BUILD_DIR:-}" ]; then
  derived="$SCLIP_BUILD_DIR/DerivedData"; output="$SCLIP_BUILD_DIR"
else
  derived="$project_dir/.build/DerivedData"; output="$project_dir/build"
fi
app="$output/Sclip.app"
if [ ! -f Sclip/Resources/Sclip.icns ]; then
  iconset="$(mktemp -d)/Sclip.iconset"
  swift Scripts/make-icon.swift "$iconset"
  iconutil -c icns "$iconset" -o Sclip/Resources/Sclip.icns
fi
command -v xcodegen >/dev/null 2>&1 && xcodegen generate --quiet
configuration="${1:-Release}"
xcodebuild -project Sclip.xcodeproj -scheme Sclip -configuration "$configuration" \
  -derivedDataPath "$derived" build | grep -E "error|warning: unre|BUILD" || [ "${PIPESTATUS[0]}" -eq 0 ]  # A failed build must not package an old app.
mkdir -p "$output"
rm -rf "$app"
ditto "$derived/Build/Products/$configuration/Sclip.app" "$app"
# The app is signed as project.yml says (CODE_SIGN_IDENTITY, ad-hoc by default). With a certificate, macOS privacy grants
# (Screen Recording, Accessibility) survive rebuilds. To use one without editing project.yml, name it (or its SHA-1) in
# SCLIP_SIGN_IDENTITY or in Scripts/signing.local, which git ignores.
identity="${SCLIP_SIGN_IDENTITY:-$(cat Scripts/signing.local 2>/dev/null || true)}"
if [ "$identity" = "-" ]; then
  # No hardened runtime: without a common team it would refuse to load the bundled library.
  codesign --force --deep --entitlements Sclip/Sclip.entitlements --sign - "$app"
elif [ -n "$identity" ]; then
  codesign --force --deep --options runtime --timestamp=none \
    --entitlements Sclip/Sclip.entitlements --sign "$identity" "$app"
fi
codesign --verify --deep --strict "$app"
# Only the finished app should be known to Launch Services, so URLs and reopening never start a second copy.
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for stale in "$derived"/Build/Products/*/Sclip.app; do [ -d "$stale" ] && "$lsregister" -u "$stale" 2>/dev/null || true; done
"$lsregister" -f "$app"
echo "应用已生成：$app"

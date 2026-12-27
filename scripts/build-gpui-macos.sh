#!/bin/bash
# A separate bundle keeps development builds out of the installed app's settings and permissions.
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
profile="${1:-release}"
name="Etch Preview"
identifier=com.etch.screenshot.preview
case "$profile" in
  debug)
    # Keep the authorized Release entry identifiable in Privacy & Security.
    name="Etch Preview Debug"
    identifier=com.etch.screenshot.preview.debug
    cargo build --locked -p etch-desktop
    ;;
  release) cargo build --locked -p etch-desktop --release ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 2 ;;
esac
root="${CARGO_TARGET_DIR:-target}/$profile"
bundle="${ETCH_PACKAGE_DIRECTORY:-$root}/Etch Preview.app"
mkdir -p "$bundle/Contents/"{MacOS,Resources}
cp "$root/etch-desktop" "$bundle/Contents/MacOS/EtchPreview"
cp "$root/EtchOCRHelper" "$bundle/Contents/MacOS/"
cp native/Resources/AppIcon.icns LICENSE docs/THIRD-PARTY-NOTICES.md "$bundle/Contents/Resources/"
plist="$bundle/Contents/Info.plist"
cp native/Info.plist "$plist"
plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
plutil -replace CFBundleExecutable -string EtchPreview "$plist"
plutil -replace CFBundleName -string "$name" "$plist"
plutil -replace CFBundleDisplayName -string "$name" "$plist"
plutil -replace CFBundleShortVersionString -string 3.0.0 "$plist"
plutil -replace CFBundleVersion -string 12 "$plist"
plutil -replace LSUIElement -bool false "$plist"
plutil -replace NSScreenCaptureUsageDescription -string "Etch 仅在你发起截图时读取所选屏幕，供你在本地框选、标注和复制。" "$plist"
plutil -lint "$plist"
if [[ -n "${ETCH_SIGN_IDENTITY:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$ETCH_SIGN_IDENTITY" "$bundle/Contents/MacOS/EtchOCRHelper"
  codesign --force --options runtime --timestamp --sign "$ETCH_SIGN_IDENTITY" "$bundle"
else
  codesign --force --sign - "$bundle/Contents/MacOS/EtchOCRHelper"
  codesign --force --sign - "$bundle"
fi
codesign --verify --deep --strict "$bundle"
printf '%s\n' "$bundle"

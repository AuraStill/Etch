#!/bin/bash
# Build only. Open this fixture manually before controlled desktop acceptance.
set -euo pipefail
cd "$(dirname "$0")/.."
out=target/rc2
bundle="$out/Etch Test Scene.app"
mkdir -p "$bundle/Contents/MacOS" "$out/modules"
xcrun swiftc -O -module-cache-path "$out/modules" scripts/fixtures/EtchTestScene.swift -o "$bundle/Contents/MacOS/EtchTestScene"
plist="$bundle/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleExecutable -string EtchTestScene "$plist"
plutil -insert CFBundleName -string "Etch Test Scene" "$plist"
plutil -insert CFBundleIdentifier -string com.etch.screenshot.testscene "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleVersion -string 1 "$plist"
codesign --force --sign - "$bundle"

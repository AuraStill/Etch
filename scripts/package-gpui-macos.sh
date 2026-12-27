#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-gpui-macos.sh release
out="${ETCH_PACKAGE_DIRECTORY:-${CARGO_TARGET_DIR:-target}/release}"
app="$out/Etch Preview.app"
dmg="$out/Etch-Preview-3.0.0-rc.4-$(uname -m).dmg"
stage="$(mktemp -d "$out/etch-dmg.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Etch Preview.app"
ln -s /Applications "$stage/Applications"
codesign --verify --deep --strict "$stage/Etch Preview.app"
hdiutil create -ov -format UDZO -volname 'Etch Preview' -srcfolder "$stage" "$dmg"
if [[ -n "${ETCH_SIGN_IDENTITY:-}" ]]; then
  codesign --force --timestamp --sign "$ETCH_SIGN_IDENTITY" "$dmg"
fi
hdiutil verify "$dmg"
shasum -a 256 "$dmg"

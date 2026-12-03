#!/bin/zsh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
app_path="$project_dir/native/build/Etch.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project_dir/native/Info.plist")"
dmg_path="$project_dir/native/build/Etch-${version}-$(uname -m).dmg"
stage_dir="$(mktemp -d /private/tmp/etch-release.XXXXXX)"

"$project_dir/scripts/build-native.sh"

cleanup() {
  rm -rf "$stage_dir"
}
trap cleanup EXIT

ditto "$app_path" "$stage_dir/Etch.app"
ln -s /Applications "$stage_dir/Applications"
hdiutil create \
  -volname Etch \
  -srcfolder "$stage_dir" \
  -ov \
  -format UDZO \
  "$dmg_path"

codesign --verify --deep --strict --verbose=2 "$app_path"
echo "Release app: $app_path"
echo "Release DMG: $dmg_path"

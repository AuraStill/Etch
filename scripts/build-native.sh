#!/bin/zsh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d /Applications/Xcode.app ]]; then
    xcode_dir=/Applications/Xcode.app/Contents/Developer
  elif [[ -d /Applications/Xcode-beta.app ]]; then
    xcode_dir=/Applications/Xcode-beta.app/Contents/Developer
  else
    xcode_dir="$(xcode-select -p)"
  fi
else
  xcode_dir="$DEVELOPER_DIR"
fi
build_root="$project_dir/native/.build"
app_dir="$project_dir/native/build/Etch.app"
helper_dir="$app_dir/Contents/Helpers"

cd "$project_dir"
cargo build --manifest-path native/RustCore/Cargo.toml --release

DEVELOPER_DIR="$xcode_dir" \
CLANG_MODULE_CACHE_PATH="$build_root/clang-cache" \
swift build \
  --package-path native \
  --configuration release \
  --cache-path "$build_root/swiftpm-cache" \
  --config-path "$build_root/swiftpm-config" \
  --security-path "$build_root/swiftpm-security"

DEVELOPER_DIR="$xcode_dir" \
CLANG_MODULE_CACHE_PATH="$build_root/clang-cache" \
swift build \
  --package-path native \
  --product EtchOCRHelper \
  --configuration release \
  --cache-path "$build_root/swiftpm-cache" \
  --config-path "$build_root/swiftpm-config" \
  --security-path "$build_root/swiftpm-security"

rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$build_root/release/Etch" "$app_dir/Contents/MacOS/Etch"
mkdir -p "$helper_dir"
cp "$build_root/release/EtchOCRHelper" "$helper_dir/EtchOCRHelper"
cp native/Info.plist "$app_dir/Contents/Info.plist"
cp native/Resources/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"
mkdir -p "$app_dir/Contents/Resources/ReferenceAssets"
cp native/Resources/ReferenceAssets/etch-app-mark.png "$app_dir/Contents/Resources/ReferenceAssets/"
cp docs/THIRD-PARTY-NOTICES.md "$app_dir/Contents/Resources/THIRD-PARTY-NOTICES.md"

strip -x "$app_dir/Contents/MacOS/Etch"
codesign --force --deep --sign - "$app_dir"
codesign --verify --deep --strict --verbose=2 "$app_dir"

echo "Native app: $app_dir"
du -sh "$app_dir"

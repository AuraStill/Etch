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

cd "$project_dir"
cargo fmt --manifest-path native/RustCore/Cargo.toml -- --check
cargo test --manifest-path native/RustCore/Cargo.toml
cargo clippy --manifest-path native/RustCore/Cargo.toml --all-targets --all-features -- -D warnings -W clippy::perf -W clippy::cognitive_complexity
# Swift links the release static library directly. Build it after Rust tests so
# bridge tests cannot accidentally exercise a stale pre-change library.
cargo build --manifest-path native/RustCore/Cargo.toml --release

DEVELOPER_DIR="$xcode_dir" \
CLANG_MODULE_CACHE_PATH="$build_root/clang-cache" \
swift test \
  --package-path native \
  --cache-path "$build_root/swiftpm-cache" \
  --config-path "$build_root/swiftpm-config" \
  --security-path "$build_root/swiftpm-security"

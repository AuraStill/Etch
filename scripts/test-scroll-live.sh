#!/bin/zsh
# Optional on-device test. Uses only its own offline WebKit windows.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && ! -d /Applications/Xcode.app && -d /Applications/Xcode-beta.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
fi
cargo build --quiet --manifest-path native/RustCore/Cargo.toml --release
swift build --package-path native --build-tests
bin="$(swift build --package-path native --show-bin-path)"
if [[ -f "$bin/libEtchKit.a" ]]; then
  kit=(-I "$bin" -L "$bin" -lEtchKit)
else
  kit=(-I "$bin/Modules" "$bin"/EtchKit.build/*.swift.o "$bin"/EtchText.build/*.swift.o "$bin"/CEtchNativeSupport.build/*.m.o)
fi
swiftc -parse-as-library -swift-version 5 -warnings-as-errors "${kit[@]}" \
  -I native/NativeSupport/include -I native/Sources/CEtchCore \
  -L native/RustCore/target/release -letch_core -lc++ \
  -framework Carbon -framework AppKit -framework ScreenCaptureKit -framework CoreVideo \
  -framework CoreMedia -framework ImageIO -framework Accelerate -framework Vision \
  scripts/ScrollLiveCheck.swift -o "$bin/ScrollLiveCheck"
"$bin/ScrollLiveCheck" "$@"

#!/bin/zsh
# Compare the current native sources to v2.3.0 without touching the user's clipboard.
set -euo pipefail
cd "$(dirname "$0")/.."
project="$PWD"
if [[ -z "${DEVELOPER_DIR:-}" && ! -d /Applications/Xcode.app && -d /Applications/Xcode-beta.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
fi
work="$(mktemp -d /private/tmp/etch-benchmark.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
git archive v2.3.0 native | tar -xf - -C "$work"

build_benchmark() {
  local src="$1/native" version="$2" srcdir="$work/$2" flags=()
  mkdir -p "$srcdir"
  cargo build --locked --release --manifest-path "$src/RustCore/Cargo.toml" >&2
  swift build -c release --package-path "$src" >&2
  cp "$src"/Sources/EtchKit/*.swift "$srcdir"
  cp "$project/scripts/benchmarks/main.swift" "$srcdir"
  # Access private ImageIO encoding in this temporary benchmark module only.
  if [[ "$version" = 2.3.0 ]]; then flags=(-D BASELINE); fi
  cat >> "$srcdir/NativeSupport.swift" <<'SWIFT'

extension NativeImage {
    static func benchmarkPNG(_ image: EtchImage) throws -> Data {
        #if !BASELINE
        if let png = RustClipboard.png(image) { return png }
        #endif
        return try encodedData(image.cgImage, type: "public.png")
    }
}
SWIFT
  swiftc -swift-version 5 -O -whole-module-optimization "${flags[@]}" \
    -target "$(uname -m)-apple-macosx13.0" -I "$src/.build/release" \
    -I "$src/Sources/CEtchCore" -I "$src/NativeSupport/include" \
    -L "$src/RustCore/target/release" -letch_core -lc++ -framework AppKit \
    -framework ScreenCaptureKit -framework CoreVideo -framework CoreMedia \
    -framework Accelerate -framework Carbon -framework ImageIO \
    "$src/.build/release/"{CEtchNativeSupport,EtchText}.o "$srcdir"/*.swift -o "$srcdir/run"
}

build_benchmark "$work" 2.3.0
build_benchmark "$project" 2.4.0
cd "$work"
./2.3.0/run fixtures 0 2.3.0
echo 'version,round,fixture,stage,sample,ms,png_or_rgba_bytes'
for round in 1 2 3 4; do
  versions=(2.3.0 2.4.0)
  if (( round % 2 == 0 )); then versions=(2.4.0 2.3.0); fi
  for version in "${versions[@]}"; do
    "./$version/run" "$round" 10 "$version"
  done
done

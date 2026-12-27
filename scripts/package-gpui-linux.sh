#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(python3 -B scripts/release_version.py --debian)"
cargo build --locked --release -p etch-desktop
out="${CARGO_TARGET_DIR:-target}/release"
arch="$(dpkg --print-architecture)"
stage="$(mktemp -d "$out/etch-deb.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
install -Dm755 "$out/etch-desktop" "$stage/usr/bin/etch-preview"
install -Dm644 native/Sources/EtchKit/Abyss/mark.png "$stage/usr/share/pixmaps/etch-preview.png"
install -Dm644 docs/THIRD-PARTY-NOTICES.md "$stage/usr/share/doc/etch-preview/THIRD-PARTY-NOTICES.md"
install -Dm644 LICENSE "$stage/usr/share/doc/etch-preview/copyright"
install -Dm644 packaging/com.etch.screenshot.preview.desktop "$stage/usr/share/applications/com.etch.screenshot.preview.desktop"
mkdir -p "$stage/DEBIAN"
chmod 755 "$stage"
# Resolve the actual binary's ELF dependencies on the build runner.
mkdir -p "$stage/debian"
cat > "$stage/debian/control" <<'EOF'
Source: etch-preview
Section: graphics
Priority: optional
Maintainer: Etch contributors <noreply@users.noreply.github.com>

Package: etch-preview
Architecture: any
Description: Etch desktop preview
EOF
deps="$(cd "$stage" && dpkg-shlibdeps -O usr/bin/etch-preview | sed -n 's/^shlibs:Depends=//p')"
test -n "$deps"
unlink "$stage/debian/control"
rmdir "$stage/debian"
cat > "$stage/DEBIAN/control" <<EOF
Package: etch-preview
Version: $version
Section: graphics
Priority: optional
Architecture: $arch
Maintainer: Etch contributors <noreply@users.noreply.github.com>
Depends: $deps, libvulkan1, libxkbcommon-x11-0
Recommends: tesseract-ocr, tesseract-ocr-eng, tesseract-ocr-chi-sim, tesseract-ocr-chi-tra, fonts-noto-cjk, xdg-desktop-portal
Description: Etch screenshot and annotation desktop preview
EOF
deb="$out/etch-preview_${version}_$arch.deb"
dpkg-deb --build --root-owner-group "$stage" "$deb"
dpkg-deb --info "$deb"
dpkg-deb --contents "$deb"
sha256sum "$deb"

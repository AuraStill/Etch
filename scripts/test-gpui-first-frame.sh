#!/bin/bash
# Local synthetic sample buffers only. No display or permission required.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/etch-first-frame.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun clang -fobjc-arc -fblocks -mmacosx-version-min=13.0 -O2 \
  -Wno-deprecated-declarations -Werror=unguarded-availability-new \
  scripts/fixtures/FirstFrame.m -o "$work/first-frame" \
  -framework AppKit -framework ApplicationServices -framework Accelerate \
  -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework ScreenCaptureKit
"$work/first-frame"

#!/bin/bash
# Opt-in test on a dedicated macOS desktop. A probe only registers and
# immediately releases each combination. No keyboard input or settings.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/etch-hotkey.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
case "${1:-}" in
  closed)
    xcrun clang -Wall -Wextra -Werror -O2 -fobjc-arc scripts/fixtures/HotkeyLifecycle.m \
      -o "$work/keys" -framework Carbon -framework Foundation
    "$work/keys"
    expected=$'1,0\n2,0'
    ;;
  default) expected=$'1,-9878\n2,0' ;;
  alternate) expected=$'1,0\n2,-9878' ;;
  *) echo "usage: $0 closed|default|alternate" >&2; exit 2 ;;
esac
xcrun clang -Wall -Wextra -Werror -O2 scripts/fixtures/HotkeyCheck.c -o "$work/probe" -framework Carbon
"$work/probe" >"$work/result"
cat "$work/result"
[[ "$(tail -n 2 "$work/result")" == "$expected" ]]

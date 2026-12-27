#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-release}" in
  release|debug) exec python3 -B scripts/macos_release.py "${1:-release}" ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 2 ;;
esac

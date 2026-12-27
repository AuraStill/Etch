#!/bin/bash
# Synthetic input only. Build a disposable fault-injection copy of the helper,
# leaving both the release binary and its sources untouched.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/etch-vision.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
swift=(xcrun swiftc -O -module-cache-path "$work/modules" -target "$(uname -m)-apple-macosx13.0")
"${swift[@]}" -parse-as-library -emit-module -module-name EtchText -emit-module-path "$work/EtchText.swiftmodule" -c native/Sources/EtchText/RecognizedLine.swift -o "$work/EtchText.o"
"${swift[@]}" scripts/fixtures/OCRProbe.swift -o "$work/probe"
# Only the middle tile has both 128-pixel margins. Count successful fallback
# attempts, then force both attempts to fail and require an empty reply.
awk '/^    let request = VNRecognizeTextRequest\(\)/ {
    print "    if tile.height == 1356 {"
    print "        if fallback { fputs(\"fallback\\n\", stderr) }"
    print "        if !fallback || ProcessInfo.processInfo.environment[\"FORCE_BOTH\"] != nil {"
    print "            if ProcessInfo.processInfo.environment[\"FORCE_GENERIC\"] != nil {"
    print "                throw NSError(domain: \"Foundation._GenericObjCError\", code: 0)"
    print "            }"
    print "            throw NSError(domain: VNErrorDomain, code: VNErrorCode.operationFailed.rawValue)"
    print "        }"
    print "    }"
} {print}' native/Sources/EtchOCRHelper/main.swift > "$work/main.swift"
"${swift[@]}" -I "$work" "$work/EtchText.o" "$work/main.swift" -o "$work/injected"
"$work/probe" 1 "$work/injected" 2>"$work/events"
test "$(grep -c '^fallback$' "$work/events")" = 1
if FORCE_BOTH=1 "$work/probe" 1 "$work/injected" >"$work/output" 2>"$work/events"; then exit 1; fi
test "$(grep -c '^fallback$' "$work/events")" = 1
grep '^1,0,5,false,0,' "$work/output"
FORCE_GENERIC=1 "$work/probe" 1 "$work/injected" 2>"$work/events"
test "$(grep -c '^fallback$' "$work/events")" = 1
if FORCE_GENERIC=1 FORCE_BOTH=1 "$work/probe" 1 "$work/injected" >"$work/output" 2>"$work/events"; then exit 1; fi
test "$(grep -c '^fallback$' "$work/events")" = 1
grep '^1,0,7,false,0,' "$work/output"
helper="${2:-target/release/Etch Preview.app/Contents/MacOS/EtchOCRHelper}"
"$work/probe" "${1:-12}" "$helper"
"${swift[@]}" scripts/fixtures/OCRMatrix.swift -o "$work/matrix"
"$work/matrix" --check "$helper"

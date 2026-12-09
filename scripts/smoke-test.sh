#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
build="$root/build"
encoder="$build/Notes.app/Contents/MacOS/lame"
if [[ ! -x "$encoder" ]]; then
    "$root/scripts/build.sh"
fi

temp="$(/usr/bin/mktemp -d "$build/smoke.XXXXXXXX")"
trap '/bin/rm -rf "$temp"' EXIT
/usr/bin/say -v Samantha -o "$temp/english-test.aiff" 'Can you share your screen? I can see the presentation now.'
/usr/bin/swiftc -swift-version 6 -target arm64-apple-macosx26.0 \
    -module-cache-path "$build/module-cache" \
    "$root/Sources/Audio.swift" "$root/Sources/Recording.swift" "$root/Tests/Smoke.swift" -o "$temp/smoke"
"$temp/smoke" "$temp/english-test.aiff" "$temp/export" "$encoder"

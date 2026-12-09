#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
build="$root/build"
app="$build/Notes.app"
lame_archive="$root/third_party/lame-4.0.tar.gz"

mkdir -p "$build" "$app/Contents/MacOS" "$app/Contents/Resources"
/usr/bin/shasum -a 256 "$lame_archive" | /usr/bin/awk '
    $1 == "3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb" { valid = 1 }
    END { if (!valid) print "Unexpected LAME source checksum." > "/dev/stderr"; exit !valid }
'

codec="$(/usr/bin/mktemp -d "$build/lame.XXXXXXXX")"
trap '/bin/rm -rf "$codec"' EXIT
/usr/bin/tar -xzf "$lame_archive" -C "$codec"
(
    cd "$codec/lame-4.0"
    export MACOSX_DEPLOYMENT_TARGET=26.0
    ac_cv_prog_cc_c23=no CFLAGS='-O2 -Wno-implicit-function-declaration' \
        ./configure --enable-static --disable-shared --disable-decoder --disable-gtktest
    /usr/bin/make -j 6 CPPFLAGS='-include locale.h'
) > "$build/lame-build.log" 2>&1 || {
    /usr/bin/tail -40 "$build/lame-build.log" >&2
    exit 1
}

/usr/bin/install -m 755 "$codec/lame-4.0/frontend/lame" "$app/Contents/MacOS/lame"
/bin/cp "$root/Info.plist" "$app/Contents/Info.plist"
/bin/cp "$root"/third_party/LAME-*.txt "$lame_archive" "$app/Contents/Resources/"
/usr/bin/swiftc -swift-version 6 -target arm64-apple-macosx26.0 \
    -module-cache-path "$build/module-cache" -O "$root"/Sources/*.swift -o "$app/Contents/MacOS/Notes"
/usr/bin/codesign --force --sign - "$app/Contents/MacOS/lame"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$root/Info.plist")"
archive="$build/Notes-$version.zip"
/usr/bin/ditto -c -k --norsrc --keepParent "$app" "$archive"
printf '%s\n' "$app" "$archive"

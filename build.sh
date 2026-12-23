#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="$PWD/离席锁屏.app"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
compile() {
  nice -n 15 swiftc -j 1 -num-threads 1 -whole-module-optimization -target arm64-apple-macos13.0 Presence.swift "$@"
}
compile Tests.swift -o "$tmp/tests"
"$tmp/tests"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
compile App.swift -o "$app/Contents/MacOS/AwayLock"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

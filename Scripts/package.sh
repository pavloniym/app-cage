#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C

./build.sh
work="$(mktemp -d "$PWD/.build/package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
archive="App-Cage-arm64.zip"
ditto -c -k --keepParent --norsrc --noextattr --noacl 'dist/App Cage.app' "$work/$archive"
ditto -x -k "$work/$archive" "$work/unpacked"
codesign --verify --deep --strict "$work/unpacked/App Cage.app"
mv "$work/$archive" "dist/$archive"
cd dist
shasum -a 256 "$archive" > "$archive.sha256"
cat "$archive.sha256"

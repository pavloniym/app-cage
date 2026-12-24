#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export LC_ALL=C
export MACOSX_DEPLOYMENT_TARGET=14.0
if [[ "$(uname -s)" != Darwin ]]; then
    echo 'Для сборки требуется macOS.' >&2
    exit 1
fi
if [[ -x .build/toolchain/go/bin/go ]]; then
    export PATH="$PWD/.build/toolchain/go/bin:$PATH"
fi
if ! command -v go >/dev/null; then
    echo 'Установите Go 1.26 или новее.' >&2
    exit 1
fi
app="dist/App Cage.app"
bin="$PWD/$app/Contents/MacOS"
resources="$PWD/$app/Contents/Resources"
mkdir -p "$bin" "$resources" .build/AppIcon.iconset .build/router
# Remove the obsolete unrestricted helper from incremental builds.
rm -f "$bin/CageUplink"
cp Resources/Info.plist "$app/Contents/Info.plist"
swift Scripts/Icon.swift .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$resources/AppIcon.icns"
(
    cd Gateway
    export CGO_ENABLED=0 GOARCH=arm64
    go build -mod=readonly -trimpath -tags restricted -ldflags="-s -w" -o "$bin/CageVPN" .
    go build -mod=readonly -trimpath -tags link -ldflags="-s -w" -o "$bin/CageLink" .
    GOOS=linux go build -mod=readonly -trimpath -ldflags="-s -w" -o ../.build/router/init ./router
    go list -m -f '{{if not .Main}}{{.Path}} {{.Version}} {{.Dir}}{{end}}' all |
    while read -r name version dir; do
        if [[ -f "$dir/LICENSE" ]]; then
            printf '\n\n%s %s\n\n' "$name" "$version"
            cat "$dir/LICENSE"
        fi
    done > "$resources/ThirdParty.txt"
    cat "$(go env GOROOT)/LICENSE" >> "$resources/ThirdParty.txt"
)
python3 Scripts/Router.py "$resources"
flags=(-swift-version 5 -parse-as-library -O -target arm64-apple-macos14.0)
swiftc "${flags[@]}" Shared/*.swift Guest/*.swift -o "$bin/CageGuest"
swiftc "${flags[@]}" Shared/*.swift Sources/*.swift -o "$bin/AppCage"
for executable in AppCage CageGuest CageLink CageVPN; do
    lipo "$bin/$executable" -verify_arch arm64
done
for helper in CageGuest CageLink CageVPN; do
    codesign --force --sign - --options runtime "$bin/$helper"
done
codesign --force --sign - --options runtime --entitlements Resources/AppCage.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
printf 'Собрано: %s/%s\n' "$PWD" "$app"

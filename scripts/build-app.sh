#!/bin/bash
# Builds build/Ferry.app. Pass "debug" for a build that supports --demo (a simulated phone).
set -euo pipefail
cd "$(dirname "$0")/.."
config="${1:-release}"
out="build"; [ "$config" = debug ] && out="build/debug"
app="$out/Ferry.app"

swift build -c "$config" --product Ferry
binary="$(swift build -c "$config" --show-bin-path)/Ferry"

if [ ! -f Resources/Ferry.icns ]; then
    icons="$(mktemp -d)"
    swift scripts/make-icon.swift "$icons/Ferry.iconset"
    iconutil -c icns "$icons/Ferry.iconset" -o Resources/Ferry.icns
    rm -rf "$icons"
fi

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/Ferry"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/Ferry.icns "$app/Contents/Resources/"
codesign --force --sign - "$app"
echo "Built $app"

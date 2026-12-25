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

./scripts/bundle.sh "$binary" "$app"
echo "Built $app"

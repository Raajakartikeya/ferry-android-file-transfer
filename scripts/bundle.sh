#!/bin/bash
# Usage: bundle.sh <executable> <output.app>   Wraps an executable in a signed app bundle.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
binary="$1"; app="$2"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/Ferry"
cp "$root/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$root/Resources/Ferry.icns" "$app/Contents/Resources/"
codesign --force --sign - "$app"

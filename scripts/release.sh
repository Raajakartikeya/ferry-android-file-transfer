#!/bin/bash
# Builds dist/Ferry.dmg for Apple silicon and Intel Macs.
set -euo pipefail
cd "$(dirname "$0")/.."

pids=()
for arch in arm64 x86_64; do
    swift build -c release --product Ferry --triple "$arch-apple-macosx14.0" --scratch-path ".build/$arch" &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done

binary() { echo "$(swift build -c release --triple "$1-apple-macosx14.0" --scratch-path ".build/$1" --show-bin-path)/Ferry"; }
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
lipo -create "$(binary arm64)" "$(binary x86_64)" -output "$stage/Ferry"
mkdir "$stage/dmg"
./scripts/bundle.sh "$stage/Ferry" "$stage/dmg/Ferry.app"
ln -s /Applications "$stage/dmg/Applications"

mkdir -p dist
rm -f dist/Ferry.dmg
hdiutil create -quiet -volname Ferry -srcfolder "$stage/dmg" -format UDZO dist/Ferry.dmg
(cd dist && shasum -a 256 Ferry.dmg | tee Ferry.dmg.sha256)

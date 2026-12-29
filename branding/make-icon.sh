#!/bin/sh
# Makes the app's icon and the README's picture from icon.svg. Run it after changing icon.svg, and commit the results.
# Needs only Xcode's command line tools.
set -eu
cd "$(dirname "$0")"
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
SET="$OUT/AppIcon.iconset"
mkdir "$SET"
swiftc render.swift -o "$OUT/render"
for s in 16 32 128 256 512; do
  "$OUT/render" icon.svg $s "$SET/icon_${s}x${s}.png"
  "$OUT/render" icon.svg $((s * 2)) "$SET/icon_${s}x${s}@2x.png"
done
iconutil --convert icns "$SET" --output ../remote-mac/app/AppIcon.icns
cp "$SET/icon_256x256.png" icon-256.png
echo "made remote-mac/app/AppIcon.icns and branding/icon-256.png"

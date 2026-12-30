#!/bin/sh
# Makes build/Nubo-Dock.dmg from build/Nubo Dock.app: the app and a link to Applications. build.sh runs it for a release.
# With NOTARY_PROFILE the disk image is notarized too, so that macOS opens it without a warning.
set -eu
cd "$(dirname "$0")"
OUT=${OUT:-build}
APP="$OUT/Nubo Dock.app"; DMG="$OUT/Nubo-Dock.dmg"
CERT=${SIGN_CERT:-Developer ID Application: NUBO SOFTWARE LTD (5YDLEJ7LB4)}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/d"
ditto "$APP" "$T/d/Nubo Dock.app"
ln -s /Applications "$T/d/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Nubo Dock" -srcfolder "$T/d" -fs HFS+ -format ULFO "$DMG"
ID=$(security find-identity -p codesigning | awk -v n="\"$CERT\"" 'index($0, n) { print $2; exit }')
if [ -n "${NOTARY_PROFILE:-}" ]; then
  [ -n "$ID" ] || { echo "error: notarizing needs the Developer ID certificate \"$CERT\""; exit 1; }
  codesign --force --timestamp --sign "$ID" "$DMG"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
else codesign --force --timestamp=none --sign "${ID:--}" "$DMG"; fi
echo "made $DMG"

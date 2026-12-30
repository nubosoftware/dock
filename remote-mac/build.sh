#!/bin/sh
# Builds build/Nubo Dock.app. Needs Blood 0.0.25, Xcode's command line tools and CMake.
set -eu
cd "$(dirname "$0")"
BLOOD=${BLOOD:-$HOME/.blood/bin/blood}
OUT=${OUT:-build}
APP="$OUT/Nubo Dock.app"
# A new bundle, so that a running copy is not changed underneath.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Made by ../branding/make-icon.sh.
cp app/AppIcon.icns THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
(cd core && "$BLOOD" build rd --emit staticlib --opt 3 --emit-header ../build/rd_core.h -o ../build/librd_core.a)
# libdatachannel (WebRTC data channels, over UDP) and Mbed TLS, as static libraries. Rebuilt when deps.sh's key changes.
# The git submodules in third_party must be there: git submodule update --init --recursive
. ./deps.sh
if [ "$(cat "$STAMP" 2>/dev/null)" != "$DEPS_KEY" ]; then
  [ -f third_party/libdatachannel/CMakeLists.txt ] && [ -f third_party/mbedtls/CMakeLists.txt ] || { echo "error: run git submodule update --init --recursive"; exit 1; }
  rm -rf "$D"; mkdir -p "$D"
  # Not fatal warnings: this clang rejects a string initializer in Mbed TLS 3.6.2.
  cmake -S third_party/mbedtls -B "$D/build-mbedtls" $COMMON $MBED_FLAGS > "$D/mbedtls.log" 2>&1 \
    && cmake --build "$D/build-mbedtls" -j8 >> "$D/mbedtls.log" 2>&1 && cmake --install "$D/build-mbedtls" >> "$D/mbedtls.log" 2>&1 \
    || { tail -30 "$D/mbedtls.log"; echo "error: building Mbed TLS failed, see $D/mbedtls.log"; exit 1; }
  # libdatachannel includes the Mbed TLS headers too, so it needs the same user config.
  cmake -S third_party/libdatachannel -B "$D/build-ldc" $COMMON $LDC_FLAGS \
      "-DCMAKE_C_FLAGS=-DMBEDTLS_USER_CONFIG_FILE=\\\"$UC\\\" $MAP" "-DCMAKE_CXX_FLAGS=-DMBEDTLS_USER_CONFIG_FILE=\\\"$UC\\\" $MAP" > "$D/ldc.log" 2>&1 \
    && cmake --build "$D/build-ldc" -j8 --target datachannel-static >> "$D/ldc.log" 2>&1 \
    || { tail -30 "$D/ldc.log"; echo "error: building libdatachannel failed, see $D/ldc.log"; exit 1; }
  printf '%s\n' "$DEPS_KEY" > "$STAMP"
fi
# Updates are only for a build that names a feed and the public key for it. Any other build has no updater at all, so that an
# app somebody made from source never replaces itself with another one.
UPD=
if [ -n "${UPDATE_FEED:-}" ]; then
  : "${UPDATE_KEY:?set it to the public key that belongs to UPDATE_FEED}"
  . ./sparkle.sh
  mkdir -p "$APP/Contents/Frameworks"
  ditto "$SPARKLE/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
  # Only for building, and services that only a sandboxed app needs.
  (cd "$APP/Contents/Frameworks/Sparkle.framework" && rm -rf Headers PrivateHeaders Modules XPCServices Versions/B/Headers Versions/B/PrivateHeaders Versions/B/Modules Versions/B/XPCServices)
  UPD="-D UPDATES -F $SPARKLE -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks"
fi
# -u pulls libdatachannel in even while no Swift code calls it, so that a broken link shows up here.
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -import-objc-header app/Bridge.h app/*.swift build/librd_core.a $DEPLIBS -Xlinker -u -Xlinker _rtcCreatePeerConnection $UPD -o "$APP/Contents/MacOS/NuboDock"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.nubosoftware.dock</string>
<key>CFBundleName</key><string>Nubo Dock</string>
<key>CFBundleExecutable</key><string>NuboDock</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.2</string>
<key>CFBundleVersion</key><string>3</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<!-- Plain HTTP only for a development server on this Mac. The app itself refuses it elsewhere. -->
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSLocalNetworkUsageDescription</key><string>Nubo Dock finds and connects to your other Macs on this network.</string>
<key>NSDesktopFolderUsageDescription</key><string>Nubo Dock reads files there when you copy them for the other Mac.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Nubo Dock reads files there when you copy them for the other Mac.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Nubo Dock reads files there when you copy them for the other Mac.</string>
<key>NSRemovableVolumesUsageDescription</key><string>Nubo Dock reads files there when you copy them for the other Mac.</string>
<key>NSNetworkVolumesUsageDescription</key><string>Nubo Dock reads files there when you copy them for the other Mac.</string>
<key>NSBonjourServices</key><array><string>_nubodock._tcp</string></array>
</dict></plist>
P
# The server that the app signs in to, so that nobody has to type it: SERVER=https://remote.example.com ./build.sh
[ -z "${SERVER:-}" ] || plutil -insert NuboDockServer -string "$SERVER" "$APP/Contents/Info.plist"
# For test builds. Settings, the keychain item and permissions belong to the identifier.
[ -z "${BUNDLE_ID:-}" ] || plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Contents/Info.plist"
if [ -n "$UPD" ]; then
  P="$APP/Contents/Info.plist"
  plutil -insert SUFeedURL -string "$UPDATE_FEED" "$P"
  plutil -insert SUPublicEDKey -string "$UPDATE_KEY" "$P"
  # Looks once a day without asking first. Installing by itself is a switch in the app, and off.
  plutil -insert SUEnableAutomaticChecks -bool YES "$P"
  plutil -insert SUAutomaticallyUpdate -bool NO "$P"
  # The feed is signed too, and must be for this app. A download is checked before it is opened.
  for k in SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do plutil -insert $k -bool YES "$P"; done
  plutil -insert SUAllowsPackageUpdates -bool NO "$P"
fi
# macOS ties Screen Recording and Accessibility permission to the signature. With the same certificate each
# time they outlast a new build. Without it the app is signed for this build only, and they must be given again.
CERT=${SIGN_CERT:-Developer ID Application: NUBO SOFTWARE LTD (5YDLEJ7LB4)}
ID=$(security find-identity -p codesigning | awk -v n="\"$CERT\"" 'index($0, n) { print $2; exit }')
[ -n "$ID" ] || echo "warning: no certificate \"$CERT\"; permissions will have to be given again after this build"
# The hardened runtime keeps other programs from loading code into the app and using its permissions.
# Notarizing needs Apple's secure timestamp; plain builds skip it so they work offline.
if [ -n "${NOTARY_PROFILE:-}" ]; then TS=--timestamp; else TS=--timestamp=none; fi
# From the inside out: the app's signature covers the ones before.
if [ -n "$UPD" ]; then
  F="$APP/Contents/Frameworks/Sparkle.framework"
  for f in "$F/Versions/B/Autoupdate" "$F/Versions/B/Updater.app" "$F"; do codesign --force $TS --options runtime --sign "${ID:--}" "$f"; done
fi
codesign --force $TS --options runtime --sign "${ID:--}" "$APP"
echo "built $APP"
# Notarize, so that other Macs open the app without being blocked. NOTARY_PROFILE names credentials saved once with
# `xcrun notarytool store-credentials` (see README). Takes a few minutes.
if [ -n "${NOTARY_PROFILE:-}" ]; then
  [ -n "$ID" ] || { echo "error: notarizing needs the Developer ID certificate \"$CERT\""; exit 1; }
  ditto -c -k --keepParent "$APP" "$OUT/NuboDock-notarize.zip"
  xcrun notarytool submit "$OUT/NuboDock-notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  rm -f "$OUT/NuboDock-notarize.zip"
  xcrun stapler staple "$APP"
  ./dmg.sh
fi

#!/bin/sh
# Builds build/Nubo Dock.app. Needs Blood 0.0.25, Xcode's command line tools and CMake.
set -eu
cd "$(dirname "$0")"
BLOOD=${BLOOD:-$HOME/.blood/bin/blood}
APP="build/Nubo Dock.app"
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
# -u pulls libdatachannel in even while no Swift code calls it, so that a broken link shows up here.
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -import-objc-header app/Bridge.h app/*.swift build/librd_core.a $DEPLIBS -Xlinker -u -Xlinker _rtcCreatePeerConnection -o "$APP/Contents/MacOS/NuboDock"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.nubosoftware.dock</string>
<key>CFBundleName</key><string>Nubo Dock</string>
<key>CFBundleExecutable</key><string>NuboDock</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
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
# macOS ties Screen Recording and Accessibility permission to the signature. With the same certificate each
# time they outlast a new build. Without it the app is signed for this build only, and they must be given again.
CERT=${SIGN_CERT:-Developer ID Application: NUBO SOFTWARE LTD (5YDLEJ7LB4)}
ID=$(security find-identity -p codesigning | awk -v n="\"$CERT\"" 'index($0, n) { print $2; exit }')
[ -n "$ID" ] || echo "warning: no certificate \"$CERT\"; permissions will have to be given again after this build"
# The hardened runtime keeps other programs from loading code into the app and using its permissions.
# Notarizing needs Apple's secure timestamp; plain builds skip it so they work offline.
if [ -n "${NOTARY_PROFILE:-}" ]; then TS=--timestamp; else TS=--timestamp=none; fi
codesign --force $TS --options runtime --sign "${ID:--}" "$APP"
echo "built $APP"
# Notarize, so that other Macs open the app without being blocked. NOTARY_PROFILE names credentials saved once with
# `xcrun notarytool store-credentials` (see README). Takes a few minutes.
if [ -n "${NOTARY_PROFILE:-}" ]; then
  [ -n "$ID" ] || { echo "error: notarizing needs the Developer ID certificate \"$CERT\""; exit 1; }
  ditto -c -k --keepParent "$APP" "build/NuboDock-notarize.zip"
  xcrun notarytool submit "build/NuboDock-notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  rm -f "build/NuboDock-notarize.zip"
  xcrun stapler staple "$APP"
  # A zip of the stapled app, to copy to other Macs.
  ditto -c -k --keepParent "$APP" "build/Nubo Dock.zip"
  echo "notarized $APP; to copy to another Mac: build/Nubo Dock.zip"
fi

#!/bin/sh
# Builds build/Blood Remote.app. Needs Blood 0.0.25 and Xcode's command line tools.
set -eu
cd "$(dirname "$0")"
BLOOD=${BLOOD:-$HOME/.blood/bin/blood}
APP="build/Blood Remote.app"
# A new bundle, so that a running copy is not changed underneath.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
(cd core && "$BLOOD" build rd --emit staticlib --opt 3 --emit-header ../build/rd_core.h -o ../build/librd_core.a)
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -import-objc-header app/Bridge.h app/*.swift build/librd_core.a -o "$APP/Contents/MacOS/BloodRemote"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.blood-remote</string>
<key>CFBundleName</key><string>Blood Remote</string>
<key>CFBundleExecutable</key><string>BloodRemote</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<!-- Plain HTTP only for a development server on this Mac. The app itself refuses it elsewhere. -->
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSLocalNetworkUsageDescription</key><string>Blood Remote finds and connects to your other Macs on this network.</string>
<key>NSDesktopFolderUsageDescription</key><string>Blood Remote reads files there when you copy them for the other Mac.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Blood Remote reads files there when you copy them for the other Mac.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Blood Remote reads files there when you copy them for the other Mac.</string>
<key>NSRemovableVolumesUsageDescription</key><string>Blood Remote reads files there when you copy them for the other Mac.</string>
<key>NSNetworkVolumesUsageDescription</key><string>Blood Remote reads files there when you copy them for the other Mac.</string>
<key>NSBonjourServices</key><array><string>_bloodremote._tcp</string></array>
</dict></plist>
P
# The server that the app signs in to, so that nobody has to type it: SERVER=https://remote.example.com ./build.sh
[ -z "${SERVER:-}" ] || plutil -insert BloodRemoteServer -string "$SERVER" "$APP/Contents/Info.plist"
# macOS ties Screen Recording and Accessibility permission to the signature. With the same certificate each
# time they outlast a new build. Without it the app is signed for this build only, and they must be given again.
CERT=${SIGN_CERT:-Blood Remote Dev}
ID=$(security find-identity -p codesigning | awk -v n="\"$CERT\"" 'index($0, n) { print $2; exit }')
[ -n "$ID" ] || echo "warning: no certificate \"$CERT\"; permissions will have to be given again after this build"
# The hardened runtime keeps other programs from loading code into the app and using its permissions.
codesign --force --timestamp=none --options runtime --sign "${ID:--}" "$APP"
echo "built $APP"

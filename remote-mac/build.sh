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
<key>NSLocalNetworkUsageDescription</key><string>Blood Remote finds and connects to your other Macs on this network.</string>
<key>NSBonjourServices</key><array><string>_bloodremote._tcp</string></array>
</dict></plist>
P
codesign --force --sign - "$APP"
echo "built $APP"

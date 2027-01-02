#!/bin/sh
# Run build.sh first. `./test.sh trust` checks keys and refusals, `./test.sh access` who may control whom and asking for it,
# `./test.sh session` lost connections and goodbyes, `./test.sh sharp` text after a large change, `./test.sh pace` bit rate and input while the encoder is busy, `./test.sh vpn` the same on a direct path whose delay swings, `./test.sh keys` which keys go to the other Mac, `./test.sh cover` black screens, `./test.sh unlock` the lock screen, `./test.sh screen` virtual screens, `./test.sh clipboard` copy and paste, `./test.sh files` copied files,
# `./test.sh update` when an update may be installed, `./test.sh menu` the menu bar item and starting without a window (its window shows for a moment),
# `./test.sh udp` the WebRTC path on this Mac. `./test.sh account` checks sign-in and the control channel, and
# `./test.sh relay` connecting through the relay. Those two, and a part of `access`, start the backend's dev server
# themselves, on ports of their own. Without a name all run.
set -eu
cd "$(dirname "$0")"
export BACKEND=${BACKEND:-../backend}
BACKEND=$(cd "$BACKEND" 2>/dev/null && pwd || true)
OUT=$(mktemp -d)
. ./deps.sh
[ "$(cat "$STAMP" 2>/dev/null)" = "$DEPS_KEY" ] || { echo "error: the libraries in build/deps are missing or out of date; run ./build.sh first"; exit 1; }
trap 'pkill -P $$ 2>/dev/null || true; rm -rf "$OUT"' EXIT
run() {
    # Inside a bundle with the app's Info.plist, so that macOS applies the same network rules.
    T="$OUT/$1.app/Contents"
    mkdir -p "$T/MacOS"
    cp "build/Nubo Dock.app/Contents/Info.plist" "$T/"
    plutil -replace CFBundleIdentifier -string "com.nubosoftware.dock.test" "$T/Info.plist"
    swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -import-objc-header app/Bridge.h $(ls app/*.swift | grep -v main.swift) "tests/$1/main.swift" build/librd_core.a $DEPLIBS -o "$T/MacOS/NuboDock"
    codesign --force --sign - "$OUT/$1.app" 2>/dev/null
    "$T/MacOS/NuboDock" > "$OUT/$1.txt" 2>&1 && echo "$1: passed" || { cat "$OUT/$1.txt"; echo "$1: FAILED"; return 1; }
    [ -z "${VERBOSE:-}" ] || cat "$OUT/$1.txt"
}
[ $# -gt 0 ] || set -- trust access session sharp pace vpn keys cover unlock screen clipboard files update menu udp account relay
PIDS=
for t; do
    if { [ "$t" = account ] || [ "$t" = relay ]; } && [ ! -d "$BACKEND/node_modules" ]; then echo "$t: skipped, no backend at BACKEND"; continue; fi
    run "$t" & PIDS="$PIDS $!"
done
R=0
for p in $PIDS; do wait "$p" || R=1; done
exit $R

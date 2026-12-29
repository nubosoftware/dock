#!/bin/sh
# Run build.sh first. `./test.sh trust` checks keys and refusals, `./test.sh access` who may control whom and asking for it,
# `./test.sh session` lost connections and goodbyes, `./test.sh clipboard` copy and paste, `./test.sh files` copied files.
# `./test.sh account` checks sign-in and the control channel, and `./test.sh relay` connecting through the relay. Those two,
# and a part of `access`, start the backend's dev server themselves, on ports of their own. Without a name all run.
set -eu
cd "$(dirname "$0")"
export BACKEND=${BACKEND:-../../blood-backend/backend}
BACKEND=$(cd "$BACKEND" 2>/dev/null && pwd || true)
OUT=$(mktemp -d)
trap 'pkill -P $$ 2>/dev/null || true; rm -rf "$OUT"' EXIT
run() {
    # Inside a bundle with the app's Info.plist, so that macOS applies the same network rules.
    T="$OUT/$1.app/Contents"
    mkdir -p "$T/MacOS"
    cp "build/Blood Remote.app/Contents/Info.plist" "$T/"
    plutil -replace CFBundleIdentifier -string "local.blood-remote.test" "$T/Info.plist"
    swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -import-objc-header app/Bridge.h $(ls app/*.swift | grep -v main.swift) "tests/$1/main.swift" build/librd_core.a -o "$T/MacOS/BloodRemote"
    codesign --force --sign - "$OUT/$1.app" 2>/dev/null
    "$T/MacOS/BloodRemote" > "$OUT/$1.txt" 2>&1 && echo "$1: passed" || { cat "$OUT/$1.txt"; echo "$1: FAILED"; return 1; }
    [ -z "${VERBOSE:-}" ] || cat "$OUT/$1.txt"
}
[ $# -gt 0 ] || set -- trust access session clipboard files account relay
PIDS=
for t; do
    if { [ "$t" = account ] || [ "$t" = relay ]; } && [ ! -d "$BACKEND/node_modules" ]; then echo "$t: skipped, no backend at BACKEND"; continue; fi
    run "$t" & PIDS="$PIDS $!"
done
R=0
for p in $PIDS; do wait "$p" || R=1; done
exit $R

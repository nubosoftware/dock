#!/bin/sh
# Checks pairing and trust. Run build.sh first.
set -eu
cd "$(dirname "$0")"
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -import-objc-header app/Bridge.h $(ls app/*.swift | grep -v main.swift) tests/main.swift build/librd_core.a -o "$OUT/t"
"$OUT/t"

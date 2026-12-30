#!/bin/sh
# Makes build/appcast.xml, which tells installed apps about build/Nubo-Dock.dmg: appcast.sh DOWNLOAD_URL NOTES_URL
# Signs both with the update key: from the keychain (SPARKLE_ACCOUNT), or from a file for tests (SPARKLE_KEY_FILE).
# ROLLOUT is how many seconds each of the seven groups of Macs waits for the one before. A day by default, 0 for all at once.
set -eu
cd "$(dirname "$0")"
[ $# = 2 ] || { sed -n 2,4p "$0"; exit 1; }
OUT=${OUT:-build}
DMG="$OUT/Nubo-Dock.dmg"; P="$OUT/Nubo Dock.app/Contents/Info.plist"; X="$OUT/appcast.xml"
. ./sparkle.sh
get() { plutil -extract "$1" raw "$P"; }
if [ -n "${SPARKLE_KEY_FILE:-}" ]; then set -- "$1" "$2" --ed-key-file "$SPARKLE_KEY_FILE"; else set -- "$1" "$2" --account "${SPARKLE_ACCOUNT:-nubo-dock}"; fi
URL=$1; NOTES=$2; shift 2
SIG=$("$SPARKLE/bin/sign_update" "$@" -p "$DMG")
# With another key than the one in the app, every installed app would refuse the update after this one.
if [ -z "${SPARKLE_KEY_FILE:-}" ]; then
  [ "$("$SPARKLE/bin/generate_keys" "$@" -p)" = "$(get SUPublicEDKey)" ] || { echo "error: the update key in the keychain is not the one in the app"; exit 1; }
fi
cat > "$X" <<X
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<title>Nubo Dock</title>
<sparkle:bundleIdentifier>$(get CFBundleIdentifier)</sparkle:bundleIdentifier>
<item>
<title>$(get CFBundleShortVersionString)</title>
<pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
<sparkle:version>$(get CFBundleVersion)</sparkle:version>
<sparkle:shortVersionString>$(get CFBundleShortVersionString)</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>$(get LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
<sparkle:phasedRolloutInterval>${ROLLOUT:-86400}</sparkle:phasedRolloutInterval>
<sparkle:fullReleaseNotesLink>$NOTES</sparkle:fullReleaseNotesLink>
<link>$NOTES</link>
<enclosure url="$URL" length="$(stat -f %z "$DMG")" type="application/octet-stream" sparkle:edSignature="$SIG"/>
</item>
</channel></rss>
X
"$SPARKLE/bin/sign_update" "$@" "$X" >/dev/null
echo "made $X"

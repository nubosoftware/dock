#!/bin/sh
# Real updates on this Mac, from version 1.0 to 2.0 of a test app with its own identifier, settings and keychain item. The installed
# Nubo Dock is not touched. The test app opens its window, and macOS may ask about the local network once for each ID.
# Needs the signing certificate. Without names all run:
#   good     installs and comes back        feed     a feed signed with another key
#   wrong    a download signed with it      damaged  a changed download         cut  a download that breaks off
#   killed   the app ends while an update waits
#   swap     the app cannot be replaced after it quit (takes two minutes)
# ID=… for a second run at the same time.
set -eu
cd "$(dirname "$0")"
ID=${ID:-com.nubosoftware.dock.updatetest}; PORT=${PORT:-47290}
W="$(pwd)/build/update-test/$ID"; HERE="$W/Applications/Nubo Dock.app"; EXE="$HERE/Contents/MacOS/NuboDock"
CERT=${SIGN_CERT:-Developer ID Application: NUBO SOFTWARE LTD (5YDLEJ7LB4)}
[ $# -gt 0 ] || set -- good feed wrong damaged cut killed swap
rm -rf "$W"; mkdir -p "$W/Applications" "$W/www" "$W/new"
export OUT="$W/new" SPARKLE_KEY_FILE="$W/key" ROLLOUT=0

cat > "$W/key.swift" <<'K'
import CryptoKit
import Foundation
for n in CommandLine.arguments.dropFirst() {
    let k = Curve25519.Signing.PrivateKey()
    try! k.rawRepresentation.base64EncodedString().write(toFile: n, atomically: true, encoding: .utf8)
    try! k.publicKey.rawRepresentation.base64EncodedString().write(toFile: n + ".pub", atomically: true, encoding: .utf8)
}
K
(umask 077; swift "$W/key.swift" "$W/key" "$W/other")
[ -d "${BASE:=$(pwd)/build/update-base/Nubo Dock.app}" ] || OUT=build/update-base UPDATE_FEED=http://localhost UPDATE_KEY=none ./build.sh

app() { # app TO VERSION BUILD QUIET
  rm -rf "$1"; ditto "$BASE" "$1"; P="$1/Contents/Info.plist"
  for kv in "CFBundleIdentifier $ID" "CFBundleShortVersionString $2" "CFBundleVersion $3" "SUFeedURL http://localhost:$PORT/appcast.xml" "SUPublicEDKey $(cat "$W/key.pub")"; do plutil -replace "${kv%% *}" -string "${kv#* }" "$P"; done
  plutil -replace NuboDockQuietSeconds -float "$4" "$P"
  codesign --force --timestamp=none --options runtime --sign "$CERT" "$1" 2>/dev/null
}
cat > "$W/server.py" <<'P'
import http.server, os, sys
os.chdir(sys.argv[2])
class H(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/cut.dmg':
            d = open('update.dmg', 'rb').read()
            self.send_response(200); self.send_header('Content-Length', str(len(d))); self.end_headers()
            self.wfile.write(d[:len(d) // 2]); self.wfile.flush(); self.close_connection = True
        else: super().do_GET()
http.server.ThreadingHTTPServer(('localhost', int(sys.argv[1])), H).serve_forever()
P
python3 -I "$W/server.py" "$PORT" "$W/www" 2> "$W/server.log" & SERVER=$!
pid() { ps -axo pid=,comm= | awk -v e="$EXE" '{ p = $1; sub(/^ *[0-9]+ /, ""); if ($0 == e) print p }' | head -1; }
stop() { P=$(pid); [ -z "$P" ] || kill "$P"; pkill -f "/$ID/.*(NuboDock|Autoupdate|Updater)" 2>/dev/null || true; }
trap 'chmod 755 "$W/Applications"; stop; kill $SERVER 2>/dev/null; defaults delete "$ID" >/dev/null 2>&1 || true; rm -rf "$HOME/Library/Caches/$ID"' EXIT
version() { plutil -extract CFBundleShortVersionString raw "$HERE/Contents/Info.plist"; }
until_() { N=$1; shift; while [ "$N" -gt 0 ]; do if "$@"; then return 0; fi; sleep 1; N=$((N-1)); done; return 1; }
served() { grep -q "GET /$1" "$W/server.log"; }
running() { [ -n "$(pid)" ]; }
gone() { [ -z "$(pid)" ]; }
is2() { [ "$(version)" = 2.0 ]; }
staged() { ls -d "$HOME/Library/Caches/$ID/org.sparkle-project.Sparkle/Installation/"*/*/*.app >/dev/null 2>&1 && pgrep -f "/$ID/.*Autoupdate" >/dev/null; }
R=0; set +e
ok() { if [ "$1" = 0 ]; then echo "ok   $T: $2"; else echo "FAIL $T: $2"; R=1; fi; }
begin() { # begin QUIET
  stop; until_ 10 gone; rm -rf "$HOME/Library/Caches/$ID"; defaults delete "$ID" >/dev/null 2>&1 || true
  app "$HERE" 1.0 1 "$1"
  defaults write "$ID" SUAutomaticallyUpdate -bool YES; defaults write "$ID" sendShortcuts -bool NO; defaults write "$ID" marker kept
  : > "$W/server.log"; open -g "$HERE"; until_ 15 running; OLD=$(pid)
}
same() { [ "$(version)" = 1.0 ] && [ "$(pid)" = "$OLD" ]; }

app "$W/new/Nubo Dock.app" 2.0 2 600
./dmg.sh >/dev/null
cp "$W/new/Nubo-Dock.dmg" "$W/www/update.dmg"
cast() { ./appcast.sh "http://localhost:$PORT/$1" http://localhost/notes >/dev/null; cp "$W/new/appcast.xml" "$W/www/appcast.xml"; }

for T; do case $T in
good) cast update.dmg; begin 3
  until_ 60 is2; ok $? "version 2.0 is installed"
  until_ 20 running; ok $? "it runs again"; [ "$(pid)" != "$OLD" ]; ok $? "as a new process"
  [ "$(defaults read "$ID" marker)" = kept ] && [ "$(defaults read "$ID" SUAutomaticallyUpdate)" = 1 ]; ok $? "the settings are kept"
  codesign --verify --deep --strict "$HERE"; ok $? "the signature is valid"
  sleep 5; running; ok $? "and it stays open" ;;
feed) (SPARKLE_KEY_FILE="$W/other"; cast update.dmg); begin 3
  until_ 20 served appcast.xml; ok $? "the feed was read"; sleep 8; ! served update.dmg; ok $? "nothing was downloaded"; same; ok $? "the old version keeps running" ;;
wrong|damaged|cut) F=$T.dmg
  case $T in
  wrong) cp "$W/www/update.dmg" "$W/www/wrong.dmg"; cast wrong.dmg
    BAD=$(build/sparkle-*/bin/sign_update --ed-key-file "$W/other" -p "$W/www/wrong.dmg")
    sed -i '' 's|<!-- sparkle-signatures:.*||; /^edSignature: /d; /^length: /d; /^-->$/d; s|edSignature="[^"]*"|edSignature="'"$BAD"'"|' "$W/www/appcast.xml"; build/sparkle-*/bin/sign_update --ed-key-file "$W/key" "$W/www/appcast.xml" >/dev/null ;;
  damaged) cp "$W/www/update.dmg" "$W/www/damaged.dmg"; printf 'xxxxxxxx' | dd of="$W/www/damaged.dmg" bs=1 seek=500000 conv=notrunc 2>/dev/null; cast damaged.dmg ;;
  cut) cast cut.dmg ;;
  esac
  begin 3; until_ 20 served "$F"; ok $? "it was downloaded"; sleep 10; same; ok $? "the old version keeps running"; ! staged; ok $? "nothing waits to be installed" ;;
killed) cast update.dmg; begin 600
  until_ 40 staged; ok $? "an update waits"; sleep 2; same; ok $? "the old version keeps running meanwhile"
  kill "$OLD"; until_ 20 is2; ok $? "installed when the app ends"; sleep 3; gone; ok $? "and it stays closed"
  open -g "$HERE"; until_ 15 running; sleep 3; running; ok $? "version 2.0 opens" ;;
swap) cast update.dmg; begin 15
  until_ 40 staged; ok $? "an update waits"; chmod 555 "$W/Applications"
  until_ 40 gone; ok $? "the app quit for it"; sleep 8; gone && [ "$(version)" = 1.0 ]; ok $? "it could not be replaced, and nothing runs"
  until_ 75 running; ok $? "the guard opened the old version again"; sleep 3; [ "$(version)" = 1.0 ] && running; ok $? "and it stays open"; chmod 755 "$W/Applications" ;;
*) echo "no test $T"; R=1 ;;
esac; done
[ $R = 0 ] && echo "ALL OK"; exit $R

#!/bin/sh
# Quits the running Nubo Dock and opens another copy of it, also from a session of Nubo Dock itself: ./replace.sh [APP]
# APP is build/Nubo Dock.app if left out. The other Mac connects again by itself, as long as its window stays open.
# Everything that can be checked is checked first. If the new app does not run, or does not let other Macs connect although the
# old one did, the old one is opened again. It goes on when the terminal is closed.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
die() { echo "error: $*"; exit 1; }
APP=${1:-$HERE/build/Nubo Dock.app}
[ -d "$APP" ] || die "there is no app at $APP"
APP=$(cd "$APP" && pwd -P)
[ -x "$APP/Contents/MacOS/NuboDock" ] || die "$APP is not Nubo Dock"
id() { plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist" 2>/dev/null; }
ID=$(id "$APP") || die "$APP has no identifier"
LOG="$HERE/build/replace-$ID.log"; KEPT="$HERE/build/last-$ID.zip"; BACKUP="$HERE/build/replace-$ID"
mkdir -p "$HERE/build"

# The copies that run, as "PID PATH". `quit` asks them to quit, as the menu does: killed, the app could not lock a Mac with black screens.
apps() { osascript -l JavaScript - "$ID" "${1:-}" <<'JS'
ObjC.import('AppKit')
function run([id, what]) {
  const a = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(id), out = []
  for (let i = 0; i < a.count; i++) {
    const x = a.objectAtIndex(i)
    if (what == 'quit') x.terminate
    out.push(x.processIdentifier + ' ' + ObjC.unwrap(x.bundleURL.path))
  }
  return out.join('\n')
}
JS
}
none() { [ -z "$(apps)" ]; }
# macOS says /tmp where the folder is /private/tmp.
real() { (cd "$1" 2>/dev/null && pwd -P) || echo "$1"; }
pid() { apps | while read -r n p; do if [ "$(real "$p")" = "$1" ]; then echo "$n"; break; fi; done; }
# Other Macs can connect.
listens() { [ -n "$1" ] && lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN >/dev/null 2>&1; }
until_() { N=$1; shift; while [ "$N" -gt 0 ]; do if "$@"; then return 0; fi; sleep 1; N=$((N-1)); done; return 1; }

codesign --verify --deep --strict "$APP" 2>/dev/null || die "the signature of $APP is not valid"
# Both would show a question on the screen, and the app would wait for an answer.
! mount | grep -F " on $(df -P "$APP" | awk 'NR == 2 { sub(/^.*% +/, ""); print }') (" | grep -q read-only || die "$APP is on a disk image. Copy it to this Mac first"
! xattr -p com.apple.quarantine "$APP" >/dev/null 2>&1 || spctl -a "$APP" 2>/dev/null || die "macOS would block $APP, because it was downloaded and is not notarized"

OLD=$(apps | head -1); SHARED=; BACK=; REQ=
if [ -n "$OLD" ]; then
  P=${OLD%% *}; OLD=$(real "${OLD#* }")
  for p in $(apps | awk '{ print $1 }'); do if listens "$p"; then SHARED=1; P=$p; fi; done
  # macOS ties Screen Recording and Accessibility to this.
  REQ=$(codesign -d -r- "$P" 2>/dev/null | sed -n 's/^#* *designated => //p')
  [ -n "$REQ" ] || die "the signature of the running app cannot be read"
fi
fits() { [ -d "$1" ] && [ "$(id "$1")" = "$ID" ] && codesign --verify --deep --strict -R="$REQ" "$1" 2>/dev/null; }
if [ -n "$OLD" ]; then
  fits "$APP" || die "$APP is signed by somebody else than the running app, so macOS would not let it share the screen. Nothing was changed"
  kept() { rm -rf "$BACKUP"; ditto -x -k "$KEPT" "$BACKUP" 2>/dev/null && K=$(ls -d "$BACKUP"/*.app) && fits "$K"; }
  if [ "$OLD" != "$APP" ] && fits "$OLD"; then BACK=$OLD
  elif [ -f "$KEPT" ] && kept; then BACK=$K
  elif [ "$APP" != "/Applications/Nubo Dock.app" ] && fits "/Applications/Nubo Dock.app"; then BACK="/Applications/Nubo Dock.app"; fi
  if [ -n "$BACK" ]; then echo "If it does not work, this one is opened: $BACK"; else echo "Warning: there is no older copy to go back to."; fi
fi

start() { # start APP: opens it and waits until it works
  # Just after the old one has quit, macOS may still refuse.
  until_ 5 open "$1" 2>/dev/null || return 1
  until_ 15 running "$1" || return 1
  [ -z "$SHARED" ] || until_ 30 shares "$1" || return 1
  sleep 3; running "$1"
}
running() { [ -n "$(pid "$1")" ]; }
shares() { listens "$(pid "$1")"; }
go() {
  apps quit >/dev/null
  until_ 20 none || die "the running app did not quit. Close its open questions and try again"
  if start "$APP"; then
    echo "ok: $APP runs${SHARED:+ and other Macs can connect}"
    # build.sh replaces its own app, so keep this one for the next time.
    rm -f "$KEPT.new"; ditto -c -k --keepParent "$APP" "$KEPT.new" && mv "$KEPT.new" "$KEPT"
    return 0
  fi
  echo "error: $APP does not run${SHARED:+, or other Macs cannot connect}"
  [ -n "$BACK" ] || { echo "There is no older copy to open."; return 1; }
  apps quit >/dev/null
  until_ 10 none || { kill -9 $(apps | awk '{ print $1 }') 2>/dev/null || true; until_ 5 none || true; }
  if start "$BACK"; then echo "The old one is open again: $BACK"; else echo "error: the old one does not run either: $BACK"; fi
  return 1
}
echo "Opening $APP. A session of Nubo Dock stops for some seconds."
(trap '' HUP INT TERM; go) > "$LOG" 2>&1 < /dev/null &
R=0; wait $! || R=$?
cat "$LOG"
exit $R

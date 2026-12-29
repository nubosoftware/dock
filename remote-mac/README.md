# Blood Remote: Mac-to-Mac prototype

One app that shares a Mac's screen or controls another Mac. Apple silicon, macOS 15 or newer.

| Folder | What |
|---|---|
| `core/` | Blood: message format and checks, input validation, frame pacing, bit rate, held keys, pointer tracking. Has no macOS code, so that a Windows app can use it too. |
| `app/` | Swift: screen capture, video hardware, device key, pairing, connection, input playback, window. |
| `tests/` | Checks of pairing, trust, lost connections, copy and paste, sign-in, the control channel and the relay over 127.0.0.1, with throwaway keys. |

## Build and test

    ./build.sh                                  # makes build/Blood Remote.app
    (cd core && ~/.blood/bin/blood test)
    ./test.sh                                   # after a build; about a minute

The account and relay tests start the backend's dev server from `../../blood-backend/backend`, or from `BACKEND`.

Measure over 127.0.0.1 with a test picture. Input is counted, not played:

    export RD_CODE=ABCDEFGHJKLMNPQRSTUV
    A="build/Blood Remote.app/Contents/MacOS/BloodRemote"
    "$A" measure-host 47102 1920 1080 8 & sleep 1; "$A" measure-view 47102 10; wait

End the host line with `screen` to use the real screen. `RD_STANDARD=1` picks the standard encoder.

## How it works

- Video is HEVC from the Mac's video hardware. Nothing is captured until a viewer connects.
- The host skips frames when the viewer falls behind, so delay does not build up.
- Each Mac has a P-256 device key in its Secure Enclave. Connections use TLS 1.3, by Apple's Network framework, and both sides must prove a key that the other one trusts.
- Pairing exchanges the keys once. It uses a separate connection: TLS 1.2 with a key made from a random 100-bit code, which works once, for 10 minutes. No screen or input ever passes over it.
- An account is optional. `app/Account.swift` signs in through the browser and keeps a WebSocket to the backend, as in its `PROTOCOL.md`. The device key is the login; no password or token is stored. The account shows which Macs are online and can remove one, but never makes a Mac trusted.
- A direct connection is tried first, for 3 seconds if the backend is connected. After that `app/Relay.swift` goes through the backend's relay: each Mac joins it and copies bytes to a connection on 127.0.0.1, with one piece of up to 64 KB on its way in each direction. The TLS connection and key check between the Macs are the same as without a relay. "Always use relay" skips the direct try.
- Ports: 47100 for sharing and 47101 for pairing, or another one if taken. If sharing was on when the app closed, it starts again with the app.
- The pointer is not in the video. While the viewer controls, its own pointer takes the remote shape, so it moves without delay. When someone moves the pointer on the shared Mac, the viewer draws it there.
- The pointer's shape comes from `NSCursor.currentSystem`. Apple says a future macOS will return nil; the pointer then goes back into the video.
- Unattended access opens the app at login (`SMAppService`), holds a power assertion while sharing on power, and keeps running from the menu bar when the window is closed. The display is woken and kept on during a session.
- Both sides ping every 2 seconds and give up after 10 seconds of silence. The viewer then connects again by itself, first directly and then through the relay, until its window is closed. A host that ends a session on purpose says why, and the viewer does not come back.
- Copy and paste goes both ways as text, RTF, HTML and PNG, only in a session with control. The viewer sends only while its remote window has the focus. The host never sends what was copied before the session, and marks from password managers (nspasteboard.org) are respected. What arrives is kept from Universal Clipboard.
- Copied files and folders (`Files.swift`): only a list is sent and promised on the other clipboard. Up to 25 MB then come at once, larger ones when somebody pastes, and that program waits for them. The receiver asks for each piece and slows down when answers begin to wait, so that the picture stays smooth. Paths are checked in the core, links are made last, and only listed files are given out. Received files are marked as downloaded, as with AirDrop.
- Pairing while away, for Macs of the same account (`Approval.swift`, `Relay.swift`): with the usual code through the relay, or approved by a Mac that the host already trusts, by typing a six-digit code. The checks that make this safe against a hacked server are numbered in the backend's `PROTOCOL.md` and in the code. The host stores who approved a viewer, so that removing one can also remove all it approved.
- One viewer at a time. A new viewer with the code takes over.

## Limits

- Prototype: no outside security review. The keys and trusted Macs are one item in the login keychain. Other programs of the same user cannot read it but can overwrite it, and so replace this Mac's key and trusted list. Closing that gap needs an Apple Developer ID.
- Main display only. No sound. Copy and paste leaves out text and pictures over 8 MB, and more than 20,000 files at once. Files lose Finder tags and other extended attributes.
- After a restart nothing is reachable until somebody logs in there, and with FileVault also unlocks the disk. The lock screen has not been tried. If the app crashes, it starts again only at the next login.
- Network.framework has no public option to be the TLS server on an outgoing connection, which is why the relay needs the local bridge. Pairing works only when the Macs reach each other directly.
- `build.sh` signs with the self-signed certificate "Blood Remote Dev" from the login keychain (or `SIGN_CERT`), so that permissions outlast a new build. Without it, macOS asks again after each build. The app is not notarized, so macOS blocks it on another Mac until it is allowed there.

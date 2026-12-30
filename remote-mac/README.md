# Nubo Dock: Mac-to-Mac prototype

One app that shares a Mac's screen or controls another Mac. Apple silicon, macOS 15 or newer.

| Folder | What |
|---|---|
| `core/` | Blood: message format and checks, input validation, frame pacing, bit rate, held keys, pointer tracking. Has no macOS code, so that a Windows app can use it too. |
| `app/` | Swift: screen capture, video hardware, device key, access, connection, input playback, window. |
| `tests/` | Checks of trust, access, lost connections, copy and paste, dragging files, sign-in, the control channel and the relay over 127.0.0.1, with throwaway keys. |

## Build and test

Needs CMake (`brew install cmake`) and the git submodules: `git submodule update --init --recursive`. The first `./build.sh` also builds libdatachannel and Mbed TLS (a few minutes) into `build/deps`; later builds reuse them.

    ./build.sh                                  # makes build/Nubo Dock.app
    SERVER=https://remote.example.com ./build.sh  # the same, and nobody has to type the server
    (cd core && ~/.blood/bin/blood test)
    ./test.sh                                   # after a build; about a minute

The account and relay tests, and a part of the access tests, start the backend's dev server from `../backend`, or from `BACKEND`.

Measure over 127.0.0.1 with a test picture. Input is counted, not played:

    export RD_CODE=ABCDEFGHJKLMNPQRSTUV
    A="build/Nubo Dock.app/Contents/MacOS/NuboDock"
    "$A" measure-host 47102 1920 1080 8 & sleep 1; "$A" measure-view 47102 10; wait

End the host line with `screen` to use the real screen. `RD_STANDARD=1` picks the standard encoder.

## How it works

- Video is HEVC from the Mac's video hardware. Nothing is captured until a viewer connects.
- The host skips frames when the viewer falls behind, so delay does not build up.
- Each Mac has a P-256 device key in its Secure Enclave. Connections use TLS 1.3, by Apple's Network framework, and both sides must prove a key that the other one trusts.
- Who may control this Mac is a list of keys that only this Mac keeps. Turning on the switch next to a Mac puts its key there, and only that gives access (`Access.swift`). The server passes on the question "may I?" and tells the others who allows them, for display only. A hacked server could show a false Mac under a known name; the window marks a Mac that was never used or allowed as New, and Advanced shows short keys to compare.
- Every Mac signs in with the same Google or Microsoft account. `app/Account.swift` does this through the browser and keeps a WebSocket to the backend, as in its `PROTOCOL.md`. The device key is the login; no password or token is stored. The server never takes back a key that was removed from the account, so signing in again after that makes a new key, which nobody trusts yet.
- With the backend connected, the Macs try a direct UDP path (WebRTC data channels, libdatachannel, `app/WebRTC.swift`) beside a direct TCP connection. Each Mac learns its public address from the backend's STUN server (`STUN` in `backend/DEPLOY.md`) and the two punch through their NATs at the same time. A UDP path that opens while a direct TCP try is still pending waits up to 1 second before connecting, so that a Mac on the same network does not use it. Without STUN servers there is no UDP path, and the relay joins as soon as nothing direct is left. The relay joins after 3 seconds, so the order is direct TCP, direct UDP, relay. "Always use relay" skips both direct tries. Nothing needs to be opened on the Macs, only outbound UDP. A phone hotspot (symmetric carrier NAT) usually cannot be punched and falls back to the relay, and a VPN or WARP can get in the way.
- The inner TLS 1.3 connection is the same on every path; over UDP it runs inside a data channel. Before video moves to the unreliable channel, each side sends a FINGERPRINT message (16) with the DTLS fingerprint it used, and the other checks that against its own. A mismatch ends the session. Keyframes, CONFIG and frames over 64 KiB stay on the TLS control channel, and so does all video if the other side sends no fingerprint within 1 second.
- If no direct path works, `app/Relay.swift` goes through the backend's relay: each Mac joins it and copies bytes to a connection on 127.0.0.1, with one piece of up to 64 KB on its way in each direction. The TLS connection and key check between the Macs are the same as without a relay.
- Sharing is on whenever some Mac may control this one and macOS allows it. It uses port 47100, or another one if taken. Macs that were connected before can reach each other on the same network without the server.
- The pointer is not in the video. While the viewer controls, its own pointer takes the remote shape, so it moves without delay. When someone moves the pointer on the shared Mac, the viewer draws it there.
- The pointer's shape comes from `NSCursor.currentSystem`. Apple says a future macOS will return nil; the pointer then goes back into the video.
- "Open at login" uses `SMAppService`, holds a power assertion while sharing on power, and keeps running from the menu bar when the window is closed. The display is woken and kept on during a session.
- Both sides ping every 2 seconds and give up after 10 seconds of silence. The viewer then connects again by itself, first directly and then through the relay, until its window is closed. A host that ends a session on purpose says why, and the viewer does not come back.
- Copy and paste goes both ways as text, RTF, HTML and PNG, only in a session with control. The viewer sends only while its remote window has the focus. The host never sends what was copied before the session, and marks from password managers (nspasteboard.org) are respected. What arrives is kept from Universal Clipboard.
- Copied files and folders (`Files.swift`): only a list is sent and promised on the other clipboard. Up to 25 MB then come at once, larger ones when somebody pastes, and that program waits for them. The receiver asks for each piece and slows down when answers begin to wait, so that the picture stays smooth. Paths are checked in the core, links are made last, and only listed files are given out. Received files are marked as downloaded, as with AirDrop.
- Dragging files (`Drag.swift`) uses the same lists, pieces and checks, and leaves both clipboards alone. Files dropped on the remote window are fetched first, and then the host drops them at that place with its own pointer, so that every program there takes them as usual. They must be there before, because some programs read them as soon as a drag comes over them. The viewer's input waits meanwhile, for about a second. When the viewer drags files on the host, it gets their list. If they leave its window, the host lets go over a panel that takes nothing, and the drag goes on at the viewer's Mac as file promises. The ping's flag says that a version can do this, so older ones still connect.
- One viewer at a time. A new one that is allowed takes over.

## Limits

- Prototype: no outside security review. The keys and trusted Macs are one item in the login keychain. Other programs of the same user cannot read it but can overwrite it, and so replace this Mac's key and trusted list. Closing that gap needs an Apple Developer ID.
- Main display only. No sound. Copy and paste leaves out text and pictures over 8 MB, and more than 20,000 files at once. Files lose Finder tags and other extended attributes. Files cannot be dragged out of a full-screen remote window, and on the viewer's Mac only into programs that take file promises, such as Finder and Mail. If a drop on the host fails, only the host's window says so.
- After a restart nothing is reachable until somebody logs in there, and with FileVault also unlocks the disk. The lock screen has not been tried. If the app crashes, it starts again only at the next login.
- Network.framework has no public option to be the TLS server on an outgoing connection, which is why the relay needs the local bridge.
- `build.sh` signs with Nubo's "Developer ID Application" certificate from the login keychain (or `SIGN_CERT`), so that permissions outlast a new build. Without it, macOS asks again after each build. A plain build is not notarized, so macOS blocks it on another Mac ("Apple could not verify…"). To notarize, save credentials once, then build with `NOTARY_PROFILE`:

      xcrun notarytool store-credentials nubo-notary --apple-id YOU@nubosoftware.com --team-id 5YDLEJ7LB4
      NOTARY_PROFILE=nubo-notary SERVER=https://remote.example.com ./build.sh   # also makes build/Nubo Dock.zip

  The password it asks for is an app-specific password from account.apple.com (Sign-In and Security). An App Store Connect API key works too (`--key`, `--key-id`, `--issuer`).

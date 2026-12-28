# Blood Remote: Mac-to-Mac prototype

One app that shares a Mac's screen or controls another Mac. Apple silicon, macOS 15 or newer.

| Folder | What |
|---|---|
| `core/` | Blood: message format and checks, input validation, frame pacing, bit rate, held keys, pointer tracking. Has no macOS code, so that a Windows app can use it too. |
| `app/` | Swift: screen capture, video hardware, device key, pairing, connection, input playback, window. |
| `tests/` | Checks of pairing, trust, sign-in and the control channel over 127.0.0.1, with throwaway keys. |

## Build and test

    ./build.sh                                  # makes build/Blood Remote.app
    (cd core && ~/.blood/bin/blood test)
    ./test.sh                                   # after a build; about a minute

The account test starts the backend's dev server from `../../blood-backend/backend`, or from `BACKEND`.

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
- An account is optional. `app/Account.swift` signs in through the browser and keeps a WebSocket to the backend, as in its `PROTOCOL.md`. The device key is the login; no password or token is stored. The account shows which Macs are online and can remove one, but never makes a Mac trusted. The relay is not used yet.
- Ports: 47100 for sharing and 47101 for pairing, or another one if taken. If sharing was on when the app closed, it starts again with the app.
- The pointer is not in the video. While the viewer controls, its own pointer takes the remote shape, so it moves without delay. When someone moves the pointer on the shared Mac, the viewer draws it there.
- The pointer's shape comes from `NSCursor.currentSystem`. Apple says a future macOS will return nil; the pointer then goes back into the video.
- One viewer at a time. A new viewer with the code takes over.

## Limits

- Prototype: no outside security review. The keys and trusted Macs are one item in the login keychain. Other programs of the same user cannot read it but can overwrite it, and so replace this Mac's key and trusted list. Closing that gap needs an Apple Developer ID.
- Main display only. No sound, clipboard, file transfer or reconnecting by itself.
- Both Macs must reach each other directly. A relay needs the host to connect outwards, which is not written. Network.framework has no public option to be the TLS server on an outgoing connection, so this needs a local bridge to the listener.
- `build.sh` signs with the self-signed certificate "Blood Remote Dev" from the login keychain (or `SIGN_CERT`), so that permissions outlast a new build. Without it, macOS asks again after each build. The app is not notarized, so macOS blocks it on another Mac until it is allowed there.

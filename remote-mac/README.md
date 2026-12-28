# Blood Remote: Mac-to-Mac prototype

One app that shares a Mac's screen or controls another Mac. Apple silicon, macOS 15 or newer.

| Folder | What |
|---|---|
| `core/` | Blood: message format and checks, input validation, frame pacing, bit rate, held keys, pointer tracking. Has no macOS code, so that a Windows app can use it too. |
| `app/` | Swift: screen capture, video hardware, connection, input playback, window. |

## Build and test

    ./build.sh                                  # makes build/Blood Remote.app
    (cd core && ~/.blood/bin/blood test)

Measure over 127.0.0.1 with a test picture. Input is counted, not played:

    export RD_CODE=ABCDEFGHJKLMNPQRSTUV
    A="build/Blood Remote.app/Contents/MacOS/BloodRemote"
    "$A" measure-host 47102 1920 1080 8 & sleep 1; "$A" measure-view 47102 10; wait

End the host line with `screen` to use the real screen. `RD_STANDARD=1` picks the standard encoder.

## How it works

- Video is HEVC from the Mac's video hardware. Nothing is captured until a viewer connects.
- The host skips frames when the viewer falls behind, so delay does not build up.
- TLS 1.2 with a key made from a random 100-bit pairing code, by Apple's Network framework. A new code each time sharing starts.
- The pointer is not in the video. While the viewer controls, its own pointer takes the remote shape, so it moves without delay. When someone moves the pointer on the shared Mac, the viewer draws it there.
- The pointer's shape comes from `NSCursor.currentSystem`. Apple says a future macOS will return nil; the pointer then goes back into the video.
- One viewer at a time. A new viewer with the code takes over.

## Limits

- Prototype: no outside security review. TLS-PSK here has no forward secrecy, so someone who records the traffic and later gets the code can read it.
- Main display only. No sound, clipboard, file transfer or reconnecting by itself.
- Both Macs must reach each other directly. A relay needs the host to connect outwards, which is not written.
- `build.sh` signs with the self-signed certificate "Blood Remote Dev" from the login keychain (or `SIGN_CERT`), so that permissions outlast a new build. Without it, macOS asks again after each build. The app is not notarized, so macOS blocks it on another Mac until it is allowed there.

## Planned backend

TypeScript: sign-in, device list and a relay. The relay should forward the encrypted bytes without the key.

# Nubo Dock: Mac-to-Mac prototype

One app that shares a Mac's screen or controls another Mac. Apple silicon, macOS 15 or newer.

## Which server it uses

- **The app from [Releases](https://github.com/nubosoftware/dock/releases/latest)** uses Nubo's community server, `https://dock.nubo.co:9743`. It is currently free for personal use and comes with no guarantee: we may change, limit or close it at any time. [What it keeps and its limits](../README.md#the-community-server).
- **An app you build** asks for a server, or has the one you built it with (`SERVER`).
- **To use another server,** sign out, open **Advanced** and change **Server** before you sign in. Do this at each Mac, not through Nubo Dock, because signing out ends the connection. The switches that say who may control a Mac are kept. [How to run a server](../backend/DEPLOY.md).

## Folders

| Folder | What |
|---|---|
| `core/` | Blood: message format and checks, input validation, frame pacing, bit rate, what the host sends and sends again, the order of frames on the viewer, which path to the other Mac is tried and which one wins, addresses and session descriptions, which copies and lists of files are right and which piece of them is next, when the host's screens turn black or virtual and come back, held keys, pointer tracking. It decides and the app does: it has no files, network or clock, and gets the time passed in. Has no macOS code, so that a Windows app can use it too. |
| `app/` | Swift: screen capture, video hardware, device key, access, connection, input playback, window. |
| `tests/` | Checks of trust, access, lost connections, keys, black screens, unlocking, virtual screens, copy and paste, dragging files, the menu bar item, sign-in, the control channel and the relay over 127.0.0.1, with throwaway keys. |

## Build and test

Needs CMake (`brew install cmake`) and the git submodules: `git submodule update --init --recursive`. The first `./build.sh` also builds libdatachannel and Mbed TLS (a few minutes) into `build/deps`; later builds reuse them.

    ./build.sh                                  # makes build/Nubo Dock.app
    SERVER=https://remote.example.com ./build.sh  # the same, and nobody has to type the server
    (cd core && ~/.blood/bin/blood test)
    ./test.sh                                   # after a build; about a minute
    ./test-update.sh                            # real updates of a test app, from a feed on this Mac
    ./replace.sh                                # quits the running app and opens build/Nubo Dock.app, or the one you name

`replace.sh` also works from a session of Nubo Dock on the Mac that it replaces the app on: the other Mac connects again by itself. If the new app does not run, or other Macs cannot connect to it, the old one is opened again.

The account and relay tests, and a part of the access tests, start the backend's dev server from `../backend`, or from `BACKEND`.

Measure over 127.0.0.1 with a test picture. Input is counted, not played:

    export RD_CODE=ABCDEFGHJKLMNPQRSTUV
    A="build/Nubo Dock.app/Contents/MacOS/NuboDock"
    "$A" measure-host 47102 1920 1080 8 & sleep 1; "$A" measure-view 47102 10; wait

End the host line with `screen` to use the real screen. `RD_STANDARD=1` picks the standard encoder.

## How it works

- Video is HEVC from the Mac's video hardware. Nothing is captured until a viewer connects.
- The host skips frames when the viewer falls behind, so delay does not build up. It lowers the bit rate when even the fastest acknowledgement of the last half second took longer than usual, when one took over half a second longer, or when frames were lost. A few slow ones are normal on Wi-Fi and through a VPN, and for large frames, which take several round trips. Time in the encoder does not count, and the encoder has a queue of its own, because at 4K it takes longer than a frame lasts, and input must not wait for it.
- At a low bit rate, the first picture after a large change, such as another tab, is soft. A still screen gives no more pictures, so the host sends the same one again until the encoder reports that it is sharp, for about three seconds at most. Bit rate and delay are in the log: `/usr/bin/log show --last 10m --predicate 'subsystem == "com.nubosoftware.dock" AND category == "video"'`.
- Each Mac has a P-256 device key in its Secure Enclave. Connections use TLS 1.3, by Apple's Network framework, and both sides must prove a key that the other one trusts.
- Who may control this Mac is a list of keys that only this Mac keeps. Turning on the switch next to a Mac puts its key there, and only that gives access (`Access.swift`). The server passes on the question "may I?" and tells the others who allows them, for display only. A hacked server could show a false Mac under a known name; the window marks a Mac that was never used or allowed as New, and Advanced shows short keys to compare.
- Every Mac signs in with the same Google or Microsoft account. `app/Account.swift` does this through the browser and keeps a WebSocket to the backend, as in its `PROTOCOL.md`. The device key is the login; no password or token is stored. The server never takes back a key that was removed from the account, so signing in again after that makes a new key, which nobody trusts yet.
- With the backend connected, the Macs try a direct UDP path (WebRTC data channels, libdatachannel, `app/WebRTC.swift`) beside a direct TCP connection. Each Mac learns its public address from the backend's STUN server (`STUN` in `backend/DEPLOY.md`) and the two punch through their NATs at the same time. A UDP path that opens while a direct TCP try is still pending waits up to 0.3 seconds before connecting, so that a Mac on the same network does not use it. Without STUN servers there is no UDP path, and the relay joins as soon as nothing direct is left. The relay joins after 3 seconds, so the order is direct TCP, direct UDP, relay. UDP keeps trying for 10 seconds, and when it opens, the session moves from the relay to it, unless a key is down or something is being copied. How long each path took is in the system log: `/usr/bin/log show --last 10m --predicate 'subsystem == "com.nubosoftware.dock" AND category == "connect"'`. "Always use relay" skips both direct tries. A server can limit the relay for each account; the app then says so, and direct connections still work. Nothing needs to be opened on the Macs, only outbound UDP. A phone hotspot (symmetric carrier NAT) usually cannot be punched and falls back to the relay, and a VPN or WARP can get in the way.
- The inner TLS 1.3 connection is the same on every path; over UDP it runs inside a data channel. Before video moves to the unreliable channel, each side sends a FINGERPRINT message (16) with the DTLS fingerprint it used, and the other checks that against its own. A mismatch ends the session. Keyframes, CONFIG and frames over 64 KiB stay on the TLS control channel, and so does all video if the other side sends no fingerprint within 1 second.
- If no direct path works, `app/Relay.swift` goes through the backend's relay: each Mac joins it and copies bytes to a connection on 127.0.0.1, with one piece of up to 64 KB on its way in each direction. The TLS connection and key check between the Macs are the same as without a relay.
- Signing out ends all sessions and closes this Mac: it lists no other Macs, and none can control it, on the same network either. The switches are kept, and work again after signing in with the same account. A server that is away, or that forgot this Mac, does not do this, so that it cannot cut off a Mac that nobody is at.
- Sharing is on whenever some Mac may control this one and macOS allows it, except after signing out. It uses port 47100, or another one if taken. Macs that were connected before can reach each other on the same network without the server.
- The pointer is not in the video. While the viewer controls, its own pointer takes the remote shape, so it moves without delay. When someone moves the pointer on the shared Mac, the viewer draws it there.
- The pointer's shape comes from `NSCursor.currentSystem`. Apple says a future macOS will return nil; the pointer then goes back into the video.
- While the remote window has the focus, every shortcut goes to the other Mac, also those that macOS takes first, such as Command-Tab, Command-Space and Control-arrow (`Keys.swift`). This is an event tap, so the viewer's Mac needs Accessibility too; without it, or with the setting under Advanced off, macOS keeps its own shortcuts. Control-Option-Command-Escape gives the keys back to this Mac, and the same keys, or coming back to the window, send them again. Volume, brightness and other keys above code 127, such as the Mission Control key, stay on this Mac.
- "Black Screen" in the title bar of the remote window makes all screens of the other Mac black and blocks its own keyboard and mouse (`Cover.swift`). It sets the screens' color tables, which come after the picture is captured, so the viewer sees everything; the backlight stays on. The screens come back when the viewer turns it off. When the viewer leaves, or sharing stops, that Mac is locked first. After a lost connection they stay black for 30 seconds, so that the viewer can come back, and then it is locked. Somebody at that Mac can press Control-Option-Command-Escape, which locks it and ends the session. A screen that ignores its color table, as some on USB adapters may, makes the whole thing fail instead of staying visible. The host says in its ping that it can do this, so older versions still connect.
- While the other Mac is locked, the title bar of its window offers "Unlock" (`Unlock.swift`). The password can be saved in the keychain of the viewer's Mac, once it has worked, and then unlocks the other Mac on each click on Connect. A connection that comes back by itself unlocks nothing, because nobody may be there to see who uses that Mac. The password goes through the inner TLS connection, so the server and the relay cannot read it. The host types it only while its screen is locked and a password field has the focus, and looks again before each character. A wrong password is tried once, and a saved one is then forgotten.
- "Fit to Window" gives the other Mac a virtual screen in the size of the viewer's window, also when it has no monitor (`Screen.swift`). It becomes the main screen, the real ones mirror it, and it follows the window's size. It goes away when the viewer turns it off or leaves, 30 seconds after a lost connection, and with the app. The capture stops while the screens change, so the picture stands still for up to about five seconds. It uses the CoreGraphics classes `CGVirtualDisplay…`, which Apple does not document; they are looked up by name, and a macOS without them only does not offer the button.
- "Start with a black screen", under Advanced for each Mac, makes its screens black on each connection, before a saved password unlocks it. If that fails, only a click unlocks.
- The remote window remembers for each Mac its place and size, and whether "Black Screen" and "Fit to Window" were on; the buttons change that. A new connection first makes the screens black, then unlocks, and then makes the virtual screen, so that the lock screen does not change while a password is typed. While that Mac stays locked, only a click makes the virtual screen. The window can have any shape; without "Fit to Window" the rest of it is black.
- The menu bar item is there as long as the app runs, dimmed while this Mac is not shared. Closing the window leaves only that item; the Dock icon is there while a window is open or minimized. Only Quit ends the app. "About Nubo Dock" in its menu says what the app is, its version and where the code is.
- "Open at login", in the menu of that item and under Advanced, uses `SMAppService` and holds a power assertion while sharing on power. At login the window stays closed, unless this Mac is signed out or something else needs the user. The display is woken and kept on during a session.
- Both sides ping every 2 seconds and give up after 10 seconds of silence. The viewer then connects again by itself, first directly and then through the relay, until its window is closed. A host that ends a session on purpose says why, and the viewer does not come back.
- Copy and paste goes both ways as text, RTF, HTML and PNG, only in a session with control. The viewer sends only while its remote window has the focus. The host never sends what was copied before the session, and marks from password managers (nspasteboard.org) are respected. What arrives is kept from Universal Clipboard.
- Copied files and folders (`Files.swift`): only a list is sent and promised on the other clipboard. Up to 25 MB then come at once, larger ones when somebody pastes, and that program waits for them. The receiver asks for each piece and slows down when answers begin to wait, so that the picture stays smooth. The core checks the whole list, links are made last, and only listed files are given out. Received files are marked as downloaded, as with AirDrop.
- Dragging files (`Drag.swift`) uses the same lists, pieces and checks, and leaves both clipboards alone. Files dropped on the remote window are fetched first, and then the host drops them at that place with its own pointer, so that every program there takes them as usual. They must be there before, because some programs read them as soon as a drag comes over them. The viewer's input waits meanwhile, for about a second. When the viewer drags files on the host, it gets their list. If they leave its window, the host lets go over a panel that takes nothing, and the drag goes on at the viewer's Mac as file promises. The ping's flag says that a version can do this, so older ones still connect.
- Updates (`Updates.swift`, `Updater.swift`) use [Sparkle](https://sparkle-project.org). The feed and the disk image are files of the newest GitHub release, both signed with a key that is not the Apple certificate. `Updates.swift` decides when: with the switch on, after 10 minutes without a session; after a click, once no session is open. A session is also one that is being connected again, or black or virtual screens that wait for a viewer. The host closes its listener in the same step as the last check, so nobody connects in between, and shares again if the app has not quit after two minutes. Sparkle swaps the app in one step. If that fails after the app has quit, Sparkle leaves it closed, so a small shell script opens the app if it is not running a minute later. The app then starts in the menu bar if its window was closed before, unless something needs the user.
- One viewer at a time. A new one that is allowed takes over.

## Limits

- Prototype: no outside security review. The keys and trusted Macs are one item in the login keychain. Other programs of the same user cannot read it but can overwrite it, and so replace this Mac's key and trusted list. Closing that gap needs an Apple Developer ID.
- Main display only. No sound. Turning a virtual screen on or off can move windows on that Mac. Copy and paste leaves out text and pictures over 8 MB, and more than 20,000 files at once. Files lose Finder tags and other extended attributes. Files cannot be dragged out of a full-screen remote window, and on the viewer's Mac only into programs that take file promises, such as Finder and Mail. If a drop on the host fails, only the host's window says so.
- With a black screen, keys typed at that Mac still arrive while a password field has the focus there, because macOS then shows them to no other program. If the app crashes, the screens come back without locking. Locking uses a function that Apple does not document.
- After a restart nothing is reachable until somebody logs in there, and with FileVault also unlocks the disk. The locked screen of somebody who is logged in works, the login window does not. If the app crashes, it starts again only at the next login. That includes a new version that crashes when it starts: nothing brings the old one back.
- Network.framework has no public option to be the TLS server on an outgoing connection, which is why the relay needs the local bridge.
- `build.sh` signs with Nubo's "Developer ID Application" certificate from the login keychain (or `SIGN_CERT`), so that permissions outlast a new build. Without it, macOS asks again after each build. A plain build is not notarized, so macOS blocks it on another Mac ("Apple could not verify…"). To notarize, save credentials once, then build with `NOTARY_PROFILE`:

      xcrun notarytool store-credentials nubo-notary --apple-id YOU@nubosoftware.com --team-id 5YDLEJ7LB4
      NOTARY_PROFILE=nubo-notary SERVER=https://remote.example.com ./build.sh   # also makes build/Nubo-Dock.dmg

  The password it asks for is an app-specific password from account.apple.com (Sign-In and Security). An App Store Connect API key works too (`--key`, `--key-id`, `--issuer`).
- A build updates itself only if it was made with a feed and the public key for it. Any other build has no updater in it. For your own releases, use your own certificate, key and feed:

      build/sparkle-2.11.2/bin/generate_keys --account my-dock      # once, after a build with UPDATE_FEED; prints the public key
      UPDATE_FEED=https://example.com/appcast.xml UPDATE_KEY=<public key> NOTARY_PROFILE=… ./build.sh
      SPARKLE_ACCOUNT=my-dock ./appcast.sh https://example.com/1.2/Nubo-Dock.dmg https://example.com/1.2   # makes build/appcast.xml

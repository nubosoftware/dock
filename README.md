<p align="center"><img src="branding/icon-256.png" width="128" height="128" alt="Nubo Dock icon: a volcano on a laptop screen"></p>
<h1 align="center">Nubo Dock</h1>
<p align="center">See and control your other Mac from this one.</p>

Nubo Dock is an open source remote desktop for Macs. Sign in with the same Google or Microsoft account on each Mac, turn on a switch on the Mac you want to reach, and click **Connect** on the other one. You can run the server yourself.

> **Prototype.** It works, but it has had no outside security review. See [Limits](#limits).

## What it does

- **Fast picture.** Video is HEVC from the Mac's own video hardware. When the connection is slow, it skips frames instead of falling behind.
- **Direct when possible.** Macs connect straight to each other. When they can't, they go through a relay, which cannot read what it passes on.
- **Copy and paste both ways:** text, pictures, files and folders.
- **Drag and drop both ways:** drag files into the remote window, or out of it.
- **There when you need it.** It can open at login, keep the Mac awake while it has power, and reconnect by itself.

## Who can control your Mac

**Only the Macs you switch on, and only you can switch them on, at your own Mac.**

- Each Mac keeps its own list of who may control it. The server can pass on the question "may I?", but it can never grant access.
- The two Macs check each other's keys and encrypt the connection end to end with TLS 1.3, also through the relay.
- Your Mac's key is made in its Secure Enclave. The app stores no password.

A hacked server could still show a false Mac under a name you know, and hope that you switch it on. The app marks Macs it has not seen before as **New**, and **Advanced** shows short keys to compare. [PROTOCOL.md](backend/PROTOCOL.md) has the full rules and what they do not cover.

## Get started

You need two Macs with Apple silicon and macOS 15 or newer, and a server that both can reach.

### 1. Run a server

[DEPLOY.md](backend/DEPLOY.md) sets up sign-in, a relay and HTTPS on one small Linux server with Docker Compose. You also need a Google or Microsoft sign-in client, which it explains.

### 2. Build the app

You need Xcode's command line tools and version 0.0.25 of the [Blood](https://github.com/anomalyco/blood) compiler. Blood changes quickly, so ask for that version:

    curl -fsSLO https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
    sh install.sh --version 0.0.25

Then build:

    cd remote-mac
    SERVER=https://remote.example.com ./build.sh

This makes `build/Nubo Dock.app`, which already knows your server. A plain build is not notarized, so macOS blocks it on other Macs. [The app's README](remote-mac/README.md#limits) explains signing and notarizing.

### 3. Connect

1. Open Nubo Dock on both Macs and sign in with the same account.
2. On the Mac you want to control, allow **Screen & System Audio Recording** and **Accessibility** when it asks, and turn on **Can control this Mac** next to the other Mac.
3. On the other Mac, click **Connect**.

## Limits

- Macs with Apple silicon only.
- It shows the main display only, without sound, to one viewer at a time.
- After a restart, a Mac can't be reached until somebody logs in there.
- Other programs you run on a Mac could overwrite its list of trusted Macs, though they can't read it.

There is more in [the app's README](remote-mac/README.md#limits).

## What is where

| Folder | What |
|---|---|
| [`remote-mac/`](remote-mac/README.md) | The Mac app, in Swift, with a core in Blood that has no macOS code |
| [`backend/`](backend/README.md) | The server and the relay, in TypeScript on Node.js |
| [`backend/PROTOCOL.md`](backend/PROTOCOL.md) | What the app and the server agree on |
| `tilediff/` | A measurement of finding changed parts of the screen, in Blood and C |
| `branding/` | The icon. `make-icon.sh` makes the app's icon from `icon.svg` |

## Contributing

Issues and pull requests are welcome. For a larger change, please open an issue first. Before sending a pull request, run the tests for the part you changed:

    (cd remote-mac && ./build.sh && ./test.sh)
    (cd backend && npm ci && npm run check && npm test)

The app's sign-in tests start the backend, so run `npm ci` in `backend/` first.

## License

[Apache License 2.0](LICENSE). Copyright 2026 Nubo Software Ltd.

<p align="center"><img src="branding/icon-256.png" width="128" height="128" alt="Nubo Dock icon: a volcano on a laptop screen"></p>
<h1 align="center">Nubo Dock</h1>
<p align="center"><b>Your Macs, within reach 24/7, from anywhere.</b><br>An open source remote desktop for Macs. Use our community server, or run your own.</p>
<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="License: Apache 2.0"></a>
  <a href="https://github.com/nubosoftware/dock/releases/latest"><img src="https://img.shields.io/badge/download-latest%20release-brightgreen" alt="Download the latest release"></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-black?logo=apple" alt="macOS 15 or newer">
  <img src="https://img.shields.io/badge/Apple%20silicon-required-black" alt="Apple silicon required">
</p>
<p align="center"><img src="branding/demo.webp" width="100%" alt="A demo in 32 seconds: a click on Connect opens the screen of another Mac in a window. A coding agent works there in a terminal, a web page is scrolled, and the window is closed again."></p>

Sign in with the same Google or Microsoft account on each Mac, turn on a switch on the Mac you want to reach, and click **Connect** on the other one. There are no codes to type and no ports to open on your Macs.

```sh
brew install --cask nubosoftware/tap/nubo-dock
```

Or **[download Nubo Dock for Mac](https://github.com/nubosoftware/dock/releases/latest)**. It is ready to use with our [community server](#the-community-server), which is currently free for personal use.

> **Prototype.** It works, but it has had no outside security review. After a restart, somebody has to log in at a Mac before you can reach it again. See [Limits](#limits).

## Why we built it

At Nubo, our software factory runs on Mac minis. They work around the clock, and we want to see and control them 24/7, from anywhere: from the office, from home or on the road.

For that we needed four things:

- **It connects from any network.** The Macs find a direct path to each other, and use a relay when there is none.
- **It is ready when we are.** The app opens at login, keeps the Mac awake while it has power, and reconnects by itself.
- **Nobody else can let themselves in.** Access is given at the Mac itself. Even our own server cannot grant it.
- **It is ours to run.** The app, the server and the relay are all in this repository.

If you have a Mac mini in a closet, a build machine in the office or a second Mac at home, it can do the same for you.

## What you get

| | |
|---|---|
| **Fast picture** | HEVC video from the Mac's own video hardware. On a slow connection it skips frames instead of falling behind. |
| **Pointer without delay** | The pointer is sent separately from the video, so it moves as fast as your own. |
| **Direct when possible** | Macs connect straight to each other over TCP or UDP. The relay is only the fallback. |
| **Copy and paste, both ways** | Text, pictures, files and folders. |
| **Drag and drop, both ways** | Drag files into the remote window, or out of it. |
| **Your shortcuts go along** | Command-Tab, Command-Space and the others work on the remote Mac while its window has the focus. |
| **Black Screen** | Makes the other Mac's screens black and blocks its keyboard and mouse while you work. It locks when you leave. |
| **Unlock** | Gets past the lock screen of a Mac where somebody is logged in, with a password you type or save. |
| **Fit to Window** | Gives the other Mac a virtual screen in the size of your window. |
| **Private by design** | Encrypted end to end with TLS 1.3. The relay cannot read what it passes on. |
| **Your server or ours** | Start with the community server, or run your own on one small Linux server with Docker Compose. |

## How it connects

```mermaid
flowchart LR
    A["Your Mac"] -- "1. direct TCP" --> B["Mac mini"]
    A -- "2. direct UDP" --> B
    A -- "3. fallback" --> R["Relay"] --> B
    S["Server"] -. "sign-in, who is online" .- A
    S -. "sign-in, who is online" .- B
```

The server helps the Macs find each other. The screen, keyboard and files travel between the two Macs, encrypted the same way on every path. The direct UDP path needs a STUN server, which [DEPLOY.md](backend/DEPLOY.md#4-settings) shows how to add.

## Who can control your Mac

**Only the Macs you switch on, and only you can switch them on, at your own Mac.**

- Each Mac keeps its own list of who may control it. The server can pass on the question "may I?", but it can never grant access.
- The two Macs check each other's keys and encrypt the connection end to end, also through the relay.
- Your Mac's key is made in its Secure Enclave, and signing in stores no password. If you save another Mac's password for **Unlock**, it stays in your own Mac's keychain, and the server and the relay cannot read it.

A hacked server could still show a false Mac under a name you know, and hope that you switch it on. The app marks Macs it has not seen before as **New**, and **Advanced** shows short keys to compare. [PROTOCOL.md](backend/PROTOCOL.md) has the full rules and what they do not cover.

**If somebody who called or wrote to you asks you to install Nubo Dock or to turn on a switch, stop.** It may be a scam. Nubo will never call you to ask for access to your Mac.

Found a security problem? [SECURITY.md](SECURITY.md) says how to tell us privately.

## Get started

You need two Macs with Apple silicon and macOS 15 or newer.

1. On both Macs, run `brew install --cask nubosoftware/tap/nubo-dock`. Without Homebrew, download `Nubo-Dock.dmg` from the [latest release](https://github.com/nubosoftware/dock/releases/latest), open it, and drag **Nubo Dock** to **Applications**. The app is signed and notarized by Nubo.
2. Open it from **Applications** on both Macs and sign in with the same Google or Microsoft account.
3. On the Mac you want to control, allow **Screen & System Audio Recording** and **Accessibility** when it asks, and turn on **Can control this Mac** next to the other Mac.
4. On the other Mac, click **Connect**. It needs **Accessibility** too, if you want shortcuts such as Command-Tab to go to the remote Mac.

## Updates

Nubo Dock looks for a new version once a day and tells you in its window. It installs one when you click, or by itself if you turn on **Install updates automatically** under **Advanced**. Turn that on for a Mac that nobody sits at.

- **It does not interrupt you.** The app restarts to update, but only when no Mac is connected in either direction. By itself it waits until that has been so for 10 minutes. Your sign-in, switches and permissions stay.
- **If something goes wrong with the download,** or it is not signed by Nubo, the version you have keeps running.
- **Somebody has to be logged in** on that Mac, as for everything else in Nubo Dock.
- **New versions arrive over about a week,** not on all Macs at once, so that we can stop a bad one. **Check for Updates…** in the menu gets it right away.

**What it reveals.** The app asks GitHub, not our server. GitHub sees your IP address, the time, and the versions of Nubo Dock and of [Sparkle](https://sparkle-project.org), which does the updating. Nothing else about you or your Mac is sent. Nubo sees only how often a file was downloaded. To stop the daily check, run `defaults write com.nubosoftware.dock SUEnableAutomaticChecks -bool NO`.

**What you trust.** With automatic updates on, you trust Nubo to choose what runs on that Mac later, too. An app you build yourself never updates itself.

**From 0.1.1 or older,** update by hand once: quit Nubo Dock, download the disk image, and replace the app in Applications.

## The community server

The app from our releases signs in to `https://dock.nubo.co:9743`. Nubo runs this server so that you can try Nubo Dock without setting up anything.

**It is currently free for personal use, and it comes with no guarantee.** It may be slow or down. We may change it, limit it or close it at any time, also without notice. If you depend on Nubo Dock, or use it for work, please [run your own server](#run-your-own-server). It is the same software.

**Limits.** Each account can have 2 connections through the relay at the same time, and 10 GB of relay traffic a day, which is about 5 hours at 4 Mbit/s. Direct connections have no limit, because they do not pass through the server. We may change these numbers.

**What it can see.** It cannot see your screen, keyboard, files or passwords, and it cannot let anybody control your Mac. It keeps:

- the ID that Google or Microsoft gives your account. Your email address is used to sign you in and shown in the app, but it is not stored.
- your Macs: name, public key, when each was last online, and which one may control which
- a log of sign-ins and connections, for 90 days. From it we count the connections of each day. We keep that total for longer, and it says nothing about you or your Macs.

While your Macs are online, it also passes their network addresses between them, so that they can connect directly. If you remove a Mac from your account, the server stops accepting it but keeps its record. There is no button to delete an account yet. To have yours deleted, write to privacy@nubosoftware.com and include the short key of one of your Macs, which **Advanced** shows. We need it to find your account, because we do not store your email address.

**If it does not connect,** your network may block TCP ports 9743 and 9744, which the community server uses.

## Run your own server

[DEPLOY.md](backend/DEPLOY.md) sets up sign-in, a relay and HTTPS on one small Linux server with Docker Compose. You also need a Google or Microsoft sign-in client, which it explains.

The downloaded app works with your server too. Before you sign in, open **Advanced** and change **Server** to your address. If you are already signed in, sign out first.

## Build the app yourself

You need Xcode's command line tools, CMake (`brew install cmake`) and version 0.0.30 of the [Blood](https://github.com/anomalyco/blood) compiler. Blood changes quickly, so ask for that version:

    curl -fsSLO https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
    sh install.sh --version 0.0.30

Then build:

    git clone --recurse-submodules https://github.com/nubosoftware/dock.git
    cd dock/remote-mac
    SERVER=https://remote.example.com ./build.sh

This makes `build/Nubo Dock.app`, which already knows your server. Without `SERVER`, the app asks for one. The first build takes a few minutes, because it also builds the network libraries. It has no updates: to get a new version, pull and build again. A plain build is not notarized, so macOS blocks it on other Macs. [The app's README](remote-mac/README.md#limits) explains signing and notarizing.

## Limits

- Macs with Apple silicon only.
- It shows the main display only, without sound, to one viewer at a time.
- After a restart, a Mac can't be reached until somebody logs in there. Plan for this on a Mac that nobody sits at.
- **Fit to Window** is made to work without a monitor too, but we have not confirmed it on a Mac mini that has none.
- Other programs you run on a Mac could overwrite its list of trusted Macs, though they can't read it.

There is more in [the app's README](remote-mac/README.md#limits).

## What is where

The app is Swift, with a small core in [Blood](https://github.com/anomalyco/blood) for the message format, the video pacing and the choice of the path between the Macs. The core has no macOS code, so that a Windows app can use it too.

| Folder | What |
|---|---|
| [`remote-mac/`](remote-mac/README.md) | The Mac app, in Swift and Blood |
| [`backend/`](backend/README.md) | The server and the relay, in TypeScript on Node.js |
| [`backend/PROTOCOL.md`](backend/PROTOCOL.md) | What the app and the server agree on |
| `tilediff/` | A measurement of finding changed parts of the screen, in Blood and C |
| `branding/` | The icon and the demo. `make-icon.sh` makes the app's icon from `icon.svg` |

## Contributing

Issues and pull requests are welcome. For a larger change, please open an issue first. Before sending a pull request, run the tests for the part you changed:

    (cd backend && npm ci && npm run check && npm test)
    (cd remote-mac && ./build.sh && ./test.sh)

The app's sign-in tests start the backend, so run `npm ci` in `backend/` first.

Working with a coding agent? [AGENTS.md](AGENTS.md) has the instructions for Claude Code, Codex, Cursor, Gemini CLI, Copilot and others.

## License

[Apache License 2.0](LICENSE). Copyright 2026 Nubo Software Ltd.

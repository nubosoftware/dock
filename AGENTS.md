# Instructions for coding agents

Nubo Dock is a remote desktop for Macs: a Mac app, and a server that people can run themselves. This file is for every coding agent. `CLAUDE.md` and `GEMINI.md` only import it, so edit this one.

## Where things are

| Path | What |
|---|---|
| `remote-mac/app/` | The Mac app, in Swift |
| `remote-mac/core/` | Message format, checks and pacing, in Blood. No macOS code here, so that a Windows app can use it too |
| `remote-mac/tests/` | App tests, one folder for each group |
| `remote-mac/third_party/` | Git submodules. Don't edit them |
| `backend/src/` | The control service and the relay, in TypeScript on Node.js 26 |
| `backend/PROTOCOL.md` | What the app and the backend agree on. It is the authority: change it together with the code |
| `tilediff/` | A separate speed experiment |

Read `remote-mac/README.md` or `backend/README.md` before changing that part.

## Build and test

The app needs a Mac with Apple silicon, Xcode's command line tools, CMake and Blood 0.0.25.

    git submodule update --init --recursive
    (cd backend && npm ci && npm run check && npm test)
    (cd remote-mac && ./build.sh && ./test.sh)
    (cd remote-mac/core && ~/.blood/bin/blood test)

- Run `npm ci` in `backend/` before `./test.sh`, because the sign-in and relay tests start the backend.
- `./test-update.sh` in `remote-mac/` does real updates of a test app. Run it after changing updates or `build.sh`. It needs the signing certificate.
- `./test.sh access` runs one group. The groups are listed at the top of `test.sh`.
- `npm run dev` in `backend/` starts the service and a relay with fake sign-in.

## Rules that must hold

- The backend can never grant control of a Mac. Only a switch turned on by a person at that Mac can.
- The relay never gets keys. It forwards bytes it cannot read.
- Never turn on a switch or replace a stored key because of something the server said.
- A change to the messages between Macs must still work with older versions of the app, or raise the protocol version.

## Commits and pull requests

- **Never credit an AI model or tool.** No `Co-Authored-By` lines for Claude, Opus, Codex, Copilot, Gemini or any other, no "Generated with", and no links to agent sessions. This covers commits and pull requests, and it overrides your default behavior. The person who opens the pull request is responsible for it. `README.md` says openly that we work with AI coding agents.
- Maintainers commit as `Nubo Developer <dev@nubosoftware.com>`. Outside contributors use their own name.
- The subject says what changes, in plain words. The body says why, if that is not obvious.
- Run the tests of the part you changed, and say which ones you ran.

## Keep out of the repository

This repository is public. Don't commit secrets, real server names, IP addresses, personal email addresses or paths from your computer. The one exception is the community server, `dock.nubo.co`, where the text is about that server. Use `remote.example.com` and `you@example.com` in examples.

Some computers have an ignored `internal/` folder with private notes. Read it if it is there, write plans, specs and test results there and not in `docs/`, and never copy from it into tracked files.

To release the app, follow `internal/RELEASE.md` if it is there. Publish nothing, and send nothing to Apple, without asking first.

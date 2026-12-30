# Backend

The control service for the remote desktop: sign-in, devices, presence, organizations and connection tickets. And the relay, a separate program that joins two computers and forwards bytes it cannot read. `experiments/` holds measurements.

What the apps and the backend agree on is in [PROTOCOL.md](PROTOCOL.md). The main rule: **the backend helps computers find each other, but can never grant control of one.**

## Run

Needs Node.js 26 or later (`.nvmrc` pins it: `nvm use`).

    npm ci
    npm run check
    npm test
    npm start          # control service; settings from .env or the environment
    npm run relay      # relay
    npm run dev        # both, with fake sign-in, for developing the apps

| Variable | Meaning |
|---|---|
| `PUBLIC_URL` | Address people and apps use. HTTPS, except on localhost |
| `OTHER_URLS` | More addresses that it answers under, separated by commas, such as an old name that some apps still use. Each needs its own redirect address and certificate |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | Google sign-in. Register `<PUBLIC_URL>/v1/auth/callback` as the redirect address |
| `MICROSOFT_CLIENT_ID`, `MICROSOFT_CLIENT_SECRET` | Microsoft sign-in, same redirect address. At least one provider is needed |
| `ALLOWED_USERS` | Who may create an account: verified emails or `issuer|subject`, separated by commas. Empty means nobody new; the refusal page shows the ID to add |
| `SIGNUP=open` | Lets anyone create an account. Set the relay limits below too |
| `RELAYS` | `id=host:port`, or `id=tls://host:port` for a relay with its own certificate, separated by commas |
| `HOST`, `PORT` | Where to listen. Default `127.0.0.1:8080`; put an HTTPS proxy in front |
| `TRUST_PROXY=1` | Take the client address from the last `X-Forwarded-For` entry. Set it only behind your own proxy; without it, everyone behind the proxy shares one rate limit |
| `DATA_DIR` | Database and ticket key. Default `data`. Back it up and keep it private |
| `TICKET_KEY_FILE` | Ticket signing key, if kept elsewhere. Created if missing |

Relay settings:

| Variable | Meaning |
|---|---|
| `RELAY_ID` | The `id` used for it in `RELAYS` |
| `CONTROL_URL` | Where to fetch the ticket key at start. Use HTTPS unless both are on one private network |
| `RELAY_HOST`, `RELAY_PORT` | Where to listen. Default `0.0.0.0:7443` |
| `RELAY_TLS_CERT`, `RELAY_TLS_KEY` | Certificate files, to accept `tls://`. Read at start, so restart after renewing |
| `RELAY_MAX_SESSIONS` | Connections in all. Default 500 |
| `RELAY_ACCOUNT_SESSIONS` | Connections at the same time for each account. Not set means no limit |
| `RELAY_ACCOUNT_GB_PER_DAY` | Traffic for each account in a UTC day, both directions together. Not set means no limit. Counted in memory, so a restart begins again |

## Google sign-in

1. In the [Google Cloud console](https://console.cloud.google.com/auth/overview), create or pick a project and set up the Google Auth Platform: app name, support email and audience.
2. Under **Clients**, create a client of type **Web application**.
3. Add the redirect address exactly: `<PUBLIC_URL>/v1/auth/callback`, for example `http://127.0.0.1:8080/v1/auth/callback`. Google allows plain HTTP only for localhost.
4. Put the client ID and secret in `backend/.env`, which git ignores:

```
PUBLIC_URL=http://127.0.0.1:8080
GOOGLE_CLIENT_ID=…
GOOGLE_CLIENT_SECRET=…
ALLOWED_USERS=you@example.com
```

## Deploying

See [DEPLOY.md](DEPLOY.md): the control service, a relay and HTTPS on one server with Docker Compose.

To build the image through a private npm registry: `docker build --secret id=npmrc,src=$HOME/.npmrc .`

## Good to know

- Run one control service only. Presence, sign-ins in progress and rate limits are in memory, and data is in SQLite.
- `src/policy.ts` decides who an organization lets in. Hosts must apply the same rules themselves.
- Audit events are kept for 90 days. Nothing shows them yet.

# Deploying the backend

Runs the control service, one relay and Caddy (HTTPS with automatic certificates) on one Linux server, using `compose.yaml`. `remote.example.com` stands for your domain.

## 1. Server and domain

- A small Linux server with a public IP address, about 1-2 CPUs and 2 GB of memory, with Docker and its Compose plugin. Choose a region close to the computers that will connect, because distance adds delay.
- Open TCP ports **80**, **443** and **7443** to everyone, and SSH only to yourself.
- Open **3478/udp** too, for the STUN server that lets the Macs find a direct UDP path. Without it everything still works, through the relay.
- Point the domain at the server's IP address **before** the first start, because the certificate depends on it.
- Relay traffic is about 2 GB per hour in one direction at 4 Mbit/s, and up to 14 GB at 30 Mbit/s. Check what the provider charges.

## 2. Sign-in

In the Google Cloud console, under **Google Auth Platform > Clients**, use a client of type **Web application** and add exactly this redirect address:

    https://remote.example.com/v1/auth/callback

Changes can take from five minutes to a few hours. Microsoft uses the same address, with `MICROSOFT_CLIENT_ID` and `MICROSOFT_CLIENT_SECRET`.

## 3. Copy the files

From the root of the repository, on your computer:

    rsync -av --exclude .env --exclude data --exclude node_modules backend/ USER@SERVER:remote-backend/

## 4. Settings

On the server, create `remote-backend/.env`:

    DOMAIN=remote.example.com
    GOOGLE_CLIENT_ID=...
    GOOGLE_CLIENT_SECRET=...
    ALLOWED_USERS=you@example.com

`ALLOWED_USERS` lists who may create an account, separated by commas. To let everybody with a Google or Microsoft account in, set `SIGNUP=open` instead, and limit the relay, because its traffic costs you money:

    SIGNUP=open
    RELAY_ACCOUNT_SESSIONS=2       # relayed connections at the same time, for each account
    RELAY_ACCOUNT_GB_PER_DAY=10    # relay traffic, for each account
    RELAY_MAX_SESSIONS=100         # relayed connections in all

One person can have more than one account, so watch the server's total traffic too. Compose sets `PUBLIC_URL`, `RELAYS` and the ports itself.

`STUN` is a list of STUN servers, `host:port` separated by commas, that the backend gives to the apps. Without it there is no direct UDP path. `compose.yaml` does not start a STUN server. To run one on the same server, create `remote-backend/compose.override.yaml`, which Compose reads by itself:

    services:
      control:
        environment:
          STUN: ${DOMAIN}:3478
      stun:
        image: coturn/coturn:4.6.3
        restart: unless-stopped
        network_mode: host   # so that it reports the real address and not Docker's
        command: [--stun-only, --listening-port=3478, --no-cli, --no-tls, --no-dtls, --fingerprint, --log-file=stdout, --simple-log]

## 5. Start

    cd remote-backend
    chmod 600 .env
    docker compose up -d --build

Check from any computer:

    curl https://remote.example.com/healthz      # {"ok":true}
    nc -vz remote.example.com 7443               # succeeded

## 6. Connect the apps

On each Mac:

1. If it is signed in to another server, click **Sign Out**.
2. Set **Server** to `https://remote.example.com`. It is under **Advanced**, or on the sign-in screen of a new installation.
3. Sign in with the same account on every Mac. The address must be in `ALLOWED_USERS`.
4. On the Mac to be controlled, turn on **Can control this Mac** next to the other one. Switches that are already on stay on, because each Mac keeps its own list.

To build an app that already knows the server, run `SERVER=https://remote.example.com ./build.sh` in `remote-mac/`.

To test the relay, put the Macs on different networks, for example one on a phone's hotspot, and click **Connect**. The viewer shows "(Relay)" next to the name, and `docker compose logs relay` shows a `session.ended` line after disconnecting.

## Update

1. [Back up](#back-up) first: a new version may change the database, and an older version cannot open it afterwards.
2. Copy the files again as in step 3. Your `.env` on the server is kept.
3. On the server, in `remote-backend`:

       docker compose up -d --build

This ends running connections. **Update the server before the apps.** A newer app says so if the server is too old for asking and showing access.

## Change the address

Apps sign in with the server's exact address, so a new `DOMAIN` alone would disconnect them. Keep the old address too: add `OTHER_URLS=https://old.example.com` to `.env`, keep a certificate for it, and keep its redirect address at Google or Microsoft.

## Back up

The `data` volume holds the database and the ticket signing key. Keep copies private.

    docker compose stop control
    docker compose cp control:/data ./backup-$(date +%F)
    docker compose start control

Never run `docker compose down -v`: `-v` deletes the data. Without a backup, everyone would have to sign in again and organizations would have to be created again. Which Macs may control which is kept, because each Mac stores that itself.

## If something is wrong

| Problem | Look at |
|---|---|
| No HTTPS, or a certificate error | `docker compose logs caddy`. Usually the domain does not point here yet, or port 80 or 443 is closed |
| `redirect_uri_mismatch` | The address in step 2 must match exactly |
| "No access to this server" | Add the ID shown on that page to `ALLOWED_USERS`, then `docker compose up -d` |
| "The server has to be updated…" in the app | Follow [Update](#update) |
| Connections always use the relay | Port 3478/udp must be open and `STUN` set (`docker compose logs stun`). A VPN, WARP or a phone hotspot can also prevent a direct path |
| Macs are online but do not connect | Port 7443 must be open. See `docker compose logs relay` |
| The app says "Not connected to the server" | `docker compose logs control`. The server address in the app must be exactly `https://` and the domain |

## Tested so far

The whole setup was started on a Mac on 2026-12-28 with a local certificate: HTTPS, the sign-in redirect, the control channel, the relay and a restart. Not tested: a public domain and its certificate, the backup commands, and Linux servers.

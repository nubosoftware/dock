# Protocol between the apps and the backend

Draft 4, 2026-12-29. The control service in `src/` implements sign-in, the control channel, statements and tickets. `src/relay.ts` implements the relay. Draft 4 adds `access.*` and `device.leave` for the simpler app, and deprecates pairing codes and `vouch.*`. App work is listed under [App requests](#app-requests).

Decided: personal use first, unattended access, Google/Microsoft sign-in, hosted by us and self-hosted, strict device trust **and** organization admin trust, many-to-many access between users and devices, TCP first, then direct UDP. The rest is proposed.

## Rules that must hold

1. **The backend can never grant control.** A host accepts a viewer only because of a key in its own list or a statement signed by an organization admin's device. The backend stores and delivers statements but cannot create them. What it says about access (`allows_me`, `asks_me` and so on) is only for display and for passing on a question. A host never acts on it without a click by someone at the host, and the backend never refuses `connect` because of it.
2. **The relay never gets keys** and only forwards encrypted bytes.
3. **The backend can only take away.** It refuses tickets for revoked devices and grants, but its approval alone is never enough.

## Trust

A host can use either or both of these. A viewer gets in if one of them allows it.

| | Personal trust | Organization trust |
|---|---|---|
| Who decides | Someone at the host | An organization admin |
| Host stores | Trusted viewer public keys | The organization's root public key |
| Starts with | A switch on the host, "can control this Mac" | Joining the organization, confirmed on the host |
| Backend hacked | No access by itself. It could show a false device while someone turns on a switch, see [below](#the-switch-on-the-host) | No access |

Joining an organization gives its admins the power to allow access to that computer, including for themselves. The host must say so before joining, show which organization it belongs to, and allow leaving locally.

### The switch on the host

Both computers are signed in as the same user. Someone at the host turns on "can control this Mac" next to a device. The host then:

1. takes `key` for that device from `devices.list`, only from an entry with `own: true`,
2. checks that the key hashes to the `device` ID the person clicked,
3. stores the key in its own trusted list, and
4. sends `access.publish`, so the other devices can show it.

Turning it off removes the key, ends a running session of that device and publishes again. The viewer pins the host's key in the same way, when the person first connects to it.

**What this trusts the backend with.** The hash proves that key and ID belong together, not whose device it is. A hacked backend could show an attacker's device under a known name, and if someone turns on its switch at that moment, that device gets in. It could also show a false request (`asks_me`) to invite that click, or show a viewer a false host. It still cannot grant anything without the click, and it cannot change or replace keys that are already stored. So the app must:

- never turn on a switch by itself, and never because of `asks_me` alone,
- never replace a stored key because the list shows another one; a device with a new key is a new device with the switch off,
- show the name it stored with the key for a trusted device, and mark devices that are new.

### Keys

- Every device has a P-256 signing key, in the Secure Enclave or TPM where available. The device ID is the base64url SHA-256 of the public key in SPKI DER form.
- The organization root key is also P-256, and separate. The organization ID is its hash, made the same way as a device ID, so pinning the ID pins the key. It is created on the first admin's device. Its private part must be saved as an offline recovery key, because without any admin key the organization has to be created again and every host has to rejoin.

### Signed statements

Statements are compact JWS with `alg: ES256` and `typ: rd-statement+jwt`. Verifiers reject any other algorithm or type. Every statement has `v: 1`, `type`, `org`, `jti`, `iat`, `exp` and `iss` (the signer's device ID, or `root`). `revocations` has no `exp`. Times are in seconds; `iat` may be at most 5 minutes ahead.

| `type` | Signed by | Extra fields | Meaning |
|---|---|---|---|
| `admin` | root | `device`, `key` (its SPKI public key, base64url) | This device's key may sign the statements below |
| `member_device` | admin | `user`, `device` | This device belongs to this user |
| `grant` | admin | `user`, `host` | This user may control this host |
| `revocations` | admin or root | `seq`, `jtis`, `devices` | Everything revoked so far; `seq` only goes up. IDs of expired statements may be dropped, devices never |

`grant` links one user to one host. A user can have many grants, and so can a host, which gives the many-to-many model. Device groups can be added later as another statement type.

A host accepts a viewer device through an organization only if all of these hold:

1. Root signed an `admin` statement for the signer of each statement used.
2. A `member_device` links the viewer's key to user U.
3. A `grant` links U to this host's own device ID.
4. All of them name the pinned organization and are not expired.
5. Each signer is still an admin, and a new `revocations` was not signed by a device that the current one lists.
6. None is listed in the newest `revocations` the host has seen, and neither is any device involved. The host never goes back to a lower `seq`.

`src/policy.ts` implements these rules and can serve as the reference. Revoking an admin's device also ends every statement it signed, so another admin must sign those again. When a new `revocations` arrives, the host must also end any running session it no longer allows.

**Limit of revocation:** an honest backend blocks revoked access at once and pushes the new list to hosts. A hacked backend could hide a revocation from a host, so expiry is the backstop. Proposed lifetimes: `grant` and `member_device` 90 days, `admin` 1 year. Admin apps renew them automatically. If no admin device is online for 90 days, access through the organization stops.

### Joining without trusting the backend

An invite carries a secret that the backend never sees. Without it, a hacked backend could show an admin an attacker's device under a real user's name.

1. The admin's app makes a random 32-byte `secret` and keeps it. It gives the person `<org ID>.<secret, base64url>` directly, not through the backend.
2. It registers `lookup = HMAC-SHA256(secret, "rd-invite-id-v1")` with `invite.create`, for the role `user` or `host`. An invite works once, for 1 day by default and 7 at most.
3. The joining app sends `org.join` with `lookup` and `proof = HMAC-SHA256(secret, "rd-invite-proof-v1\0" + org ID + "\0" + role + "\0" + device ID)`.
4. A joining host checks that the returned `root_key` hashes to the organization ID in the invite, then pins it.
5. **The admin's app must check the proof** before signing `member_device` or `grant` for that device.

Joining alone gives no access. The backend refuses statements about devices that have not joined.

## Sign-in

1. The app opens the system browser at `GET /v1/auth/start?provider=google|microsoft&code_challenge=…&state=…&redirect_uri=…`, with PKCE S256. `redirect_uri` is `http://127.0.0.1:<port>/<path>` or `http://[::1]:<port>/<path>`, and `state` is 16 to 128 base64url characters.
2. The backend runs the OpenID Connect code flow with its own state, nonce and PKCE.
3. The browser returns to the app with a one-time code, valid for 60 seconds.
4. The app calls `POST /v1/devices` and gets `{"device","user","email"}`:

```json
{"code":"…","code_verifier":"…","public_key":"<SPKI, base64url>","name":"Mac mini","platform":"macos|windows","can_host":true,"sig":"…"}
```

`sig` covers `"rd-enroll-v1\0" + server origin + "\0" + code`. Everywhere in this document, signatures are ECDSA P-256 with SHA-256, as raw `r||s` (64 bytes) in base64url without padding, and `\0` is one zero byte.

Users are identified by issuer and subject, never by email. Accounts are not merged because emails match. `email` in the reply to enrolling is only for showing which account it is. It can be null, is not always verified by the provider, and the backend does not keep it.

**Without a screen:** `POST /v1/auth/device` with `name` and `code_challenge` returns `device_code`, `user_code` and `verification_uri` to open on another device, in the style of RFC 8628. The app polls `POST /v1/auth/device/token` with `device_code` every 5 seconds until it gets a `code`, then enrolls as above. While waiting, the error is `authorization_pending` or `slow_down`; it ends with `access_denied` or `expired_token`. Enrolling this way does not make the device trusted by any other device.

After enrollment there is no stored login token. The device proves its key each time it connects.

## Control channel

`GET /v1/ws` over TLS, one per online device, JSON text messages, at most 64 KiB each. Requests carry `id` and `type`. Replies repeat `id`, with `type` `ok` or `error`; errors have `error` and sometimes `detail`.

1. Server: `{"type":"challenge","nonce":"…"}`
2. Device: `{"type":"auth","device":"…","sig":"…"}`. The signature covers `"rd-ws-auth-v1\0" + server origin + "\0" + nonce`, so another server cannot reuse it.
3. Server: `{"type":"ready","device":"…","user":"…","revoked":["…"],"revoked_with_vouched":["…"]}`. Drop the `revoked` devices from the trusted list, and for those also in `revoked_with_vouched`, everything they approved.

The server pings every 20 seconds and marks a device offline after 45 seconds of silence. Devices reconnect with random backoff from 1 to 60 seconds.

| Request | Fields | Reply |
|---|---|---|
| `devices.list` | | `devices`: own computers and granted hosts, with `device`, `key`, `name`, `platform`, `can_host`, `online`, `last_seen`, `own`, `orgs`, and the access fields below |
| `device.revoke` | `device`, `with_vouched` (default false) | For good: also deletes its published list, its place in other lists and its requests |
| `device.leave` | | Signing out. After the reply the server closes with 1000. See [Signing out](#signing-out) |
| `access.publish` | `state` (`ready`, `needs_setup` or `off`), `viewers` (at most 100 device IDs) | Which devices may control the sender. See [Showing who has access](#showing-who-has-access) |
| `access.ask` | `host` | The sender would like to control `host` |
| `access.cancel` | `host` | Takes the question back |
| `access.decline` | `device` | The sender, a host, says no to `device` |
| `connect` | `host`, `purpose` (`control`, the default, or `pair`, deprecated) | `session`, `purpose`, `role`, `peer`, `peer_key`, `peer_name`, `relay` (`id`, `address`, `tls`, `ticket`, or null if none is set up) |
| `session.reject` | `session`, `error` | Sent by the host |
| `org.create` | `root_key`, `name`, `admin` (statement naming this device) | `org` |
| `org.list` | | `orgs`, with this device's `role` and whether it is `admin` |
| `org.get` | `org` | Admins only: `root_key`, `statements`, `joined` (with `lookup` and `proof`) |
| `invite.create` | `org`, `lookup`, `role`, `ttl` | |
| `org.join` | `lookup`, `role`, `proof` | `org`, `name`, `root_key`, `revocations` |
| `org.leave` | `org`, `role` | |
| `statements.put` | `org`, `statements` (at most 100, all or none) | |

| Push | Meaning |
|---|---|
| `devices.changed` | Ask for the list again |
| `device.revoked` | Drop `device` from the trusted list and end its session. With `with_vouched`, also everything it approved |
| `session.offer` | To the host: as the `connect` reply, plus `organizations` (`org` and the `statements` proving access). Empty means only personal trust can apply |
| `session.rejected` | To the viewer, with the host's `error` |
| `org.state` | To a host: the current `revocations` for `org`, on connecting and when they change |
| `org.changed` | To admins: ask with `org.get` again |

Close codes: 4000 `replaced` by a newer connection, 4001 `unauthorized`, 4002 `bad_request`, 4003 `revoked`, and 1000 after `device.leave`. Do not reconnect automatically after any of these.

### Showing who has access

Only between devices of the same user, and only for display. `connect` works the same whatever is published, and the host answers with `session.reject` `not_trusted` if it does not trust the viewer.

`devices.list` has for each device:

| Field | Meaning |
|---|---|
| `allows_me` | The last list this device published has the caller |
| `host_state` | The last `state` it published, or null if it never did or belongs to another user |
| `asks_me` | It waits for the caller's answer |
| `asked` | The caller waits for its answer |
| `ask_declined` | It said no to the caller less than 10 minutes ago |

- **Publishing.** Send `access.publish` after every `ready` and at each change. It replaces the whole earlier list, and is kept while the host is offline. IDs that are not active devices of the same user, and the sender's own, are dropped without an error. Publishing the same again changes nothing and costs little.
- A device that is signed out is not active, so publishing meanwhile drops it. **Publish again when a trusted device appears in the list**, or it will show `allows_me: false` after signing in again although the host still trusts it.
- **Asking.** A request also works while the host is offline and ends after 7 days. Asking again renews it. It ends when the host publishes a list with the device in it, declines, or when it is taken back.
- After a decline the same device cannot ask the same host for 10 minutes (`rate_limited`).
- `access.cancel` and `access.decline` answer `ok` also when nothing is waiting any more, because both sides may act at the same moment.
- `devices.changed` goes to both sides when a request is made, renewed, taken back or declined, and to the user's other devices when a published list or state changes. The device that published gets no push. Nothing is pushed when time runs out: ask for the list again after 10 minutes to see `ask_declined` end.

### Signing out

After `device.leave` the device is gone from all lists, `connect` to it gives `not_found`, and logging in on `/v1/ws` closes with 4001. It is not revoked: enrolling again with the same key and the same user brings it back, with its published list. Its waiting requests in both directions are removed. For another user the key stays `key_in_use`, so the app makes a new one.

The app that signs out also ends its sessions and lets nobody connect until it signs in again. That is its own decision: a 4001 or 4003 from the server does not make it stop sharing on the local network.

Hosts keep the key of a signed-out device in their trusted list. To take its access away, turn off its switch or revoke it. A revoked key never comes back: enrolling fails with `revoked`, and the app makes a new key.

## Tickets

Compact JWS with `alg: EdDSA` and `typ: rd-ticket+jwt`, signed by the control service. The relay holds only the public key, available as a JWK at `GET /v1/ticket-key`.

Claims: `sid`, `dev`, `role` (`host` or `viewer`), `aud` (relay ID), `iat`, `exp` (30 seconds after issue), `jti`. The viewer's ticket also has `acct`, the viewer's user ID, which the relay needs for its limits.

**Limits.** A relay can limit how many connections an account has at the same time, and its traffic in a UTC day, both directions together. Both sides are counted for the viewer's account. The relay answers `6` to a viewer over the limit, and closes a running connection when the day's traffic is used up. Direct connections are not counted.

The relay remembers each used `jti` until it expires. A ticket names one relay, so relays do not need shared storage.

## Joining the relay

1. Connect with TCP and `TCP_NODELAY`.
2. Send `RDR1`, a u16 little-endian ticket length (at most 2,048), then the ticket.
3. The relay replies with one byte: `0` for joined, or an error from the table below. It replies `0` only when both sides are present, then forwards bytes unchanged.
4. Start end-to-end TLS **after** the `0` byte, so waiting for the other side does not use up the handshake timeout. The relay waits at most 10 seconds.

Send nothing between the ticket and the reply. The relay drops connections that do.

If `relay.tls` is true, the app opens an ordinary TLS 1.3 connection first, checks the certificate for the host in `relay.address`, and does all of the above inside it. This hides the ticket and device IDs from the network and passes more firewalls on port 443. The apps' own TLS still runs inside, so screens and input are encrypted twice; measured cost is in `experiments/relay-outer-tls/`.

The relay closes without replying if a side sends something else than a ticket, takes over 5 seconds to send it, or opens connections too fast (more than 40 at once or 2 per second from one address).

## End-to-end security

- TLS 1.3 only. The **host is the TLS server**. Both sides present a self-signed certificate for their device key and check the other's key directly. No certificate authority is involved.
- The viewer checks that the host's key matches the device ID it chose. The host applies the trust rules above.
- No video is sent and no input is accepted before both checks pass.

### Pairing for personal trust (deprecated)

Replaced by [the switch on the host](#the-switch-on-the-host). Kept, together with `purpose: "pair"`, until the new app is released.

1. The host shows a pairing code, valid for 10 minutes and one successful use.
2. Both sides connect with the TLS-PSK setup the prototype has today.
3. Inside it they exchange public keys, store them and disconnect. This connection never carries video or input.
4. They connect again with TLS 1.3 as above.

**Through the relay:** when the two cannot reach each other, the viewer sends `connect` with `purpose: "pair"`. Both sides join the relay as usual, and run steps 2 and 3 above inside it. The host accepts only while it is showing a code, and otherwise rejects with `not_pairing`. It must send a `pair` session to pairing and never to screen sharing. Both devices must belong to the same user. The code still has to be read on the host, for example over SSH or by someone there.

### Approval by a trusted viewer (deprecated)

Replaced by `access.ask` and the switch on the host. `vouch.*` is kept until the new app is released. Note that `access.ask` needs someone at the host to answer, or control of it from a device it already trusts.

For adding a viewer when nobody is at the host. N is the new viewer, T a viewer the host trusts, H the host. All three belong to the same user and are online.

| Step | Message | Sent by | Then |
|---|---|---|---|
| 1 | `vouch.start` `host`, `commit` | N | All the user's other online devices get `vouch.requested` (`vouch`, `device`, `name`, `host`, `commit`) |
| 2 | `vouch.accept` `vouch`, `host_key`, `nonce` | T | N gets `vouch.accepted` (`approver`, `name`, `host_key`, `nonce`) |
| 3 | `vouch.reveal` `vouch`, `nonce` | N | T gets `vouch.revealed` (`key`, `nonce`) |
| 4 | `vouch.approve` `vouch`, `statement` | T | H gets `vouch.deliver` (`statement`) |
| 5 | `vouch.result` `vouch`, `error` or null | H | N and T get `vouch.finished` (`error`) |

N or T can send `vouch.cancel`. A request lasts 5 minutes. Nonces are 32 random bytes in base64url, new each time. IDs, nonces and results below are used as text, joined by zero bytes.

- `commit = base64url(SHA-256("rd-vouch-commit-v1", N's ID, N's nonce))`
- `code` = the first 8 bytes of `SHA-256("rd-vouch-code-v1", N's ID, T's ID, H's ID, N's nonce, T's nonce)` as a big-endian number, modulo 1,000,000, shown as 6 digits

What each app must check itself, because the backend could be hacked:

1. **T** shows only requests for a host in its own trusted list, and takes `host_key` from that list, never from the backend.
2. **N** checks that `host_key` hashes to the host it chose. It reveals its nonce once, for one `accept` only, and then shows the code.
3. **T** checks that `key` hashes to the `device` from step 1 and that the commitment matches. Then the user **types** the code from N's screen into T. T does not show its own code. One wrong code ends the request.
4. **T** signs `statement`: a compact JWS, `alg: ES256`, `typ: rd-vouch+jwt`, with `v: 1`, `iss` (T), `host`, `device` (N), `key` (N's SPKI), `name`, `jti`, `iat`, and `exp` at most 10 minutes later.
5. **H** checks that `iss` is in its own **personal** trusted list, the signature, the times, that `host` is itself and that `key` hashes to `device`. It then stores N, and T as `vouched by`.
6. **N** stores H's key only after the user confirms on N that T accepted the code.

The commitment means a hacked backend gets one guess in a million for each code the user types, instead of being able to search for a match. `src/vouch.ts` is the reference.

A viewer added this way can approve others too. When a stolen viewer is revoked, computers it approved may belong to the thief, so the app asks whether to remove those as well (`with_vouched`). The host then removes everything that device approved, directly or indirectly.

## Error codes

| Relay byte | Name | Meaning |
|---|---|---|
| 1 | `bad_ticket` | Malformed, wrong signature or wrong relay |
| 2 | `expired` | Ticket too old |
| 3 | `used` | Ticket already used |
| 4 | `peer_timeout` | The other side did not join in time |
| 5 | `busy` | Relay is full |
| 6 | `limit` | The viewer's account has too many relayed connections, or has used up its traffic for today |

Control channel: `not_found`, `offline`, `no_approver`, `busy`, `exists`, `too_many`, `bad_statement`, `rate_limited`, `bad_request`, `internal`. HTTP adds `unauthorized`, `revoked`, `key_in_use`, `too_many_devices`, `unknown_provider`, `bad_redirect_uri` and the sign-in errors above. For a host the user may not know about, the answer is always `not_found`. `rate_limited` means too many messages, or for `access.ask` that the host declined less than 10 minutes ago. `not_found` also covers devices that signed out.

## App requests

1. Device key and self-signed certificate, and TLS 1.3 with both sides checked by key.
2. Trust list, pinned organization root and highest `seq`, stored where ordinary programs of the same user cannot change them. This matters on computers that run coding agents.
3. Outgoing relay connection on the host. Please check whether Network.framework can act as the TLS server on a connection it dialed. If not, a local bridge can join the relay connection to the existing listener.
4. Sign-in and signing out, including without a screen; device list with the switch and requests; reconnecting.
5. Admin features: create an organization, save the recovery key, sign and renew statements.
6. Show on the host who is connected and through which kind of trust.
7. Check what works after a restart, with FileVault and at the login screen.

## Direct UDP (WebRTC)

When both computers can reach each other, the apps send the session over a direct WebRTC connection (libdatachannel) instead of the relay. Trust, statements, sign-in and tickets stay the same; only the transport changes.

**STUN.** The `connect` reply and the `session.offer` push carry `stun: string[]`, the `host:port` addresses from the `STUN` setting (empty if unset). Both sides use them to find their public address.

**Signaling.** The control channel forwards messages between the viewer and the host of a live session.

- Request: `{type: "session.signal", session, data}`, where `data` is a JSON object of at most 32 KiB (offer, answer or candidate). Reply: `ok`.
- The other side receives the push `{type: "session.signal", session, data}`, with `data` unchanged. The backend does not read it.
- Errors: `bad_request` (`data` is not an object, or is too big), `not_found` (the session is unknown or expired, or the sender is neither its viewer nor its host), `rate_limited`.
- Signaling does not extend the session's lifetime (60 seconds from `connect`), so the first signal must come quickly.

**When.** The viewer offers UDP only when `stun` is non-empty, and the host answers only then. With an empty list there is no UDP path: nothing is signaled, and the viewer joins the relay as soon as no direct TCP try is pending.

**Signal data.** The `data` of `session.signal` is one of these, and anything else ends the UDP path:

- `{"type": "offer" | "answer", "sdp": string}`: a session description. The viewer sends the offer, the host the answer.
- `{"candidate": string, "mid": string}`: one ICE candidate (`a=candidate:…`). Candidates trickle in both directions.

Only IPv4 is used. Each side binds to `0.0.0.0`, does not send IPv6 candidates, and drops IPv6 candidates it receives. A remote description must carry exactly one `a=fingerprint:` line, at any level, and it must be `sha-256`; otherwise it is refused and the UDP path ends. Once the path is open, further signals are ignored.

**Channels.** Both sides create the same two data channels, negotiated in advance (no in-band channel setup):

- `control`, stream ID 0, reliable and ordered. Its bytes are bridged to a TCP connection on `127.0.0.1`, and the usual TLS 1.3 session with the device-key check (see "End-to-end security") runs inside it, exactly as over the relay.
- `video`, stream ID 1, unordered, `maxRetransmits` 0. One message is one frame: its 24-byte header, then the frame.

**Fingerprint check.** The DTLS certificates are not trusted by themselves, and nothing is signed. After TLS is up inside `control`, each side sends `FINGERPRINT` (message 16, 64 bytes) over TLS: first its own SHA-256 DTLS fingerprint, then the other side's as it saw it in the accepted description. The receiver compares both halves with its own view (the sender's own fingerprint must be the remote one it saw, and the sender's view of it must be its own local one). The host sends first; the viewer answers only after its check passed. A mismatch ends the UDP session, and the viewer falls back to the relay. A peer that sends no `FINGERPRINT` within 1 second, such as an older version, keeps the session with all video on `control`.

**Routing video.** Once the check passed, keyframes with the `CONFIG` before them, and frames over 64 KiB, go on `control`; all other frames go on `video`. The viewer decodes in frame-ID order, treats a missing frame as a gap, and sends `KEY_REQUEST` over `control`. `ACK`s go over `control`; the host counts unacknowledged frames as lost after `max(200 ms, 3 × the smoothed capture-to-ACK time)`, at most 1 second.

**Order.** From one `connect` reply, direct TCP (when there is an address on this network) and UDP race. A UDP path that opens while a direct TCP try is still pending waits up to 0.3 seconds, and then the direct try is closed before the TLS session starts on it, so that the host does not get two sessions from one Mac. The relay is joined 3 seconds after the start if neither has connected, or once a login that is going on over UDP by then has failed, with the ticket from the same reply. The UDP path may still open until 10 seconds after that reply. If it does, the viewer moves the session to it once the relay session is connected: it starts a second TLS session from the same Mac over the UDP path, and the host ends the first one without a goodbye, as for any Mac that comes back. The viewer does this only while no key or button is down and nothing is being copied or asked for, and keeps what the user does meanwhile for the session that is left. The host closes a connection that has not logged in after 8 seconds, and then the session stays on the relay. A move that fails is not tried again in that window. A UDP session that breaks reconnects with a new `connect`, UDP first again. The host joins the relay at once; if that join fails before the UDP path opened, its `session.reject` waits until the UDP path fails or its 10-second wait ends.

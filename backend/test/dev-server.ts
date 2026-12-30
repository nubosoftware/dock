// For developing the apps: the real control service and relay on this computer, with a fake Google that signs
// everyone in as the same user. Nothing is saved. Loopback only; never expose it.
import { buildRelay } from "../src/relay.ts";
import { start } from "./helpers.ts";

const port = Number(process.env.PORT ?? 8090), relayPort = Number(process.env.RELAY_PORT ?? 7444);
// STUN servers, host:port separated by commas, as in production. None by default, which means no UDP path.
const stun = (process.env.STUN ?? "").split(",").map((a) => a.trim()).filter((a) => a !== "");
const s = await start({ relays: [{ id: "dev", address: `127.0.0.1:${relayPort}`, tls: false }], stun }, undefined, port);
s.idp.claims = { sub: "alice", email: "alice@example.com" };
const relay = buildRelay({ id: "dev", ticketKey: s.ticketPub, log: console.log });
relay.server.listen(relayPort, "127.0.0.1", () => console.log(`control ${s.url}, relay 127.0.0.1:${relayPort}, sign-in is fake (provider=google)`));

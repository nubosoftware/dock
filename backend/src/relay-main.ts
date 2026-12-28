import { createPublicKey, type KeyObject } from "node:crypto";
import { readFileSync } from "node:fs";
import { buildRelay } from "./relay.ts";

const env = process.env, need = (k: string) => { const v = env[k]; if (!v) throw new Error(`${k} is not set`); return v; };

/** Waits for the control service, because both may be starting together. */
async function ticketKey(url: string): Promise<KeyObject> {
  for (let i = 1; ; i++) {
    try {
      const r = await fetch(new URL("/v1/ticket-key", url), { signal: AbortSignal.timeout(5000) });
      if (!r.ok) throw new Error(`status ${r.status}`);
      const k = createPublicKey({ key: await r.json() as any, format: "jwk" });
      if (k.asymmetricKeyType !== "ed25519") throw new Error("not an Ed25519 key");
      return k;
    } catch (e) {
      if (i === 30) throw e;
      console.warn(`waiting for the control service: ${(e as Error).message}`);
      await new Promise((r) => setTimeout(r, 2000));
    }
  }
}

const id = need("RELAY_ID"), control = need("CONTROL_URL"), port = Number(env.RELAY_PORT ?? 7443), host = env.RELAY_HOST ?? "0.0.0.0";
if (!/^https:/.test(control)) console.warn("CONTROL_URL is not https: only do this on a private network, because the ticket key comes from there.");
const cert = env.RELAY_TLS_CERT ? { cert: readFileSync(env.RELAY_TLS_CERT), key: readFileSync(need("RELAY_TLS_KEY")) } : undefined;
const relay = buildRelay({ id, ticketKey: await ticketKey(control), ...(cert ? { tls: cert } : {}), maxSessions: Number(env.RELAY_MAX_SESSIONS ?? 500), log: console.log });
relay.server.listen(port, host, () => console.log(`relay ${id} listening on ${host}:${port}${cert ? " with TLS" : ""}`));
for (const s of ["SIGINT", "SIGTERM"] as const) process.once(s, () => void relay.close().then(() => process.exit(0)));

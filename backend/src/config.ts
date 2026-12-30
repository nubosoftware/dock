import { createPrivateKey, generateKeyPairSync, type KeyObject } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import type { IncomingMessage } from "node:http";
import { dirname } from "node:path";
import { google, microsoft, type ProviderConfig } from "./oidc.ts";

export type Relay = { id: string; address: string; tls: boolean };
export type Config = {
  publicUrl: string; // origin only, e.g. https://remote.example.com
  otherUrls?: string[]; // more addresses it answers under, such as an old name that apps still use
  dbPath: string;
  ticketKey: KeyObject; // Ed25519 private key
  providers: ProviderConfig[];
  relays: Relay[];
  stun: string[]; // host:port, told to both sides of a session for finding a direct path
  signup: "open" | string[]; // verified emails, or "issuer|subject"
  trustProxy: boolean;
};

/** The address that a request came to. Apps sign it, and a sign-in has to return to it, because its cookie is there. */
export function originOf(cfg: Config, req: IncomingMessage): string {
  const host = req.headers.host?.toLowerCase();
  return cfg.otherUrls?.find((u) => new URL(u).host === host) ?? cfg.publicUrl;
}

function ticketKey(path: string): KeyObject {
  if (!existsSync(path)) {
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    const { privateKey } = generateKeyPairSync("ed25519");
    writeFileSync(path, privateKey.export({ format: "pem", type: "pkcs8" }), { mode: 0o600, flag: "wx" });
  }
  const k = createPrivateKey(readFileSync(path));
  if (k.asymmetricKeyType !== "ed25519") throw new Error(`${path} is not an Ed25519 key`);
  return k;
}

export function fromEnv(env = process.env): Config {
  const need = (k: string) => { const v = env[k]; if (!v) throw new Error(`${k} is not set`); return v; };
  const origin = (k: string, v: string) => {
    const url = URL.parse(v);
    if (!url) throw new Error(`${k} must look like https://remote.example.com`);
    const local = ["localhost", "127.0.0.1"].includes(url.hostname);
    if (url.protocol !== "https:" && !(url.protocol === "http:" && local)) throw new Error(`${k} must be https, except on localhost`);
    if (url.href !== `${url.origin}/`) throw new Error(`${k} must have no path`);
    return url.origin;
  };
  const publicUrl = origin("PUBLIC_URL", need("PUBLIC_URL"));
  const providers: ProviderConfig[] = [];
  if (env.GOOGLE_CLIENT_ID) providers.push(google(env.GOOGLE_CLIENT_ID, need("GOOGLE_CLIENT_SECRET")));
  if (env.MICROSOFT_CLIENT_ID) providers.push(microsoft(env.MICROSOFT_CLIENT_ID, need("MICROSOFT_CLIENT_SECRET")));
  if (!providers.length) throw new Error("Set GOOGLE_CLIENT_ID or MICROSOFT_CLIENT_ID");
  const list = (v = "") => v.split(",").map((s) => s.trim()).filter(Boolean);
  const relays = list(env.RELAYS).map((r) => {
    const i = r.indexOf("=");
    const m = /^(tls:\/\/)?([^/\s]+:\d+)$/.exec(r.slice(i + 1));
    if (i < 1 || !m) throw new Error("RELAYS must look like id=host:port or id=tls://host:port, separated by commas");
    return { id: r.slice(0, i), address: m[2]!, tls: !!m[1] };
  });
  const stun = list(env.STUN);
  if (stun.some((a) => !/^[^/\s]+:\d+$/.test(a))) throw new Error("STUN must look like host:port, separated by commas");
  const data = env.DATA_DIR ?? "data";
  return {
    publicUrl, otherUrls: list(env.OTHER_URLS).map((u) => origin("OTHER_URLS", u)), dbPath: `${data}/backend.db`, ticketKey: ticketKey(env.TICKET_KEY_FILE ?? `${data}/ticket-key.pem`),
    providers, relays, stun, trustProxy: env.TRUST_PROXY === "1",
    signup: env.SIGNUP === "open" ? "open" : list(env.ALLOWED_USERS).map((s) => s.includes("|") ? s : s.toLowerCase()),
  };
}

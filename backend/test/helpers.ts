import { createHmac, generateKeyPairSync, randomBytes, sign, type KeyObject } from "node:crypto";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { exportJWK, SignJWT } from "jose";
import { WebSocket } from "ws";
import type { Config } from "../src/config.ts";
import { b64u, parseKey, sha256, signJws, token } from "../src/crypto.ts";
import { STATEMENT_TYP } from "../src/policy.ts";
import { build } from "../src/server.ts";

export const nowSec = () => Math.floor(Date.now() / 1000);
export type Key = { id: string; spki: string; priv: KeyObject };
export function newKey(): Key {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const spki = b64u(publicKey.export({ format: "der", type: "spki" }));
  return { id: parseKey(spki)!.id, spki, priv: privateKey };
}
export const sigOf = (k: Key, s: string) => b64u(sign("sha256", Buffer.from(s), { key: k.priv, dsaEncoding: "ieee-p1363" }));

/** Signs a statement. `iss` defaults to root when the signer is the organization's own key. */
export function st(org: Key, signer: Key, fields: object, over: object = {}) {
  const iat = nowSec();
  return signJws(STATEMENT_TYP, { v: 1, org: org.id, jti: token(16), iss: signer === org ? "root" : signer.id, iat, exp: iat + 86400, ...fields, ...over }, signer.priv);
}
export const adminSt = (org: Key, a: Key, over = {}) => st(org, org, { type: "admin", device: a.id, key: a.spki }, over);
export const revSt = (org: Key, signer: Key, seq: number, devices: string[], jtis: string[] = [], over = {}) =>
  st(org, signer, { type: "revocations", seq, devices, jtis }, { exp: undefined, ...over });
export const jtiOf = (jws: string) => JSON.parse(Buffer.from(jws.split(".")[1]!, "base64url").toString()).jti as string;

/** What the apps do with an invite secret, which the backend never sees. */
export const inviteLookup = (secret: string) => b64u(createHmac("sha256", Buffer.from(secret, "base64url")).update("rd-invite-id-v1").digest());
export const inviteProof = (secret: string, org: string, role: string, device: string) =>
  b64u(createHmac("sha256", Buffer.from(secret, "base64url")).update(`rd-invite-proof-v1\0${org}\0${role}\0${device}`).digest());
export const inviteSecret = () => b64u(randomBytes(32));

export type Claims = Record<string, unknown>;
export async function fakeProvider() {
  const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const jwk = { ...await exportJWK(publicKey), kid: "k1", alg: "RS256" };
  const codes = new Map<string, { nonce: string; challenge: string; claims: Claims }>();
  const p = { url: "", issuer: "", claims: { sub: "alice" } as Claims, seenVerifier: true, server: null as unknown as Server };
  p.server = createServer(async (req, res) => {
    const u = new URL(req.url!, p.url);
    const out = (b: unknown) => res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(b));
    if (u.pathname === "/.well-known/openid-configuration") return out({ issuer: p.issuer, authorization_endpoint: `${p.url}/auth`, token_endpoint: `${p.url}/token`, jwks_uri: `${p.url}/keys` });
    if (u.pathname === "/keys") return out({ keys: [jwk] });
    if (u.pathname === "/auth") {
      const code = token();
      codes.set(code, { nonce: u.searchParams.get("nonce")!, challenge: u.searchParams.get("code_challenge")!, claims: p.claims });
      return res.writeHead(302, { location: `${u.searchParams.get("redirect_uri")}?code=${code}&state=${u.searchParams.get("state")}` }).end();
    }
    let body = ""; for await (const c of req) body += c;
    const f = new URLSearchParams(body), c = codes.get(f.get("code")!);
    if (!c || b64u(sha256(f.get("code_verifier")!)) !== c.challenge || f.get("client_secret") !== "secret") return res.writeHead(400).end();
    const id_token = await new SignJWT({ nonce: c.nonce, iss: p.url, aud: "client", ...c.claims }).setProtectedHeader({ alg: "RS256", kid: "k1" }).setIssuedAt().setExpirationTime("5m").sign(privateKey);
    out({ id_token });
  });
  await new Promise<void>((r) => p.server.listen(0, "127.0.0.1", r));
  p.url = p.issuer = `http://127.0.0.1:${(p.server.address() as AddressInfo).port}`;
  return p;
}

export async function start(over: Partial<Config> = {}, now?: () => number, port = 0) {
  const idp = await fakeProvider();
  const ticket = generateKeyPairSync("ed25519");
  const cfg: Config = {
    publicUrl: "", dbPath: ":memory:", ticketKey: ticket.privateKey, signup: "open", trustProxy: true, relays: [{ id: "r1", address: "relay.test:443", tls: true }], stun: [],
    providers: [{ name: "google", label: "Google", discovery: `${idp.url}/.well-known/openid-configuration`, scope: "openid email", clientId: "client", clientSecret: "secret" }], ...over,
  };
  const app = build(cfg, now);
  await new Promise<void>((r) => app.server.listen(port, "127.0.0.1", r));
  cfg.publicUrl = `http://127.0.0.1:${(app.server.address() as AddressInfo).port}`;
  const clients: Client[] = [];
  let ip = 0;
  const s = {
    cfg, app, idp, url: cfg.publicUrl, ticketPub: ticket.publicKey,
    /** Each call comes from a new address, so tests do not meet the rate limit by accident. */
    fetch: (path: string, init: RequestInit = {}) => fetch(path.startsWith("http") ? path : cfg.publicUrl + path, { redirect: "manual", ...init, headers: { "x-forwarded-for": `10.0.0.${ip++}`, ...init.headers } }),
    post: (path: string, body: unknown) => s.fetch(path, { method: "POST", body: JSON.stringify(body) }),
    form: (path: string, body: Record<string, string>, cookie = "") => s.fetch(path, { method: "POST", body: new URLSearchParams(body), headers: { cookie } }),
    /** Follows a redirect to the provider and back. Returns the callback's response. */
    async signIn(res: Response, sub: string, claims: Claims = {}, cookie?: string) {
      idp.claims = { sub, ...claims };
      const c = cookie ?? res.headers.get("set-cookie")!.split(";")[0]!;
      const back = await fetch(res.headers.get("location")!, { redirect: "manual" });
      return { cookie: c, callback: back.headers.get("location")!, res: await s.fetch(back.headers.get("location")!, { headers: { cookie: c } }) };
    },
    startUrl: (challenge: string, redirect = "http://127.0.0.1:5000/cb") => `/v1/auth/start?${new URLSearchParams({ provider: "google", code_challenge: challenge, redirect_uri: redirect, state: "appstate-0123456789" })}`,
    async code(sub: string, verifier: string) {
      const { res } = await s.signIn(await s.fetch(s.startUrl(b64u(sha256(verifier)))), sub);
      return new URL(res.headers.get("location")!).searchParams.get("code")!;
    },
    enrollBody: (key: Key, code: string, verifier: string, over: object = {}) => ({ code, code_verifier: verifier, public_key: key.spki, name: "Mac", platform: "macos", can_host: true, sig: sigOf(key, `rd-enroll-v1\0${cfg.publicUrl}\0${code}`), ...over }),
    async enroll(sub: string, over: object = {}) {
      const key = newKey(), v = token(), r = await s.post("/v1/devices", s.enrollBody(key, await s.code(sub, v), v, over));
      if (r.status !== 200) throw new Error(`enroll: ${r.status} ${await r.text()}`);
      return { key, user: (await r.json() as any).user as string };
    },
    async connect(key: Key) { const c = new Client(s.url, key); clients.push(c); await c.wait("ready"); return c; },
    async device(sub: string, over: object = {}) { const d = await s.enroll(sub, over); return Object.assign(await s.connect(d.key), { user: d.user }); },
    async stop() { for (const c of clients) c.ws.terminate(); await app.close(); idp.server.closeAllConnections(); idp.server.close(); },
  };
  return s;
}
export type Srv = Awaited<ReturnType<typeof start>>;

export class Client {
  ws: WebSocket; key: Key; inbox: any[] = []; closed: number | null = null;
  private wake = new Set<() => void>(); private n = 0;
  constructor(url: string, key: Key, origin = url) {
    this.key = key;
    this.ws = new WebSocket(`${url.replace("http", "ws")}/v1/ws`, { headers: { "x-forwarded-for": token(8) } });
    this.ws.on("error", () => {});
    this.ws.on("close", (c) => { this.closed = c; for (const w of this.wake) w(); });
    this.ws.on("message", (d) => {
      const m = JSON.parse(String(d));
      if (m.type === "challenge") return this.ws.send(JSON.stringify({ type: "auth", device: key.id, sig: sigOf(key, `rd-ws-auth-v1\0${origin}\0${m.nonce}`) }));
      this.inbox.push(m); for (const w of this.wake) w();
    });
  }
  /** Takes the first message that matches, waiting up to 3 seconds. */
  async take(f: (m: any) => boolean, what: string): Promise<any> {
    const end = Date.now() + 3000;
    for (;;) {
      const i = this.inbox.findIndex(f);
      if (i >= 0) return this.inbox.splice(i, 1)[0];
      if (this.closed !== null || Date.now() > end) throw new Error(`no ${what} (closed: ${this.closed}); have ${JSON.stringify(this.inbox).slice(0, 300)}`);
      await new Promise<void>((r) => { const w = () => { clearTimeout(t); this.wake.delete(w); r(); }; const t = setTimeout(w, 3050); this.wake.add(w); });
    }
  }
  wait(type: string) { return this.take((m) => m.type === type, type); }
  async closeCode(): Promise<number> { if (this.closed === null) await new Promise((r) => this.ws.once("close", r)); return this.closed!; }
  async ask(type: string, body: object = {}): Promise<any> {
    const id = ++this.n;
    this.ws.send(JSON.stringify({ id, type, ...body }));
    return this.take((m) => m.id === id, `reply to ${type}`);
  }
  async ok(type: string, body: object = {}) { const r = await this.ask(type, body); if (r.type !== "ok") throw new Error(`${type}: ${r.error} ${r.detail ?? ""}`); return r; }
}

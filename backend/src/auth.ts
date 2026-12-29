// Sign-in in the browser, sign-in without a screen, and device enrollment.
import type { IncomingMessage, ServerResponse } from "node:http";
import { randomInt } from "node:crypto";
import { b64u, isToken, parseKey, sha256, token, verifyEs256 } from "./crypto.ts";
import type { Config } from "./config.ts";
import type { Db } from "./db.ts";
import { Expiring, RateLimit } from "./limits.ts";
import { Provider, type Identity } from "./oidc.ts";

export class HttpError extends Error {
  status: number;
  constructor(status: number, code: string) { super(code); this.status = status; }
}
type Pending = { browser: string; provider: Provider; nonce: string; verifier: string } &
  ({ kind: "app"; challenge: string; redirect: string; appState: string } | { kind: "device"; deviceCode: string });
type DeviceFlow = { userCode: string; challenge: string; name: string; user: string | null; denied: boolean; lastPoll: number };

const LETTERS = "BCDFGHJKLMNPQRSTVWXZ"; // RFC 8628 suggests no vowels, so codes do not spell words
const cleanName = (v: unknown) => {
  const s = typeof v === "string" ? v.replace(/[\p{C}]/gu, "").trim() : "";
  if (!s || s.length > 64) throw new HttpError(400, "bad_request");
  return s;
};
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
export const json = (res: ServerResponse, status: number, body: unknown) =>
  void res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" }).end(JSON.stringify(body));
export const page = (res: ServerResponse, status: number, title: string, body: string) =>
  void res.writeHead(status, {
    "content-type": "text/html; charset=utf-8", "cache-control": "no-store", "referrer-policy": "no-referrer", "x-content-type-options": "nosniff",
    "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
  }).end(`<!doctype html><html lang="en"><meta name="viewport" content="width=device-width"><title>${esc(title)}</title>
<style>:root{color-scheme:light dark}body{font:17px/1.5 system-ui;max-width:26rem;margin:15vh auto;padding:0 1rem}button,input{font:inherit;padding:.5rem .8rem;margin:.25rem .25rem .25rem 0}code{word-break:break-all}</style>
<h1>${esc(title)}</h1>${body}</html>`);

async function readBody(req: IncomingMessage): Promise<string> {
  const chunks: Buffer[] = []; let n = 0;
  for await (const c of req) { n += c.length; if (n > 16384) throw new HttpError(413, "bad_request"); chunks.push(c); }
  return Buffer.concat(chunks).toString();
}
async function readJson(req: IncomingMessage): Promise<Record<string, unknown>> {
  try { const v = JSON.parse(await readBody(req)); if (v && typeof v === "object" && !Array.isArray(v)) return v; } catch (e) { if (e instanceof HttpError) throw e; }
  throw new HttpError(400, "bad_request");
}

export class Auth {
  private cfg: Config;
  private db: Db;
  private providers: Map<string, Provider>;
  private pending = new Expiring<Pending>(600);
  private codes = new Expiring<{ user: string; challenge: string }>(60);
  private devices = new Expiring<DeviceFlow>(600);
  private userCodes = new Expiring<string>(600);
  private confirms = new Expiring<{ browser: string; deviceCode: string; user: string }>(300);
  private limit = new RateLimit(30, 0.5);
  private onEnroll: (user: string) => void;

  constructor(cfg: Config, db: Db, onEnroll: (user: string) => void) {
    this.cfg = cfg; this.db = db; this.onEnroll = onEnroll;
    this.providers = new Map(cfg.providers.map((p) => [p.name, new Provider(p)]));
  }

  /** Returns false if the path is not one of ours. */
  async handle(req: IncomingMessage, res: ServerResponse, url: URL, ip: string): Promise<boolean> {
    const route = `${req.method} ${url.pathname}`;
    const h = ({
      "GET /v1/auth/start": () => this.start(req, res, url.searchParams),
      "GET /v1/auth/callback": () => this.callback(req, res, url.searchParams),
      "POST /v1/auth/device": () => this.deviceStart(req, res),
      "POST /v1/auth/device/token": () => this.devicePoll(req, res),
      "GET /device": () => this.devicePage(res, url.searchParams.get("code") ?? ""),
      "POST /device": () => this.deviceEnter(req, res),
      "POST /device/confirm": () => this.deviceConfirm(req, res),
      "POST /v1/devices": () => this.enroll(req, res),
    } as Record<string, () => unknown>)[route];
    if (!h) return false;
    // A waiting device polls every 5 seconds for up to 10 minutes, so polling has its own pacing instead.
    if (route !== "POST /v1/auth/device/token" && !this.limit.allow(ip)) throw new HttpError(429, "rate_limited");
    await h();
    return true;
  }

  private get cookieName() { return this.cfg.publicUrl.startsWith("https:") ? "__Host-rd" : "rd"; }
  /** Ties a sign-in to the browser that started it. */
  private browser(req: IncomingMessage): string | null {
    const v = (req.headers.cookie ?? "").split(/;\s*/).find((c) => c.startsWith(`${this.cookieName}=`))?.slice(this.cookieName.length + 1);
    return isToken(v, 43, 43) ? v : null;
  }
  private get callbackUrl() { return `${this.cfg.publicUrl}/v1/auth/callback`; }

  private async begin(req: IncomingMessage, res: ServerResponse, providerName: string | null,
    kind: { kind: "app"; challenge: string; redirect: string; appState: string } | { kind: "device"; deviceCode: string }) {
    const provider = this.providers.get(providerName ?? "");
    if (!provider) throw new HttpError(400, "unknown_provider");
    const browser = this.browser(req) ?? token(), state = token(), nonce = token(), verifier = token();
    const to = await provider.authUrl(this.callbackUrl, state, nonce, verifier);
    if (!this.pending.set(state, { ...kind, browser, provider, nonce, verifier })) throw new HttpError(503, "busy");
    const secure = this.cookieName === "rd" ? "" : "; Secure";
    res.writeHead(303, { location: to, "cache-control": "no-store", "set-cookie": `${this.cookieName}=${browser}; Path=/; HttpOnly; SameSite=Lax; Max-Age=600${secure}` }).end();
  }

  private async start(req: IncomingMessage, res: ServerResponse, q: URLSearchParams) {
    const challenge = q.get("code_challenge"), redirect = q.get("redirect_uri") ?? "", appState = q.get("state");
    if (!isToken(challenge, 43, 43) || !isToken(appState)) throw new HttpError(400, "bad_request");
    // Only this computer may receive the code.
    if (!/^http:\/\/(127\.0\.0\.1|\[::1\]):\d{1,5}\/[A-Za-z0-9/_-]*$/.test(redirect) || !URL.canParse(redirect)) throw new HttpError(400, "bad_redirect_uri");
    await this.begin(req, res, q.get("provider"), { kind: "app", challenge, redirect, appState });
  }

  private async callback(req: IncomingMessage, res: ServerResponse, q: URLSearchParams) {
    const state = q.get("state") ?? "", p = this.pending.get(state);
    if (!p || p.browser !== this.browser(req)) return page(res, 400, "Sign-in expired", "<p>Go back to the app and try again.</p>");
    this.pending.delete(state);
    const code = q.get("code");
    if (!code) return page(res, 400, "Sign-in cancelled", "<p>Go back to the app to try again.</p>");
    let who: Identity;
    try { who = await p.provider.exchange(code, this.callbackUrl, p.nonce, p.verifier); }
    catch (e) { console.error("sign-in failed:", (e as Error).message); return page(res, 502, "Sign-in failed", "<p>Go back to the app and try again.</p>"); }
    const now = Math.floor(Date.now() / 1000);
    let user = this.db.findUser(who.issuer, who.subject);
    if (!user) {
      const id = `${who.issuer}|${who.subject}`, s = this.cfg.signup;
      if (s !== "open" && !s.includes(id) && !(who.verifiedEmail && s.includes(who.verifiedEmail)))
        return page(res, 403, "No access to this server", `<p>Ask whoever runs it to add this ID to <code>ALLOWED_USERS</code>:</p><p><code>${esc(id)}</code></p>`);
      user = this.db.createUser(who.issuer, who.subject, now);
      this.db.audit(now, "user.created", { user });
    }
    this.db.audit(now, "user.signed_in", { user });
    if (p.kind === "app") {
      const u = new URL(p.redirect);
      u.searchParams.set("code", this.issue(user, p.challenge));
      u.searchParams.set("state", p.appState);
      return void res.writeHead(303, { location: u.href, "cache-control": "no-store", "referrer-policy": "no-referrer" }).end();
    }
    const d = this.devices.get(p.deviceCode);
    if (!d) return page(res, 400, "Code expired", "<p>Start again on the computer you are adding.</p>");
    const confirm = token();
    if (!this.confirms.set(confirm, { browser: p.browser, deviceCode: p.deviceCode, user })) throw new HttpError(503, "busy");
    page(res, 200, "Add this computer?", `<p>It calls itself <b>${esc(d.name)}</b> and shows the code <b>${d.userCode}</b>.</p>
<p>Continue only if you started this yourself, on that computer. It will see your list of computers.</p>
<form method="post" action="/device/confirm"><input type="hidden" name="confirm" value="${confirm}"><button name="answer" value="yes">Add computer</button><button name="answer" value="no">Cancel</button></form>`);
  }

  private issue(user: string, challenge: string): string {
    const code = token();
    if (!this.codes.set(code, { user, challenge })) throw new HttpError(503, "busy");
    return code;
  }

  private async deviceStart(req: IncomingMessage, res: ServerResponse) {
    const b = await readJson(req), name = cleanName(b.name);
    if (!isToken(b.code_challenge, 43, 43)) throw new HttpError(400, "bad_request");
    const raw = Array.from({ length: 8 }, () => LETTERS[randomInt(LETTERS.length)]).join("");
    const userCode = `${raw.slice(0, 4)}-${raw.slice(4)}`, deviceCode = token();
    if (this.userCodes.get(raw) || !this.devices.set(deviceCode, { userCode, challenge: b.code_challenge, name, user: null, denied: false, lastPoll: -Infinity })
      || !this.userCodes.set(raw, deviceCode)) throw new HttpError(503, "busy");
    json(res, 200, { device_code: deviceCode, user_code: userCode, verification_uri: `${this.cfg.publicUrl}/device`, expires_in: 600, interval: 5 });
  }

  private async devicePoll(req: IncomingMessage, res: ServerResponse) {
    const b = await readJson(req), code = typeof b.device_code === "string" ? b.device_code : "", d = this.devices.get(code);
    if (!d) throw new HttpError(400, "expired_token");
    if (d.denied) { this.devices.delete(code); throw new HttpError(400, "access_denied"); }
    if (d.user) { this.devices.delete(code); return json(res, 200, { code: this.issue(d.user, d.challenge) }); }
    const t = performance.now(), early = t - d.lastPoll < 4000;
    d.lastPoll = t;
    throw new HttpError(400, early ? "slow_down" : "authorization_pending");
  }

  private devicePage(res: ServerResponse, code: string, status = 200, note = "") {
    page(res, status, "Add a computer", `${note}<form method="post" action="/device"><p><label>Code shown on the computer<br><input name="user_code" value="${esc(code.slice(0, 16))}" autocomplete="off" autocapitalize="characters" required></label></p>
${[...this.providers.values()].map((p) => `<button name="provider" value="${esc(p.cfg.name)}">Continue with ${esc(p.cfg.label)}</button>`).join("")}</form>`);
  }
  private async deviceEnter(req: IncomingMessage, res: ServerResponse) {
    const f = new URLSearchParams(await readBody(req));
    const deviceCode = this.userCodes.get((f.get("user_code") ?? "").toUpperCase().replace(/[^A-Z]/g, ""));
    if (!deviceCode || !this.devices.get(deviceCode)) return this.devicePage(res, "", 400, "<p>That code is wrong or has expired.</p>");
    await this.begin(req, res, f.get("provider"), { kind: "device", deviceCode });
  }
  private async deviceConfirm(req: IncomingMessage, res: ServerResponse) {
    const f = new URLSearchParams(await readBody(req)), c = this.confirms.take(f.get("confirm") ?? "");
    const d = c && c.browser === this.browser(req) ? this.devices.get(c.deviceCode) : undefined;
    if (!c || !d || d.user || d.denied) return page(res, 400, "Code expired", "<p>Start again on the computer you are adding.</p>");
    this.userCodes.delete(d.userCode.replace("-", ""));
    if (f.get("answer") !== "yes") { d.denied = true; return page(res, 200, "Cancelled", "<p>The computer was not added.</p>"); }
    d.user = c.user;
    page(res, 200, "Computer added", "<p>You can close this page.</p>");
  }

  private async enroll(req: IncomingMessage, res: ServerResponse) {
    const b = await readJson(req), name = cleanName(b.name), key = parseKey(b.public_key);
    if (!key || !["macos", "windows"].includes(b.platform as string) || typeof b.can_host !== "boolean" || typeof b.code !== "string" || typeof b.code_verifier !== "string") throw new HttpError(400, "bad_request");
    const c = this.codes.take(b.code);
    if (!c || b64u(sha256(b.code_verifier)) !== c.challenge) throw new HttpError(401, "unauthorized");
    if (!verifyEs256(key.key, `rd-enroll-v1\0${this.cfg.publicUrl}\0${b.code}`, b.sig)) throw new HttpError(401, "unauthorized");
    const now = Math.floor(Date.now() / 1000), old = this.db.device(key.id);
    if (old?.revoked) throw new HttpError(403, "revoked");
    if (old && old.user_id !== c.user) throw new HttpError(409, "key_in_use");
    if ((!old || old.left_at) && this.db.devicesOf(c.user).length >= 100) throw new HttpError(403, "too_many_devices");
    this.db.run(`INSERT INTO devices (id,user_id,public_key,name,platform,can_host,created,last_seen) VALUES (?,?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET name=excluded.name, platform=excluded.platform, can_host=excluded.can_host, left_at=NULL`,
      key.id, c.user, key.spki, name, b.platform as string, b.can_host ? 1 : 0, now, now);
    this.db.audit(now, "device.enrolled", { user: c.user, device: key.id });
    this.onEnroll(c.user);
    json(res, 200, { device: key.id, user: c.user });
  }
}

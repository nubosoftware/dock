// Organization trust. The backend uses this to refuse access early; a host must apply the same rules itself.
import type { KeyObject } from "node:crypto";
import { isToken, parseKey, verifyEs256 } from "./crypto.ts";

export const STATEMENT_TYP = "rd-statement+jwt";
const DAY = 86400, SKEW = 300;
const MAX_LIFE: Record<string, number> = { admin: 366 * DAY, member_device: 90 * DAY, grant: 90 * DAY };

type Base = { jws: string; jti: string; iss: string; iat: number; exp: number };
export type Statement = Base & (
  | { type: "admin"; device: string; key: string }
  | { type: "member_device"; user: string; device: string }
  | { type: "grant"; user: string; host: string }
  | { type: "revocations"; seq: number; jtis: string[]; devices: string[] });
type Of<T extends Statement["type"]> = Extract<Statement, { type: T }>;

const ids = (v: unknown): v is string[] => Array.isArray(v) && v.every((x) => isToken(x));

/** Checks form only. The signature is checked in Policy.add, which knows the keys. */
function decode(jws: unknown, org: string, now: number): Statement | string {
  if (typeof jws !== "string" || jws.length > 60000) return "malformed";
  const p = jws.split(".");
  if (p.length !== 3) return "malformed";
  let head: any, s: any;
  try {
    head = JSON.parse(Buffer.from(p[0]!, "base64url").toString());
    s = JSON.parse(Buffer.from(p[1]!, "base64url").toString());
  } catch { return "malformed"; }
  if (head?.alg !== "ES256" || head.typ !== STATEMENT_TYP || "crit" in head) return "wrong algorithm or type";
  if (s?.v !== 1 || s.org !== org || !isToken(s.jti) || !Number.isSafeInteger(s.iat)) return "bad common fields";
  if (s.iss !== "root" && !isToken(s.iss, 43, 43)) return "bad issuer";
  if (s.iat > now + SKEW) return "issued in the future";
  const base = { jws, jti: s.jti, iss: s.iss, iat: s.iat };
  if (s.type === "revocations") {
    if (!Number.isSafeInteger(s.seq) || s.seq < 1 || !ids(s.jtis) || !ids(s.devices) || "exp" in s) return "bad revocations";
    return { ...base, exp: Infinity, type: s.type, seq: s.seq, jtis: s.jtis, devices: s.devices };
  }
  const max = Object.hasOwn(MAX_LIFE, s.type) ? MAX_LIFE[s.type]! : 0;
  if (!max) return "unknown type";
  if (!Number.isSafeInteger(s.exp) || s.exp <= s.iat || s.exp - s.iat > max) return "bad lifetime";
  const b = { ...base, exp: s.exp as number };
  if (s.type === "admin") {
    if (parseKey(s.key)?.id !== s.device) return "admin key does not match device";
    return { ...b, type: "admin", device: s.device, key: s.key };
  }
  if (!isToken(s.user)) return "bad user";
  if (s.type === "member_device") return isToken(s.device, 43, 43) ? { ...b, type: s.type, user: s.user, device: s.device } : "bad device";
  return isToken(s.host, 43, 43) ? { ...b, type: "grant", user: s.user, host: s.host } : "bad host";
}

export class Policy {
  readonly org: string;
  private root: KeyObject;
  private admins: Of<"admin">[] = [];
  private members: Of<"member_device">[] = [];
  private grants: Of<"grant">[] = [];
  private revocations: Of<"revocations"> | null = null;
  private revokedJti = new Set<string>();
  private revokedDevice = new Set<string>();
  private jtis = new Set<string>();

  constructor(rootKey: string) {
    const k = parseKey(rootKey);
    if (!k) throw new Error("bad root key");
    this.org = k.id; // the organization ID is the hash of its root key
    this.root = k.key;
  }

  /**
   * Loads stored statements. Revocations come last: a since-revoked admin's older statements were valid when
   * stored, and are refused on use instead. Throws if a statement no longer verifies.
   */
  static load(rootKey: string, list: { type: string; jws: string }[], now: number): Policy {
    const p = new Policy(rootKey), order = ["admin", "member_device", "grant", "revocations"];
    for (const s of [...list].sort((a, b) => order.indexOf(a.type) - order.indexOf(b.type))) {
      const r = p.add(s.jws, now);
      if (typeof r === "string") throw new Error(`stored statement rejected: ${r}`);
    }
    return p;
  }

  clone(): Policy {
    const p: Policy = Object.create(Policy.prototype);
    return Object.assign(p, this, { admins: [...this.admins], members: [...this.members], grants: [...this.grants], jtis: new Set(this.jtis) });
  }

  /** Adds one statement after checking its signature. Returns the reason if it is refused. */
  add(jws: unknown, now: number): Statement | string {
    const s = decode(jws, this.org, now);
    if (typeof s === "string") return s;
    if (this.jtis.has(s.jti)) return "duplicate jti";
    const signed = (key: KeyObject) => { const i = s.jws.lastIndexOf("."); return verifyEs256(key, s.jws.slice(0, i), s.jws.slice(i + 1)); };
    if (s.iss === "root") {
      if (s.type !== "admin" && s.type !== "revocations") return "root may not sign this";
      if (!signed(this.root)) return "bad signature";
    } else {
      if (s.type === "admin") return "only root may sign this";
      if (this.revokedDevice.has(s.iss)) return "signer revoked";
      // The signer must have been an admin when signing. Whether it still is, is checked on use.
      const a = this.admins.find((a) => a.device === s.iss && !this.revokedJti.has(a.jti) && a.iat <= s.iat + SKEW && s.iat < a.exp);
      if (!a) return "signer is not an admin";
      if (!signed(parseKey(a.key)!.key)) return "bad signature";
    }
    if (s.type === "revocations") {
      const old = this.revocations;
      if (old) {
        if (s.seq <= old.seq) return "seq must go up";
        const d = new Set(s.devices), j = new Set(s.jtis);
        if (old.devices.some((x) => !d.has(x))) return "drops a revoked device";
        const live = new Set([...this.admins, ...this.members, ...this.grants].filter((x) => x.exp > now).map((x) => x.jti));
        if (old.jtis.some((x) => live.has(x) && !j.has(x))) return "drops a revoked statement";
      }
      this.revocations = s;
      this.revokedJti = new Set(s.jtis);
      this.revokedDevice = new Set(s.devices);
    } else if (s.type === "admin") this.admins.push(s);
    else if (s.type === "member_device") this.members.push(s);
    else this.grants.push(s);
    this.jtis.add(s.jti);
    return s;
  }

  private adminOf(device: string, now: number) {
    if (this.revokedDevice.has(device)) return undefined;
    return this.admins.find((a) => a.device === device && a.exp > now && !this.revokedJti.has(a.jti));
  }
  isAdmin(device: string, now: number): boolean { return !!this.adminOf(device, now); }

  private live(s: Statement, now: number): boolean {
    return s.exp > now && !this.revokedJti.has(s.jti) && !!this.adminOf(s.iss, now);
  }

  /** The statements that let this viewer control this host, or null. The host repeats this check. */
  chain(viewer: string, host: string, now: number): string[] | null {
    if (this.revokedDevice.has(viewer) || this.revokedDevice.has(host)) return null;
    for (const m of this.members) {
      if (m.device !== viewer || !this.live(m, now)) continue;
      const g = this.grants.find((g) => g.host === host && g.user === m.user && this.live(g, now));
      if (g) return [...new Set([this.adminOf(m.iss, now)!.jws, this.adminOf(g.iss, now)!.jws, ...this.revocationList(), m.jws, g.jws])];
    }
    return null;
  }

  hostsFor(viewer: string, now: number): string[] {
    const users = new Set(this.members.filter((m) => m.device === viewer && this.live(m, now)).map((m) => m.user));
    const hosts = new Set(this.grants.filter((g) => users.has(g.user) && this.live(g, now)).map((g) => g.host));
    return this.revokedDevice.has(viewer) ? [] : [...hosts].filter((h) => !this.revokedDevice.has(h));
  }

  viewersOf(host: string, now: number): string[] {
    const users = new Set(this.grants.filter((g) => g.host === host && this.live(g, now)).map((g) => g.user));
    return [...new Set(this.members.filter((m) => users.has(m.user) && this.live(m, now)).map((m) => m.device))];
  }

  /** The newest revocation list, preceded by what is needed to verify its signer. */
  revocationList(): string[] {
    const r = this.revocations;
    if (!r) return [];
    const a = this.admins.find((a) => a.device === r.iss && a.iat <= r.iat + SKEW && r.iat < a.exp);
    return a ? [a.jws, r.jws] : [r.jws];
  }
}

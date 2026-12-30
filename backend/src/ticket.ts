import { verify, type KeyObject } from "node:crypto";
import { isToken } from "./crypto.ts";

export type Ticket = { sid: string; dev: string; role: "host" | "viewer"; jti: string; exp: number; acct?: string };
const SKEW = 5; // the control service and the relay may run on different machines

/** Checks a ticket's signature, relay and time. Single use is up to the caller. */
export function checkTicket(jws: string, key: KeyObject, relayId: string, now: number): Ticket | "bad_ticket" | "expired" {
  const p = jws.split(".");
  if (p.length !== 3) return "bad_ticket";
  try {
    const head = JSON.parse(Buffer.from(p[0]!, "base64url").toString());
    if (head?.alg !== "EdDSA" || head.typ !== "rd-ticket+jwt" || "crit" in head) return "bad_ticket";
    if (!verify(null, Buffer.from(`${p[0]}.${p[1]}`), key, Buffer.from(p[2]!, "base64url"))) return "bad_ticket";
    const t = JSON.parse(Buffer.from(p[1]!, "base64url").toString());
    if (t.aud !== relayId || !isToken(t.sid) || !isToken(t.jti) || !isToken(t.dev) || (t.role !== "host" && t.role !== "viewer") || (t.acct !== undefined && !isToken(t.acct))) return "bad_ticket";
    if (!Number.isSafeInteger(t.iat) || !Number.isSafeInteger(t.exp) || t.iat > now + SKEW || t.exp - t.iat > 120) return "bad_ticket";
    return t.exp <= now - SKEW ? "expired" : { sid: t.sid, dev: t.dev, role: t.role, jti: t.jti, exp: t.exp + SKEW, ...(t.acct ? { acct: t.acct } : {}) };
  } catch { return "bad_ticket"; }
}

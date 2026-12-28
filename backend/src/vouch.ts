// Approving a new viewer from one the host already trusts. The backend only passes messages along;
// these are the calculations the apps make, and the check the backend makes early.
import { b64u, isToken, parseKey, sha256, verifyEs256 } from "./crypto.ts";

export const VOUCH_TYP = "rd-vouch+jwt", VOUCH_LIFE = 600;

/** The new viewer sends this first, so it cannot pick its nonce after seeing the other one. */
export const vouchCommit = (newDevice: string, nonce: string) => b64u(sha256(`rd-vouch-commit-v1\0${newDevice}\0${nonce}`));

/** Six digits that only agree when both computers mean the same three devices. */
export function vouchCode(newDevice: string, approver: string, host: string, newNonce: string, approverNonce: string): string {
  const h = sha256(["rd-vouch-code-v1", newDevice, approver, host, newNonce, approverNonce].join("\0"));
  return String(h.readBigUInt64BE(0) % 1_000_000n).padStart(6, "0");
}

export type Vouch = { iss: string; host: string; device: string; key: string; name: string; jti: string };
/** The host must also check that it trusts `iss` itself, and that `host` is its own ID. */
export function checkVouch(jws: unknown, approverKey: string, now: number): Vouch | null {
  const signer = parseKey(approverKey);
  if (!signer || typeof jws !== "string" || jws.length > 4096) return null;
  const p = jws.split(".");
  if (p.length !== 3) return null;
  try {
    const head = JSON.parse(Buffer.from(p[0]!, "base64url").toString()), v = JSON.parse(Buffer.from(p[1]!, "base64url").toString());
    if (head?.alg !== "ES256" || head.typ !== VOUCH_TYP || "crit" in head || !verifyEs256(signer.key, `${p[0]}.${p[1]}`, p[2])) return null;
    if (v?.v !== 1 || v.iss !== signer.id || !isToken(v.jti) || !isToken(v.host, 43, 43) || typeof v.name !== "string" || parseKey(v.key)?.id !== v.device) return null;
    if (!Number.isSafeInteger(v.iat) || !Number.isSafeInteger(v.exp) || v.iat > now + 300 || v.exp <= now || v.exp - v.iat > VOUCH_LIFE) return null;
    return { iss: v.iss, host: v.host, device: v.device, key: v.key, name: v.name, jti: v.jti };
  } catch { return null; }
}

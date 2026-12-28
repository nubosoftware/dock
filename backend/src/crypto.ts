import { createHash, createPublicKey, randomBytes, sign, verify, type KeyObject } from "node:crypto";

export const b64u = (b: Uint8Array) => Buffer.from(b).toString("base64url");
export const token = (bytes = 32) => b64u(randomBytes(bytes));
export const sha256 = (data: string | Uint8Array) => createHash("sha256").update(data).digest();
export const isToken = (v: unknown, min = 16, max = 128): v is string =>
  typeof v === "string" && v.length >= min && v.length <= max && /^[A-Za-z0-9_-]+$/.test(v);

/** Reads a base64url SPKI P-256 key. Only the canonical encoding is accepted, so one key has one ID. */
export function parseKey(spki: unknown): { id: string; key: KeyObject; spki: string } | null {
  if (!isToken(spki, 80, 200)) return null;
  try {
    const der = Buffer.from(spki, "base64url");
    const key = createPublicKey({ key: der, format: "der", type: "spki" });
    if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") return null;
    if (!key.export({ format: "der", type: "spki" }).equals(der) || b64u(der) !== spki) return null;
    return { id: b64u(sha256(der)), key, spki };
  } catch { return null; }
}

/** ES256: ECDSA P-256 with SHA-256, signature as raw r||s (64 bytes). */
export function verifyEs256(key: KeyObject, data: string, sig: unknown): boolean {
  if (typeof sig !== "string" || !/^[A-Za-z0-9_-]{86}$/.test(sig)) return false;
  return verify("sha256", Buffer.from(data), { key, dsaEncoding: "ieee-p1363" }, Buffer.from(sig, "base64url"));
}

const part = (v: unknown) => b64u(Buffer.from(JSON.stringify(v)));

/** Compact JWS. Ed25519 for tickets, ES256 for statements (the server only signs statements in tests). */
export function signJws(typ: string, payload: object, key: KeyObject): string {
  const ed = key.asymmetricKeyType === "ed25519";
  const input = `${part({ alg: ed ? "EdDSA" : "ES256", typ })}.${part(payload)}`;
  const sig = ed ? sign(null, Buffer.from(input), key)
    : sign("sha256", Buffer.from(input), { key, dsaEncoding: "ieee-p1363" });
  return `${input}.${b64u(sig)}`;
}

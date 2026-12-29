import { createRemoteJWKSet, jwtVerify, type JWTVerifyGetKey } from "jose";
import { b64u, sha256 } from "./crypto.ts";

export type ProviderConfig = { name: string; label: string; discovery: string; scope: string; clientId: string; clientSecret: string };
export type Identity = { issuer: string; subject: string; verifiedEmail: string | null; /** Only to show to the user. */ email: string | null };
type Meta = { issuer: string; authorization_endpoint: string; token_endpoint: string; keys: JWTVerifyGetKey };

/** An address that is safe to show, or null. */
const shown = (v: unknown) => typeof v === "string" && v.length <= 254 && /^[^@]+@[^@]+$/.test(v) && !/[\p{C}\s]/u.test(v) ? v : null;

export const google = (clientId: string, clientSecret: string): ProviderConfig =>
  ({ name: "google", label: "Google", discovery: "https://accounts.google.com/.well-known/openid-configuration", scope: "openid email", clientId, clientSecret });
// A work account can have no email. `profile` adds the name it signs in with.
export const microsoft = (clientId: string, clientSecret: string): ProviderConfig =>
  ({ name: "microsoft", label: "Microsoft", discovery: "https://login.microsoftonline.com/common/v2.0/.well-known/openid-configuration", scope: "openid email profile", clientId, clientSecret });

export class Provider {
  readonly cfg: ProviderConfig;
  private meta: Promise<Meta> | null = null;
  constructor(cfg: ProviderConfig) { this.cfg = cfg; }

  private load(): Promise<Meta> {
    this.meta ??= (async () => {
      const r = await fetch(this.cfg.discovery, { signal: AbortSignal.timeout(8000) });
      if (!r.ok) throw new Error(`discovery failed: ${r.status}`);
      const d = await r.json() as any;
      return { issuer: d.issuer, authorization_endpoint: d.authorization_endpoint, token_endpoint: d.token_endpoint, keys: createRemoteJWKSet(new URL(d.jwks_uri)) };
    })().catch((e) => { this.meta = null; throw e; });
    return this.meta;
  }

  async authUrl(redirectUri: string, state: string, nonce: string, verifier: string): Promise<string> {
    const u = new URL((await this.load()).authorization_endpoint);
    for (const [k, v] of Object.entries({
      client_id: this.cfg.clientId, response_type: "code", scope: this.cfg.scope, redirect_uri: redirectUri,
      state, nonce, code_challenge: b64u(sha256(verifier)), code_challenge_method: "S256", prompt: "select_account",
    })) u.searchParams.set(k, v);
    return u.href;
  }

  async exchange(code: string, redirectUri: string, nonce: string, verifier: string): Promise<Identity> {
    const m = await this.load();
    const r = await fetch(m.token_endpoint, {
      method: "POST", signal: AbortSignal.timeout(8000),
      body: new URLSearchParams({ grant_type: "authorization_code", code, redirect_uri: redirectUri, client_id: this.cfg.clientId, client_secret: this.cfg.clientSecret, code_verifier: verifier }),
    });
    if (!r.ok) throw new Error(`token request failed: ${r.status}`);
    const { id_token } = await r.json() as { id_token: string };
    const { payload: p } = await jwtVerify(id_token, m.keys, { audience: this.cfg.clientId, algorithms: ["RS256"], requiredClaims: ["iss", "sub", "exp", "iat"], clockTolerance: 60 });
    // Microsoft's shared endpoint publishes its issuer as a template holding the tenant ID.
    const issuer = m.issuer.includes("{tenantid}")
      ? /^[0-9a-f-]{36}$/.test(String(p.tid)) ? m.issuer.replace("{tenantid}", String(p.tid)) : null : m.issuer;
    if (!issuer || p.iss !== issuer) throw new Error("unexpected issuer");
    if (p.nonce !== nonce) throw new Error("wrong nonce");
    // Microsoft lets a tenant put any address in `email`, so only an explicit "verified" claim counts.
    const verified = p.email_verified === true || p.xms_edov === true;
    return { issuer, subject: p.sub!, verifiedEmail: verified && typeof p.email === "string" ? p.email.toLowerCase() : null, email: shown(p.email) ?? shown(p.preferred_username) };
  }
}

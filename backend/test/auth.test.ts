import assert from "node:assert/strict";
import { createPublicKey, generateKeyPairSync } from "node:crypto";
import { mkdtempSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import test, { after, before } from "node:test";
import { fromEnv } from "../src/config.ts";
import { b64u, parseKey, sha256, token } from "../src/crypto.ts";
import { google, microsoft } from "../src/oidc.ts";
import { Client, newKey, sigOf, start, type Srv } from "./helpers.ts";

let s: Srv;
before(async () => { s = await start(); });
after(() => s.stop());
const err = async (r: Response, status: number, code: string) => { assert.equal(r.status, status); assert.equal((await r.json() as any).error, code); };

test("sign in and enroll; same identity is the same user", async () => {
  const a = await s.enroll("alice"), b = await s.enroll("alice"), c = await s.enroll("carol");
  assert.equal(a.user, b.user); assert.notEqual(a.user, c.user);
});

test("same email at another issuer or subject is another user", async () => {
  const v = token(), codeFor = async (sub: string) => {
    const { res } = await s.signIn(await s.fetch(s.startUrl(b64u(sha256(v)))), sub, { email: "x@example.com", email_verified: true });
    return new URL(res.headers.get("location")!).searchParams.get("code")!;
  };
  const users = [];
  for (const sub of ["m1", "m2"]) users.push((await (await s.post("/v1/devices", s.enrollBody(newKey(), await codeFor(sub), v))).json() as any).user);
  assert.notEqual(users[0], users[1]);
});

test("enrolling tells the app the email to show, and the server keeps no copy", async () => {
  const enrollAs = async (sub: string, claims: object) => {
    const v = token(), { res } = await s.signIn(await s.fetch(s.startUrl(b64u(sha256(v)))), sub, claims as any);
    return await (await s.post("/v1/devices", s.enrollBody(newKey(), new URL(res.headers.get("location")!).searchParams.get("code")!, v))).json() as any;
  };
  assert.equal((await enrollAs("e1", { email: "Eve@Example.com", email_verified: true })).email, "Eve@Example.com");
  assert.equal((await enrollAs("e2", { email: "work@example.com" })).email, "work@example.com"); // Microsoft does not say that it is verified
  assert.equal((await enrollAs("e3", {})).email, null);
  assert.equal((await enrollAs("e5", { preferred_username: "me@example.com" })).email, "me@example.com"); // a Microsoft work account without an email
  assert.equal((await enrollAs("e6", { email: "mail@example.com", preferred_username: "me@example.com" })).email, "mail@example.com");
  assert.equal((await enrollAs("e7", { preferred_username: "+1 555 0100" })).email, null);
  for (const bad of [7, "no address", `${"x".repeat(250)}@example.com`, "a\u202eb@example.com", "a\nb@example.com"]) assert.equal((await enrollAs("e4", { email: bad })).email, null);
  const tables = s.app.db.all<{ name: string }>("SELECT name FROM sqlite_master WHERE type='table'");
  for (const t of tables) assert.doesNotMatch(JSON.stringify(s.app.db.all(`SELECT * FROM ${t.name}`)), /example\.com/i);
});

test("Microsoft is asked for the sign-in name too, and it never counts as a verified email", async () => {
  assert.equal(microsoft("a", "b").scope, "openid email profile"); assert.equal(google("a", "b").scope, "openid email");
  const t = await start({ signup: ["boss@example.com"] });
  try { assert.equal((await t.signIn(await t.fetch(t.startUrl(token())), "z", { preferred_username: "boss@example.com" })).res.status, 403); } finally { await t.stop(); }
});

test("only loopback may receive the code", async () => {
  for (const u of ["https://evil.test/", "http://127.0.0.1.evil.test:80/", "http://127.0.0.1:80@evil.test/", "http://localhost:5000/", "http://127.0.0.1:99999/", "http://127.0.0.1:5000/?x=1"])
    await err(await s.fetch(s.startUrl(token(), u)), 400, "bad_redirect_uri");
});

test("the callback works once and only in the browser that started", async () => {
  const r = await s.fetch(s.startUrl(token()));
  const other = await s.signIn(r, "alice", {}, `rd=${token()}`);
  assert.equal(other.res.status, 400);
  const c = r.headers.get("set-cookie")!; assert.match(c, /HttpOnly; SameSite=Lax/);
  const good = await s.fetch(other.callback, { headers: { cookie: c.split(";")[0]! } });
  assert.equal(good.status, 303);
  assert.equal(new URL(good.headers.get("location")!).searchParams.get("state"), "appstate-0123456789");
  assert.equal((await s.fetch(other.callback, { headers: { cookie: c.split(";")[0]! } })).status, 400);
});

test("ID tokens with a wrong issuer, audience or nonce are refused", async () => {
  const quiet = console.error; console.error = () => {};
  try {
    for (const bad of [{ iss: "https://evil.test" }, { aud: "other" }, { nonce: "x" }])
      assert.equal((await s.signIn(await s.fetch(s.startUrl(token())), "alice", bad)).res.status, 502);
  } finally { console.error = quiet; }
});

test("enrollment needs the code once, its verifier, and the device key", async () => {
  const v = token(), k = newKey();
  await err(await s.post("/v1/devices", s.enrollBody(k, await s.code("alice", v), token())), 401, "unauthorized");
  let code = await s.code("alice", v);
  await err(await s.post("/v1/devices", s.enrollBody(k, code, v, { sig: sigOf(newKey(), `rd-enroll-v1\0${s.url}\0${code}`) })), 401, "unauthorized");
  await err(await s.post("/v1/devices", s.enrollBody(k, code, v)), 401, "unauthorized"); // used up
  code = await s.code("alice", v);
  assert.equal((await s.post("/v1/devices", s.enrollBody(k, code, v))).status, 200);
  await err(await s.post("/v1/devices", s.enrollBody(k, code, v)), 401, "unauthorized");
  code = await s.code("mallory", v);
  await err(await s.post("/v1/devices", s.enrollBody(k, code, v)), 409, "key_in_use");
  await err(await s.post("/v1/devices", s.enrollBody(k, code, v, { platform: "linux" })), 400, "bad_request");
});

test("only canonical P-256 keys are accepted", () => {
  const spki = (k: any) => b64u(k.export({ format: "der", type: "spki" }));
  assert.ok(parseKey(newKey().spki));
  assert.equal(parseKey(spki(generateKeyPairSync("ec", { namedCurve: "secp256k1" }).publicKey)), null);
  assert.equal(parseKey(spki(generateKeyPairSync("ed25519").publicKey)), null);
  assert.equal(parseKey(newKey().spki + "AAAA"), null);
  // The same point in compressed form would give one key two IDs.
  const der = Buffer.from(newKey().spki, "base64url"), point = der.subarray(-65);
  const small = Buffer.concat([Buffer.from([0x30, 0x39]), der.subarray(2, 23), Buffer.from([0x03, 0x22, 0x00, 2 + (point[64]! & 1)]), point.subarray(1, 33)]);
  assert.ok(createPublicKey({ key: small, format: "der", type: "spki" }));
  assert.equal(parseKey(b64u(small)), null);
});

test("sign-in without a screen", async () => {
  const v = token(), begin = async () => await (await s.post("/v1/auth/device", { name: "<b>mini", code_challenge: b64u(sha256(v)) })).json() as any;
  const poll = (d: any) => s.post("/v1/auth/device/token", { device_code: d.device_code });
  const confirmPage = async (d: any) => {
    const r = await s.signIn(await s.form("/device", { user_code: d.user_code.toLowerCase(), provider: "google" }), "alice"), html = await r.res.text();
    assert.equal(r.res.status, 200); assert.ok(html.includes(d.user_code)); assert.ok(!html.includes("<b>mini"));
    return { cookie: r.cookie, confirm: /name="confirm" value="([^"]+)"/.exec(html)![1]! };
  };
  let d = await begin();
  await err(await poll(d), 400, "authorization_pending");
  await err(await poll(d), 400, "slow_down");
  let c = await confirmPage(d);
  await err(await poll(d), 400, "slow_down"); // signing in is not enough without confirming
  assert.equal((await s.form("/device/confirm", { confirm: c.confirm, answer: "yes" }, `rd=${token()}`)).status, 400); // other browser
  c = await confirmPage(d);
  assert.equal((await s.form("/device/confirm", { confirm: c.confirm, answer: "yes" }, c.cookie)).status, 200);
  const { code } = await (await poll(d)).json() as any;
  assert.equal((await s.post("/v1/devices", s.enrollBody(newKey(), code, v))).status, 200);
  await err(await poll(d), 400, "expired_token");
  d = await begin(); c = await confirmPage(d);
  await s.form("/device/confirm", { confirm: c.confirm, answer: "no" }, c.cookie);
  await err(await poll(d), 400, "access_denied");
  assert.equal((await s.form("/device", { user_code: "BBBB-BBBB", provider: "google" })).status, 400);
});

test("bad requests, unknown paths, size and rate limits", async () => {
  await err(await s.fetch("/nope"), 404, "not_found");
  await err(await s.fetch("/v1/devices", { method: "POST", body: "[" }), 400, "bad_request");
  await err(await s.fetch("/v1/devices", { method: "POST", body: "x".repeat(20000) }), 413, "bad_request");
  const from = { headers: { "x-forwarded-for": "9.9.9.9" } };
  let last!: Response;
  for (let i = 0; i < 40; i++) last = await s.fetch("/device", from);
  await err(last, 429, "rate_limited");
  assert.equal((await s.fetch("/healthz")).status, 200);
  assert.equal((await (await s.fetch("/v1/ticket-key")).json() as any).d, undefined); // public part only
});

test("a closed server admits only listed identities", async () => {
  const c = await start({ signup: ["ok@example.com"] });
  try {
    const go = async (sub: string, claims: object) => (await c.signIn(await c.fetch(c.startUrl(token())), sub, claims as any)).res;
    const no = await go("x", { email: "no@example.com", email_verified: true });
    assert.equal(no.status, 403); assert.ok((await no.text()).includes(`${c.idp.url}|x`));
    assert.equal((await go("y", { email: "ok@example.com" })).status, 403); // unverified email
    assert.equal((await go("z", { email: "OK@example.com", email_verified: true })).status, 303);
    (c.cfg.signup as string[]).push(`${c.idp.url}|x`);
    assert.equal((await go("x", {})).status, 303);
  } finally { await c.stop(); }
});

test("Microsoft's issuer is matched per tenant", async () => {
  const m = await start(); const tid = "11111111-2222-3333-4444-555555555555", quiet = console.error;
  m.idp.issuer = "https://login.test/{tenantid}/v2.0"; console.error = () => {};
  try {
    const go = async (claims: object) => (await m.signIn(await m.fetch(m.startUrl(token())), "x", claims as any)).res.status;
    assert.equal(await go({ tid, iss: `https://login.test/${tid}/v2.0` }), 303);
    assert.equal(await go({ tid, iss: "https://login.test/other/v2.0" }), 502);
    assert.equal(await go({ tid: "../x", iss: "https://login.test/../x/v2.0" }), 502);
  } finally { console.error = quiet; await m.stop(); }
});

test("configuration", () => {
  const dir = mkdtempSync(`${tmpdir()}/rd-test-`), env = { DATA_DIR: `${dir}/d`, PUBLIC_URL: "https://r.example.com", GOOGLE_CLIENT_ID: "a", GOOGLE_CLIENT_SECRET: "b", RELAYS: "eu=tls://relay.example.com:443, b=10.0.0.1:7443", ALLOWED_USERS: "A@x.com, https://i|S" };
  try {
    const c = fromEnv(env);
    assert.deepEqual(c.relays, [{ id: "eu", address: "relay.example.com:443", tls: true }, { id: "b", address: "10.0.0.1:7443", tls: false }]);
    assert.deepEqual(c.stun, []);
    assert.deepEqual(fromEnv({ ...env, STUN: "stun.example.com:3478, 10.0.0.1:3478" }).stun, ["stun.example.com:3478", "10.0.0.1:3478"]);
    assert.throws(() => fromEnv({ ...env, STUN: "x" }));
    assert.deepEqual(c.signup, ["a@x.com", "https://i|S"]);
    assert.equal(statSync(`${dir}/d/ticket-key.pem`).mode & 0o777, 0o600);
    assert.ok(fromEnv(env).ticketKey.equals(c.ticketKey));
    assert.deepEqual(c.otherUrls, []);
    assert.deepEqual(fromEnv({ ...env, OTHER_URLS: "https://Old.example.com:9743, https://b.example.com/" }).otherUrls, ["https://old.example.com:9743", "https://b.example.com"]);
    for (const bad of [{ OTHER_URLS: "old.example.com" }, { OTHER_URLS: "http://old.example.com" }, { OTHER_URLS: "https://old.example.com/x" }, { PUBLIC_URL: "http://r.example.com" }, { PUBLIC_URL: "https://r.example.com/x" }, { GOOGLE_CLIENT_SECRET: "" }, { GOOGLE_CLIENT_ID: "" }, { RELAYS: "x" }, { RELAYS: "a=http://h:1" }]) assert.throws(() => fromEnv({ ...env, ...bad }));
  } finally { rmSync(dir, { recursive: true }); }
});

test("a second address works like the first, and neither accepts the other's signatures", async () => {
  const t = await start({ otherUrls: [] }), other = t.url.replace("127.0.0.1", "localhost");
  t.cfg.otherUrls!.push(other);
  try {
    const enroll = async (at: string, signed: string) => {
      const key = newKey(), v = token(), first = await t.fetch(at + t.startUrl(b64u(sha256(v))));
      const { res, callback } = await t.signIn(first, "two");
      assert.ok(callback.startsWith(`${at}/v1/auth/callback?`), callback); // back to where the cookie is
      const c = new URL(res.headers.get("location")!).searchParams.get("code")!;
      return { key, r: await t.post(`${at}/v1/devices`, t.enrollBody(key, c, v, { sig: sigOf(key, `rd-enroll-v1\0${signed}\0${c}`) })) };
    };
    const a = await enroll(t.url, t.url), b = await enroll(other, other);
    assert.deepEqual([a.r.status, b.r.status], [200, 200]);
    assert.equal((await a.r.json() as any).user, (await b.r.json() as any).user);
    assert.equal((await enroll(other, t.url)).r.status, 401);
    for (const [at, signed, fine] of [[t.url, t.url, true], [other, other, true], [other, t.url, false], [t.url, other, false], [other, "https://evil.example.com", false]] as const) {
      const c = new Client(at, b.key, signed);
      if (fine) await c.wait("ready"); else assert.equal(await c.closeCode(), 4001);
      c.ws.terminate();
    }
    const d = await (await t.post(`${other}/v1/auth/device`, { name: "mini", code_challenge: b64u(sha256(token())) })).json() as any;
    assert.equal(d.verification_uri, `${other}/device`);
  } finally { await t.stop(); }
});

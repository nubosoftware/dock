import assert from "node:assert/strict";
import test from "node:test";
import { signJws, token } from "../src/crypto.ts";
import { Policy } from "../src/policy.ts";
import { adminSt, jtiOf, newKey, nowSec, revSt, st } from "./helpers.ts";

const now = nowSec(), org = newKey(), admin = newKey(), viewer = newKey(), host = newKey(), U = token(16);
const member = (s = admin, over = {}) => st(org, s, { type: "member_device", user: U, device: viewer.id }, over);
const grant = (s = admin, over = {}) => st(org, s, { type: "grant", user: U, host: host.id }, over);
const add = (p: Policy, ...l: string[]) => { for (const j of l) { const r = p.add(j, now); assert.equal(typeof r, "object", String(r)); } return p; };
const good = () => add(new Policy(org.spki), adminSt(org, admin), member(), grant());

test("a complete chain gives access, and the chain alone is enough for a host to verify", () => {
  const p = add(good(), revSt(org, admin, 1, [newKey().id]));
  const chain = p.chain(viewer.id, host.id, now)!;
  assert.ok(chain);
  const atHost = new Policy(org.spki);
  add(atHost, ...chain);
  assert.ok(atHost.chain(viewer.id, host.id, now));
  assert.deepEqual(p.hostsFor(viewer.id, now), [host.id]);
  assert.deepEqual(p.viewersOf(host.id, now), [viewer.id]);
});

test("many users to many devices", () => {
  const p = add(new Policy(org.spki), adminSt(org, admin));
  const users = ["a", "b"].map((n) => ({ u: n.repeat(16), d: newKey().id })), hosts = [newKey().id, newKey().id];
  for (const { u, d } of users) add(p, st(org, admin, { type: "member_device", user: u, device: d }), ...hosts.map((h) => st(org, admin, { type: "grant", user: u, host: h })));
  for (const { d } of users) for (const h of hosts) assert.ok(p.chain(d, h, now));
  assert.equal(p.chain(users[0]!.d, host.id, now), null);
});

test("each missing piece denies access", () => {
  for (const l of [[member()], [grant()]]) assert.equal(add(new Policy(org.spki), adminSt(org, admin), ...l).chain(viewer.id, host.id, now), null);
  assert.equal(good().chain(newKey().id, host.id, now), null);
  assert.equal(good().chain(viewer.id, newKey().id, now), null);
});

test("forged or malformed statements are refused", () => {
  const evil = newKey(), other = newKey();
  const refuse = (jws: unknown, why: RegExp) => { const r = good().add(jws, now); assert.equal(typeof r, "string", "was accepted"); assert.match(r as string, why); };
  refuse(grant(evil), /not an admin/);
  refuse(st(org, evil, { type: "grant", user: U, host: host.id }, { iss: admin.id }), /bad signature/);
  refuse(st(org, evil, { type: "admin", device: evil.id, key: evil.spki }, { iss: "root" }), /bad signature/);
  refuse(st(org, admin, { type: "admin", device: evil.id, key: evil.spki }), /only root/);
  refuse(st(org, org, { type: "grant", user: U, host: host.id }), /root may not/);
  refuse(st(org, org, { type: "admin", device: admin.id, key: evil.spki }), /does not match/);
  refuse(grant(admin, { org: other.id }), /common fields/);
  refuse(grant(admin, { exp: now + 91 * 86400 }), /lifetime/);
  refuse(grant(admin, { exp: undefined }), /lifetime/);
  refuse(grant(admin, { iat: now + 1000, exp: now + 2000 }), /future/);
  refuse(grant(admin, { type: "constructor" }), /unknown type/);
  refuse(grant(admin, { v: 2 }), /common fields/);
  refuse(revSt(org, admin, 1, [], [], { exp: now + 100 }), /bad revocations/);
  refuse(signJws("JWT", { v: 1 }, admin.priv), /algorithm or type/);
  const [, body, sig] = grant().split(".");
  refuse(`${Buffer.from('{"alg":"none","typ":"rd-statement+jwt"}').toString("base64url")}.${body}.`, /algorithm/);
  refuse(`${body}.${sig}`, /malformed/); refuse(null, /malformed/);
  const [h, b, s] = grant().split(".") as [string, string, string];
  const changed = { ...JSON.parse(Buffer.from(b, "base64url").toString()), host: other.id };
  refuse(`${h}.${Buffer.from(JSON.stringify(changed)).toString("base64url")}.${s}`, /bad signature/);
});

test("expiry of any link ends access", () => {
  assert.ok(good().chain(viewer.id, host.id, now));
  assert.equal(good().chain(viewer.id, host.id, now + 86500), null);
  const p = add(new Policy(org.spki), adminSt(org, admin, { exp: now + 10 }), member(), grant());
  assert.equal(p.chain(viewer.id, host.id, now + 11), null);
});

test("revoking a grant, viewer, host or admin ends access", () => {
  const g = grant(), build = () => add(new Policy(org.spki), adminSt(org, admin), member(), g);
  for (const r of [revSt(org, org, 1, [], [jtiOf(g)]), ...[viewer, host, admin].map((d) => revSt(org, org, 1, [d.id]))]) {
    const p = add(build(), r);
    assert.equal(p.chain(viewer.id, host.id, now), null);
    assert.deepEqual(p.hostsFor(viewer.id, now), []);
  }
});

test("revocations cannot be rolled back, and a revoked admin cannot sign", () => {
  const a2 = newKey(), p = add(good(), adminSt(org, a2), revSt(org, a2, 5, [admin.id]));
  assert.match(p.add(revSt(org, a2, 5, [admin.id]), now) as string, /seq/);
  assert.match(p.add(revSt(org, a2, 6, []), now) as string, /drops/);
  assert.match(p.add(revSt(org, admin, 6, [admin.id, a2.id]), now) as string, /signer revoked/);
  assert.match(p.add(grant(), now) as string, /signer revoked/);
  add(p, revSt(org, a2, 6, [admin.id, viewer.id]));
});

test("a clone does not change the original", () => {
  const p = good(), c = p.clone();
  add(c, revSt(org, admin, 1, [viewer.id]));
  assert.equal(c.chain(viewer.id, host.id, now), null);
  assert.ok(p.chain(viewer.id, host.id, now));
});

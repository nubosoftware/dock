import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import test, { after, before } from "node:test";
import { jwtVerify } from "jose";
import { WebSocket } from "ws";
import { signJws, token } from "../src/crypto.ts";
import { VOUCH_TYP, vouchCode, vouchCommit } from "../src/vouch.ts";
import { adminSt, Client, inviteLookup, inviteProof, inviteSecret, jtiOf, newKey, nowSec, revSt, st, start, type Key, type Srv } from "./helpers.ts";

let s: Srv, skew = 0;
before(async () => { s = await start({}, () => nowSec() + skew); });
after(() => s.stop());
const refused = async (p: Promise<any>, code: string, detail?: RegExp) => { const r = await p; assert.equal(r.error, code, JSON.stringify(r)); if (detail) assert.match(r.detail, detail); };

test("own devices: list, presence, connect and tickets", async () => {
  const mac = await s.device("own"), mini = await s.device("own", { name: "mini" });
  await mac.wait("devices.changed");
  const l = (await mac.ok("devices.list")).devices;
  assert.deepEqual(l.map((d: any) => [d.name, d.online, d.own]), [["Mac", true, true], ["mini", true, true]]);
  const v = await mac.ok("connect", { host: mini.key.id }), h = await mini.wait("session.offer");
  assert.equal(v.session, h.session); assert.equal(v.peer_key, mini.key.spki); assert.equal(h.peer_key, mac.key.spki);
  assert.deepEqual(h.organizations, []);
  const seen = new Set();
  for (const [o, dev, role] of [[v, mac, "viewer"], [h, mini, "host"]] as const) {
    const { payload: p } = await jwtVerify(o.relay.ticket, s.ticketPub, { audience: "r1", typ: "rd-ticket+jwt", algorithms: ["EdDSA"] });
    assert.deepEqual([p.sid, p.dev, p.role, p.exp! - p.iat!], [v.session, dev.key.id, role, 30]);
    seen.add(p.jti);
  }
  assert.equal(seen.size, 2);
  await mini.ok("session.reject", { session: h.session, error: "not_trusted" });
  assert.equal((await mac.wait("session.rejected")).error, "not_trusted");
  await refused(mac.ask("connect", { host: mac.key.id }), "bad_request");
  mac.inbox = []; // drop the changes from enrolling and coming online
  mini.ws.close(); await mac.wait("devices.changed");
  await refused(mac.ask("connect", { host: mini.key.id }), "offline");
});

test("session.signal reaches the other side unchanged, both ways", async () => {
  const mac = await s.device("sig"), mini = await s.device("sig", { name: "mini" });
  const v = await mac.ok("connect", { host: mini.key.id }), h = await mini.wait("session.offer");
  const offer = { sdp: "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n", type: "offer" }, answer = { sdp: "v=0\r\na=x\r\n", type: "answer" };
  await mac.ok("session.signal", { session: v.session, data: offer });
  const got = await mini.wait("session.signal");
  assert.deepEqual([got.session, got.data], [h.session, offer]);
  await mini.ok("session.signal", { session: h.session, data: answer });
  const back = await mac.wait("session.signal");
  assert.deepEqual([back.session, back.data], [v.session, answer]);
});

test("session.signal is refused for strangers, unknown sessions and big or odd data", async () => {
  const mac = await s.device("sig2"), mini = await s.device("sig2", { name: "mini" }), eve = await s.device("sig2x");
  const v = await mac.ok("connect", { host: mini.key.id });
  await refused(eve.ask("session.signal", { session: v.session, data: { a: 1 } }), "not_found");
  await refused(mac.ask("session.signal", { session: token(16), data: { a: 1 } }), "not_found");
  await refused(mac.ask("session.signal", { data: { a: 1 } }), "not_found");
  for (const data of ["x", null, [1], 5, undefined, { pad: "x".repeat(33 * 1024) }]) await refused(mac.ask("session.signal", { session: v.session, data }), "bad_request");
  await mac.ok("session.signal", { session: v.session, data: { pad: "x".repeat(30 * 1024) } });
});

test("connect tells both sides the STUN servers", async () => {
  const t = await start({ stun: ["stun.example:3478"] });
  try {
    const a = await t.device("stun"), b = await t.device("stun", { name: "mini" });
    const v = await a.ok("connect", { host: b.key.id }), h = await b.wait("session.offer");
    assert.deepEqual(v.stun, ["stun.example:3478"]);
    assert.deepEqual(h.stun, ["stun.example:3478"]);
  } finally { await t.stop(); }
});

test("a stranger learns nothing", async () => {
  const mac = await s.device("own2"), eve = await s.device("eve");
  await refused(eve.ask("connect", { host: mac.key.id }), "not_found");
  await refused(eve.ask("connect", { host: newKey().id }), "not_found");
  await refused(eve.ask("device.revoke", { device: mac.key.id }), "not_found");
  await refused(eve.ask("session.reject", { session: "x", error: "x" }), "not_found");
  assert.equal((await eve.ok("devices.list")).devices.length, 1);
  await refused(eve.ask("nonsense"), "bad_request");
});

test("a device that cannot host is not offered", async () => {
  const a = await s.device("own3"), b = await s.device("own3", { can_host: false });
  await refused(a.ask("connect", { host: b.key.id }), "not_found");
});

test("authentication: wrong key, wrong server, replacement, timeout, junk", async () => {
  const { key } = await s.enroll("auth");
  assert.equal(await new Client(s.url, { ...newKey(), id: key.id }).closeCode(), 4001);
  assert.equal(await new Client(s.url, newKey()).closeCode(), 4001);
  assert.equal(await new Client(s.url, key, "https://evil.test").closeCode(), 4001); // signed for another server
  const a = await s.connect(key), b = await s.connect(key);
  assert.equal(await a.closeCode(), 4000);
  await b.ok("devices.list");
  b.ws.send("[]"); assert.equal(await b.closeCode(), 4002);
  s.app.channel.authTimeoutMs = 50;
  const silent = new WebSocket(`${s.url.replace("http", "ws")}/v1/ws`);
  assert.equal(await new Promise((r) => silent.on("close", r)), 4001);
  s.app.channel.authTimeoutMs = 10_000;
  const big = await s.connect(key); big.ws.send("x".repeat(70_000)); assert.equal(await big.closeCode(), 1009);
});

test("revoking a device cuts it off for good and tells computers that were offline", async () => {
  const a = await s.device("rev"), b = await s.device("rev"), off = await s.enroll("rev");
  await a.ok("device.revoke", { device: b.key.id, with_vouched: true });
  const gone = await a.wait("device.revoked");
  assert.deepEqual([gone.device, gone.with_vouched], [b.key.id, true]);
  assert.equal(await b.closeCode(), 4003);
  assert.equal(await new Client(s.url, b.key).closeCode(), 4003);
  const late = new Client(s.url, off.key);
  const ready = await late.wait("ready");
  assert.deepEqual([ready.revoked, ready.revoked_with_vouched], [[b.key.id], [b.key.id]]);
  late.ws.terminate();
  await refused(a.ask("connect", { host: b.key.id }), "not_found");
  const v = token();
  assert.equal((await s.post("/v1/devices", s.enrollBody(b.key, await s.code("rev", v), v))).status, 403);
});

const revokedIn = (l: string[]) => l.map((j) => JSON.parse(Buffer.from(j.split(".")[1]!, "base64url").toString())).find((x) => x.type === "revocations").devices as string[];
/** One approval, up to the point where T has what it needs to calculate the code. */
async function vouchUntilRevealed(n: Dev, t: Dev, h: Dev) {
  const nn = token(), tn = token();
  const { vouch } = await n.ok("vouch.start", { host: h.key.id, commit: vouchCommit(n.key.id, nn) }), req = await t.wait("vouch.requested");
  assert.deepEqual([req.vouch, req.device, req.host], [vouch, n.key.id, h.key.id]);
  await t.ok("vouch.accept", { vouch, host_key: h.key.spki, nonce: tn });
  const acc = await n.wait("vouch.accepted");
  await n.ok("vouch.reveal", { vouch, nonce: nn });
  const rev = await t.wait("vouch.revealed");
  assert.equal(vouchCommit(req.device, rev.nonce), req.commit);
  assert.equal(vouchCode(n.key.id, acc.approver, h.key.id, nn, acc.nonce), vouchCode(req.device, t.key.id, h.key.id, rev.nonce, tn));
  return { vouch, key: rev.key as string };
}
const vouchSt = (t: Key, n: Key, h: Key, over: object = {}) => signJws(VOUCH_TYP, { v: 1, iss: t.id, host: h.id, device: n.id, key: n.spki, name: "New", jti: token(16), iat: nowSec(), exp: nowSec() + 600, ...over }, t.priv);

test("a trusted viewer approves a new one", async () => {
  const h = await s.device("v1"), t = await s.device("v1"), n = await s.device("v1");
  const { vouch } = await vouchUntilRevealed(n, t, h);
  const bad = (st: string) => refused(t.ask("vouch.approve", { vouch, statement: st }), "bad_statement");
  await bad(vouchSt(n.key, n.key, h.key)); await bad(vouchSt(t.key, newKey(), h.key)); await bad(vouchSt(t.key, n.key, newKey()));
  await bad(vouchSt(t.key, n.key, h.key, { key: newKey().spki })); await bad(vouchSt(t.key, n.key, h.key, { exp: nowSec() + 9999 })); await bad(vouchSt(t.key, n.key, h.key, { exp: nowSec() - 1 }));
  await refused(n.ask("vouch.approve", { vouch, statement: vouchSt(n.key, n.key, h.key) }), "not_found");
  const good = vouchSt(t.key, n.key, h.key);
  await t.ok("vouch.approve", { vouch, statement: good });
  assert.equal((await h.wait("vouch.deliver")).statement, good);
  await refused(t.ask("vouch.result", { vouch }), "not_found");
  await h.ok("vouch.result", { vouch });
  for (const x of [n, t]) assert.equal((await x.wait("vouch.finished")).error, null);
  await refused(h.ask("vouch.result", { vouch }), "not_found");
});

test("approval steps cannot be skipped, repeated or done by others", async () => {
  const h = await s.device("v2"), n = await s.device("v2"), commit = token();
  await refused(n.ask("vouch.start", { host: h.key.id, commit }), "no_approver");
  const t = await s.device("v2"), t2 = await s.device("v2"), eve = await s.device("v2-eve");
  await refused(eve.ask("vouch.start", { host: h.key.id, commit }), "not_found");
  const { vouch } = await n.ok("vouch.start", { host: h.key.id, commit }), nonce = token();
  await refused(eve.ask("vouch.accept", { vouch, host_key: h.key.spki, nonce }), "not_found");
  await refused(n.ask("vouch.accept", { vouch, host_key: h.key.spki, nonce }), "not_found"); // cannot approve itself
  await refused(n.ask("vouch.reveal", { vouch, nonce }), "not_found"); // too early
  await refused(t.ask("vouch.accept", { vouch, host_key: newKey().spki, nonce }), "bad_request");
  await t.ok("vouch.accept", { vouch, host_key: h.key.spki, nonce });
  await refused(t2.ask("vouch.accept", { vouch, host_key: h.key.spki, nonce }), "not_found");
  await refused(t.ask("vouch.approve", { vouch, statement: vouchSt(t.key, n.key, h.key) }), "not_found"); // before the reveal
  await n.ok("vouch.reveal", { vouch, nonce });
  await refused(n.ask("vouch.reveal", { vouch, nonce: token() }), "not_found");
  await refused(t2.ask("vouch.cancel", { vouch }), "not_found");
  await t.ok("vouch.cancel", { vouch }); // a wrong code
  assert.equal((await n.wait("vouch.finished")).error, "cancelled");
  await refused(t.ask("vouch.approve", { vouch, statement: vouchSt(t.key, n.key, h.key) }), "not_found");
});

test("the approval code depends on every input", () => {
  const a = ["n", "t", "h", "x", "y"] as const, base = vouchCode(...a);
  assert.match(base, /^\d{6}$/);
  for (let i = 0; i < 5; i++) { const b = [...a] as [string, string, string, string, string]; b[i] += "z"; assert.notEqual(vouchCode(...b), base); }
});

test("pairing through the relay is only for the user's own devices", async () => {
  const a = await s.device("pp"), b = await s.device("pp"), eve = await s.device("pp-eve");
  assert.equal((await a.ok("connect", { host: b.key.id, purpose: "pair" })).purpose, "pair");
  assert.equal((await b.wait("session.offer")).purpose, "pair");
  await refused(eve.ask("connect", { host: b.key.id, purpose: "pair" }), "not_found");
  await refused(a.ask("connect", { host: b.key.id, purpose: "x" }), "bad_request");
});

type Dev = Awaited<ReturnType<Srv["device"]>>;
async function org(admin: Dev) {
  const root = newKey();
  await admin.ok("org.create", { root_key: root.spki, name: "Acme", admin: adminSt(root, admin.key) });
  return root;
}
/** Invites and joins, checking the proof the way an admin app must. */
async function join(root: Key, admin: Dev, d: Dev, role: "user" | "host") {
  const secret = inviteSecret(), lookup = inviteLookup(secret);
  await admin.ok("invite.create", { org: root.id, lookup, role });
  const r = await d.ok("org.join", { lookup, role, proof: inviteProof(secret, root.id, role, d.key.id) });
  assert.equal(r.root_key, root.spki);
  const j = (await admin.ok("org.get", { org: root.id })).joined.find((x: any) => x.device === d.key.id && x.role === role);
  assert.equal(j.proof, inviteProof(secret, root.id, role, j.device));
  return { secret, lookup, user: j.user as string };
}
const member = (root: Key, a: Dev, d: Dev) => st(root, a.key, { type: "member_device", user: d.user, device: d.key.id });
const grant = (root: Key, a: Dev, u: Dev, h: Dev) => st(root, a.key, { type: "grant", user: u.user, host: h.key.id });

test("organization: join, grant, connect, revoke", async () => {
  const admin = await s.device("boss"), bob = await s.device("bob"), host = await s.device("office"), root = await org(admin);
  await join(root, admin, bob, "user"); await join(root, admin, host, "host");
  await refused(bob.ask("connect", { host: host.key.id }), "not_found"); // joining alone gives nothing
  const g = grant(root, admin, bob, host);
  await admin.ok("statements.put", { org: root.id, statements: [member(root, admin, bob), g] });
  await bob.wait("devices.changed");
  const seen = (await bob.ok("devices.list")).devices.find((d: any) => d.device === host.key.id);
  assert.deepEqual([seen.own, seen.orgs], [false, [root.id]]);
  await refused(bob.ask("connect", { host: host.key.id, purpose: "pair" }), "not_found"); // access is not a right to pair
  await bob.ok("connect", { host: host.key.id });
  const o = await host.wait("session.offer");
  assert.equal(o.organizations[0].org, root.id); assert.equal(o.organizations[0].statements.length, 3);
  await refused(admin.ask("connect", { host: host.key.id }), "not_found"); // admins need a grant too
  await admin.ok("statements.put", { org: root.id, statements: [revSt(root, admin.key, 1, [], [jtiOf(g)])] });
  assert.equal((await host.wait("org.state")).revocations.length, 2);
  await refused(bob.ask("connect", { host: host.key.id }), "not_found");
});

test("organization: grants expire", async () => {
  const admin = await s.device("boss2"), bob = await s.device("bob2"), host = await s.device("office2"), root = await org(admin);
  await join(root, admin, bob, "user"); await join(root, admin, host, "host");
  await admin.ok("statements.put", { org: root.id, statements: [member(root, admin, bob), grant(root, admin, bob, host)] });
  await bob.ok("connect", { host: host.key.id });
  skew = 86500;
  try { await refused(bob.ask("connect", { host: host.key.id }), "not_found"); } finally { skew = 0; }
});

test("organization: nobody but an admin can change or read it", async () => {
  const admin = await s.device("boss3"), bob = await s.device("bob3"), host = await s.device("office3"), root = await org(admin);
  await join(root, admin, bob, "user"); await join(root, admin, host, "host");
  const put = (d: Dev, ...statements: string[]) => d.ask("statements.put", { org: root.id, statements });
  await refused(put(bob, st(root, bob.key, { type: "grant", user: bob.user, host: host.key.id })), "bad_statement", /not an admin/);
  await refused(put(bob, grant(root, admin, bob, host)), "not_found"); // valid, but not Bob's to publish
  await refused(bob.ask("org.get", { org: root.id }), "not_found");
  await refused(bob.ask("invite.create", { org: root.id, lookup: token(), role: "user" }), "not_found");
  await refused(admin.ask("org.create", { root_key: root.spki, name: "x", admin: adminSt(root, admin.key) }), "exists");
  await refused(bob.ask("org.create", { root_key: newKey().spki, name: "x", admin: adminSt(newKey(), bob.key) }), "bad_statement");
  // All or nothing: a good statement next to a bad one is not stored.
  await refused(put(admin, member(root, admin, bob), "junk"), "bad_statement", /^1:/);
  assert.equal((await admin.ok("org.get", { org: root.id })).statements.length, 1);
});

test("organization: consent of the device is required", async () => {
  const admin = await s.device("boss4"), bob = await s.device("bob4"), host = await s.device("office4"), root = await org(admin);
  const put = (...statements: string[]) => admin.ask("statements.put", { org: root.id, statements });
  await refused(put(member(root, admin, bob)), "bad_statement", /not joined/);
  await refused(put(grant(root, admin, bob, host)), "bad_statement", /not joined/);
  const { secret, lookup } = await join(root, admin, bob, "user"); await join(root, admin, host, "host");
  await refused(bob.ask("org.join", { lookup, role: "user", proof: inviteProof(secret, root.id, "user", bob.key.id) }), "not_found"); // used once
  await refused(put(st(root, admin.key, { type: "member_device", user: admin.user, device: bob.key.id })), "bad_statement", /this user/);
  assert.equal((await put(member(root, admin, bob), grant(root, admin, bob, host))).type, "ok");
  await bob.ok("connect", { host: host.key.id });
  await host.ok("org.leave", { org: root.id, role: "host" });
  await refused(bob.ask("connect", { host: host.key.id }), "not_found");
});

test("organization: an invite is only for its role and expires", async () => {
  const admin = await s.device("boss5"), bob = await s.device("bob5"), root = await org(admin), secret = inviteSecret(), lookup = inviteLookup(secret);
  await admin.ok("invite.create", { org: root.id, lookup, role: "user", ttl: 60 });
  await refused(bob.ask("org.join", { lookup, role: "host", proof: token() }), "not_found");
  skew = 70;
  try { await refused(bob.ask("org.join", { lookup, role: "user", proof: token() }), "not_found"); } finally { skew = 0; }
});

test("organization: the recovery key brings in a new admin, who can remove the old one", async () => {
  const admin = await s.device("boss6"), next = await s.device("boss6b"), root = await org(admin);
  await next.ok("statements.put", { org: root.id, statements: [adminSt(root, next.key), revSt(root, next.key, 1, [admin.key.id])] });
  await next.ok("org.get", { org: root.id });
  await refused(admin.ask("org.get", { org: root.id }), "not_found");
});

test("too many messages are refused", async () => {
  const d = await s.device("fast");
  const r = await Promise.all(Array.from({ length: 80 }, () => d.ask("devices.list")));
  assert.ok(r.some((x) => x.error === "rate_limited")); assert.ok(r.filter((x) => x.type === "ok").length >= 60);
});

test("organizations survive a restart", async () => {
  const dir = mkdtempSync(`${tmpdir()}/rd-test-`), over = { dbPath: `${dir}/x.db` };
  let a = await start(over);
  try {
    const admin = await a.device("p"), root = await org(admin), nowKey = admin.key;
    await admin.ok("statements.put", { org: root.id, statements: [revSt(root, admin.key, 3, [newKey().id])] });
    await a.stop(); a = await start(over);
    const again = await a.connect(nowKey);
    assert.equal((await again.ok("org.get", { org: root.id })).statements.length, 2);
    await refused(again.ask("statements.put", { org: root.id, statements: [revSt(root, nowKey, 3, [])] }), "bad_statement", /seq/);
    // An admin signs, then is replaced and revoked. The organization must still load.
    const p = Object.assign(again, { user: "" }), bob = await a.device("q"), next = await a.device("p2");
    await join(root, p, bob, "user");
    await p.ok("statements.put", { org: root.id, statements: [member(root, p, bob)] });
    const list = [...revokedIn((await p.ok("org.get", { org: root.id })).statements), nowKey.id];
    await next.ok("statements.put", { org: root.id, statements: [adminSt(root, next.key), revSt(root, next.key, 4, list)] });
    await a.stop(); a = await start(over);
    await (await a.connect(next.key)).ok("org.get", { org: root.id });
    await refused((await a.connect(nowKey)).ask("org.get", { org: root.id }), "not_found");
  } finally { await a.stop(); rmSync(dir, { recursive: true }); }
});

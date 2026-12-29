import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { DatabaseSync } from "node:sqlite";
import test, { after, before } from "node:test";
import { token } from "../src/crypto.ts";
import { ASK_LIFE, Db, DECLINE_LIFE, SCHEMA, VOUCHED } from "../src/db.ts";
import { adminSt, Client, inviteLookup, inviteProof, inviteSecret, newKey, nowSec, st, start, type Key, type Srv } from "./helpers.ts";

let s: Srv, skew = 0;
before(async () => { s = await start({}, () => nowSec() + skew); });
after(() => s.stop());
type Dev = Client;
const refused = async (p: Promise<any>, code: string) => { const r = await p; assert.equal(r.error, code, JSON.stringify(r)); };
/** What `d` sees about `x`, or undefined if it is not in the list. */
const sees = async (d: Dev, x: Dev) => {
  const e = (await d.ok("devices.list")).devices.find((e: any) => e.device === x.key.id);
  return e && { allows: e.allows_me, state: e.host_state, asks: e.asks_me, asked: e.asked, declined: e.ask_declined };
};
const nothing = { allows: false, state: null, asks: false, asked: false, declined: false };
const publish = (d: Dev, viewers: Dev[], state = "ready") => d.ok("access.publish", { state, viewers: viewers.map((v) => v.key.id) });
/** Pushes that arrived up to now: pushes are sent before the reply to a later request. */
const pushes = async (d: Dev) => { await d.ok("devices.list"); const n = d.inbox.filter((m) => m.type === "devices.changed").length; d.inbox = []; return n; };
const quiet = async (...l: Dev[]) => { for (const d of l) await pushes(d); };
const at = async (t: number, f: () => Promise<void>) => { skew = t; try { await f(); } finally { skew = 0; } };
const enrollAgain = async (srv: Srv, sub: string, key: Key) => { const v = token(); return srv.post("/v1/devices", srv.enrollBody(key, await srv.code(sub, v), v)); };
const events = (d: Dev) => s.app.db.all<{ event: string }>("SELECT event FROM audit_events WHERE device_id=? AND event NOT LIKE 'connect%'", d.key.id).map((e) => e.event);

test("a published list shows only the devices in it that they are allowed", async () => {
  const a = await s.device("p1"), b = await s.device("p1"), c = await s.device("p1");
  assert.deepEqual(await sees(b, a), nothing);
  await quiet(a, b, c);
  await publish(a, [b]);
  assert.deepEqual([await pushes(a), await pushes(b), await pushes(c)], [0, 1, 1]);
  assert.deepEqual(await sees(b, a), { ...nothing, allows: true, state: "ready" });
  assert.deepEqual(await sees(a, b), nothing);
  assert.deepEqual(await sees(c, a), { ...nothing, state: "ready" });
  await publish(a, [b, b]); // the same again
  assert.deepEqual([await pushes(b), await pushes(c)], [0, 0]);
  await publish(a, [b], "needs_setup");
  assert.equal(await pushes(b), 1);
  assert.equal((await sees(b, a))!.state, "needs_setup");
  await publish(a, [c], "off"); // replaces the whole list
  assert.deepEqual([(await sees(b, a))!.allows, (await sees(c, a))!.allows], [false, true]);
  await publish(a, []);
  assert.deepEqual(await sees(c, a), { ...nothing, state: "ready" });
  assert.deepEqual(events(a), ["device.enrolled", "access.published", "access.published", "access.published", "access.published"]);
});

test("publishing drops strangers, unknown IDs and the sender, and checks its input", async () => {
  const a = await s.device("p2"), b = await s.device("p2"), eve = await s.device("p2-eve");
  await a.ok("access.publish", { state: "ready", viewers: [a.key.id, eve.key.id, newKey().id, "junk", b.key.id] });
  assert.deepEqual(s.app.db.viewersOf(a.key.id), [b.key.id]);
  assert.equal(await sees(eve, a), undefined);
  await quiet(b);
  await a.ok("access.publish", { state: "ready", viewers: [b.key.id, eve.key.id] });
  assert.equal(await pushes(b), 0);
  for (const bad of [{ state: "on", viewers: [] }, { state: "ready" }, { state: "ready", viewers: [1] }, { state: "ready", viewers: Array(101).fill("x") }]) await refused(a.ask("access.publish", bad), "bad_request");
  await a.ok("access.publish", { state: "ready", viewers: Array(100).fill("x") });
});

test("ask, then the host allows it", async () => {
  const h = await s.device("q1"), v = await s.device("q1");
  await quiet(h, v);
  await v.ok("access.ask", { host: h.key.id });
  assert.deepEqual([await pushes(h), await pushes(v)], [1, 1]);
  await v.ok("access.ask", { host: h.key.id }); // renews, and does not make a second one
  assert.equal(s.app.db.requests(h.key.id, nowSec()).length, 1);
  assert.deepEqual(await sees(h, v), { ...nothing, asks: true });
  assert.deepEqual(await sees(v, h), { ...nothing, asked: true });
  await publish(h, []); // an unrelated publish keeps it
  assert.equal((await sees(h, v))!.asks, true);
  await publish(h, [v]);
  assert.deepEqual(await sees(h, v), nothing);
  assert.deepEqual(await sees(v, h), { ...nothing, allows: true, state: "ready" });
  // Already in the list, but the viewer asks because the list was out of date.
  await v.ok("access.ask", { host: h.key.id }); await quiet(v);
  await publish(h, [v]);
  assert.equal(await pushes(v), 1); assert.equal((await sees(v, h))!.asked, false);
});

test("decline pauses asking for 10 minutes, and cancel or signing out does not get around it", async () => {
  const h = await s.device("q2"), v = await s.device("q2"), ask = () => v.ask("access.ask", { host: h.key.id });
  await v.ok("access.ask", { host: h.key.id }); await quiet(h, v);
  await h.ok("access.decline", { device: v.key.id });
  assert.deepEqual([await pushes(h), await pushes(v)], [1, 1]);
  assert.deepEqual(await sees(v, h), { ...nothing, declined: true });
  assert.deepEqual(await sees(h, v), nothing);
  await refused(ask(), "rate_limited");
  await v.ok("access.cancel", { host: h.key.id }); await refused(ask(), "rate_limited");
  await v.ok("device.leave"); await v.closeCode();
  assert.equal((await enrollAgain(s, "q2", v.key)).status, 200);
  const v2 = await s.connect(v.key);
  await refused(v2.ask("access.ask", { host: h.key.id }), "rate_limited");
  await h.ok("access.ask", { host: v.key.id }); // the other direction is another pair
  await at(DECLINE_LIFE + 2, async () => {
    assert.equal((await sees(v2, h))!.declined, false);
    await v2.ok("access.ask", { host: h.key.id });
    assert.equal((await sees(h, v2))!.asks, true);
  });
  // Turning the switch on after a decline clears it.
  await h.ok("access.decline", { device: v.key.id }); await publish(h, [v2]);
  assert.equal((await sees(v2, h))!.declined, false);
});

test("a request can be taken back and ends after 7 days", async () => {
  const h = await s.device("q3"), v = await s.device("q3");
  await v.ok("access.ask", { host: h.key.id }); await quiet(h);
  await v.ok("access.cancel", { host: h.key.id });
  assert.equal(await pushes(h), 1);
  assert.deepEqual([await sees(h, v), await sees(v, h)], [nothing, nothing]);
  await v.ok("access.cancel", { host: h.key.id }); await h.ok("access.decline", { device: v.key.id }); // nothing waits: no effect
  assert.equal(await pushes(h), 0);
  await v.ok("access.ask", { host: h.key.id });
  await at(ASK_LIFE - 60, async () => assert.equal((await sees(h, v))!.asks, true));
  await at(ASK_LIFE + 2, async () => {
    assert.deepEqual([await sees(h, v), await sees(v, h)], [nothing, nothing]);
    s.app.db.purge(nowSec() + skew);
  });
  assert.equal((await sees(h, v))!.asks, false); // purged, not only hidden
});

test("only the user's own hosts can be asked, and others cannot decline", async () => {
  const v = await s.device("q4"), h = await s.device("q4"), viewer = await s.device("q4", { can_host: false }), eve = await s.device("q4-eve");
  for (const host of [viewer.key.id, eve.key.id, newKey().id, 5]) await refused(v.ask("access.ask", { host }), "not_found");
  await refused(v.ask("access.ask", { host: v.key.id }), "bad_request");
  await v.ok("access.ask", { host: h.key.id });
  await eve.ok("access.decline", { device: v.key.id }); await eve.ok("access.cancel", { host: h.key.id });
  assert.equal((await sees(h, v))!.asks, true);
});

test("signing out hides a device and enrolling with the same key brings it back", async () => {
  const a = await s.device("l1"), b = await s.device("l1"), c = await s.device("l1");
  await publish(b, [a]); await publish(a, [b]);
  await b.ok("access.ask", { host: c.key.id }); await c.ok("access.ask", { host: b.key.id });
  await quiet(a, c);
  await b.ok("device.leave");
  assert.equal(await b.closeCode(), 1000);
  assert.equal(await pushes(a), 1);
  assert.equal(await sees(a, b), undefined);
  await refused(a.ask("connect", { host: b.key.id }), "not_found");
  await refused(a.ask("access.ask", { host: b.key.id }), "not_found");
  assert.equal(await new Client(s.url, b.key).closeCode(), 4001);
  assert.equal((await enrollAgain(s, "l1-eve", b.key)).status, 409);
  assert.equal((await enrollAgain(s, "l1", b.key)).status, 200);
  const back = await s.connect(b.key);
  assert.deepEqual(await sees(a, back), { ...nothing, allows: true, state: "ready" });
  assert.equal((await sees(back, a))!.allows, true);
  assert.deepEqual([await sees(c, back), await sees(back, c)], [{ ...nothing, state: "ready" }, nothing]); // requests are gone
  assert.ok(events(b).includes("device.left"));
});

test("an organization's viewers lose a host that signed out", async () => {
  const admin = await s.device("o1"), host = await s.device("o1-host"), root = newKey(), secret = inviteSecret(), lookup = inviteLookup(secret);
  await admin.ok("org.create", { root_key: root.spki, name: "Acme", admin: adminSt(root, admin.key) });
  await admin.ok("invite.create", { org: root.id, lookup, role: "host" });
  await host.ok("org.join", { lookup, role: "host", proof: inviteProof(secret, root.id, "host", host.key.id) });
  await admin.ok("statements.put", { org: root.id, statements: [
    st(root, admin.key, { type: "member_device", user: admin.user, device: admin.key.id }), st(root, admin.key, { type: "grant", user: admin.user, host: host.key.id })] });
  await publish(host, [admin]);
  assert.deepEqual(await sees(admin, host), nothing); // another user's host: nothing personal is shown
  await refused(admin.ask("access.ask", { host: host.key.id }), "not_found");
  await host.ok("device.leave"); await host.closeCode();
  assert.equal(await sees(admin, host), undefined);
  await refused(admin.ask("connect", { host: host.key.id }), "not_found");
});

test("revoking clears everything about the device", async () => {
  const a = await s.device("r1"), b = await s.device("r1"), c = await s.device("r1");
  await publish(a, [b]); await publish(b, [a, c]);
  await b.ok("access.ask", { host: c.key.id }); await c.ok("access.ask", { host: b.key.id });
  await a.ok("access.ask", { host: b.key.id }); await b.ok("access.decline", { device: a.key.id });
  await b.ok("device.leave"); // also when it signed out before
  await a.ok("device.revoke", { device: b.key.id });
  for (const t of ["access", "access_requests"]) assert.equal(s.app.db.get<{ n: number }>(`SELECT count(*) n FROM ${t} WHERE host=?1 OR viewer=?1`, b.key.id)!.n, 0);
  assert.equal(s.app.db.device(b.key.id)!.host_state, null);
  assert.equal(await sees(a, b), undefined);
  assert.equal(await new Client(s.url, b.key).closeCode(), 4003);
  assert.equal((await enrollAgain(s, "r1", b.key)).status, 403);
});

test("connect reaches the host whatever the published list says", async () => {
  const h = await s.device("c1"), v = await s.device("c1");
  await publish(h, [], "off");
  const { session } = await v.ok("connect", { host: h.key.id });
  assert.equal((await h.wait("session.offer")).session, session);
  await h.ok("session.reject", { session, error: "not_trusted" });
  assert.equal((await v.wait("session.rejected")).error, "not_trusted");
});

test("lists and requests last while the host is offline and across a restart", async () => {
  const dir = mkdtempSync(`${tmpdir()}/rd-test-`), over = { dbPath: `${dir}/x.db` };
  let x = await start(over);
  try {
    const h = await x.device("a"), v = await x.device("a"), w = await x.device("a");
    await publish(h, [v]); await quiet(v);
    h.ws.close(); await v.wait("devices.changed");
    assert.deepEqual(await sees(v, h), { ...nothing, allows: true, state: "ready" });
    await w.ok("access.ask", { host: h.key.id });
    await x.stop(); x = await start(over);
    assert.deepEqual(await sees(await x.connect(v.key), h), { ...nothing, allows: true, state: "ready" });
    const h2 = await x.connect(h.key);
    assert.equal((await sees(h2, w))!.asks, true);
    assert.equal((await sees(h2, v))!.allows, false);
  } finally { await x.stop(); rmSync(dir, { recursive: true }); }
});

test("a version 2 database opens and keeps its users and devices", async () => {
  const dir = mkdtempSync(`${tmpdir()}/rd-test-`), dbPath = `${dir}/x.db`, a = newKey(), gone = newKey();
  const old = new DatabaseSync(dbPath);
  old.exec(SCHEMA + VOUCHED + "PRAGMA user_version=2;");
  old.exec("INSERT INTO users VALUES ('u',1); INSERT INTO identities VALUES ('i','s','u');");
  for (const [k, revoked] of [[a, null], [gone, 5]] as const) old.prepare("INSERT INTO devices VALUES (?,'u',?,'Mac','macos',1,1,1,?,?)").run(k.id, k.spki, revoked, revoked ? 1 : 0);
  old.close();
  const x = await start({ dbPath });
  try {
    const ca = await x.connect(a);
    assert.deepEqual((await ca.ok("devices.list")).devices.map((d: any) => d.device), [a.id]);
    await publish(ca, []);
    assert.equal(x.app.db.findUser("i", "s"), "u");
    assert.equal(await new Client(x.url, gone).closeCode(), 4003);
  } finally { await x.stop(); }
  new Db(dbPath).close(); // opens again without a second migration
  const newer = new DatabaseSync(dbPath); newer.exec("PRAGMA user_version=4;"); newer.close();
  assert.throws(() => new Db(dbPath), /newer/);
  rmSync(dir, { recursive: true });
});

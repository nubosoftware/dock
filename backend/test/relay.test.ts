import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { generateKeyPairSync, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import net, { type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import test, { after, before } from "node:test";
import tls from "node:tls";
import { signJws, token } from "../src/crypto.ts";
import { buildRelay, REPLY, type RelayConfig } from "../src/relay.ts";
import { nowSec, start } from "./helpers.ts";

const { privateKey, publicKey } = generateKeyPairSync("ed25519");
const ticket = (sid: string, role: string, over: object = {}, key = privateKey) => {
  const iat = nowSec();
  return signJws("rd-ticket+jwt", { sid, role, dev: token(), aud: "r1", iat, exp: iat + 30, jti: token(16), ...over }, key);
};
async function relay(over: Partial<RelayConfig> = {}) {
  const r = buildRelay({ id: "r1", ticketKey: publicKey, ...over });
  await new Promise<void>((ok) => r.server.listen(0, "127.0.0.1", ok));
  return Object.assign(r, { port: (r.server.address() as AddressInfo).port });
}
let r: Awaited<ReturnType<typeof relay>>;
before(async () => { r = await relay(); });
after(() => r.close());

const frame = (t: string) => { const h = Buffer.alloc(6); h.write("RDR1"); h.writeUInt16LE(t.length, 4); return Buffer.concat([h, Buffer.from(t)]); };
const dial = (port: number, first?: Buffer) => { const s = net.connect({ port, host: "127.0.0.1", noDelay: true }); s.on("error", () => {}); if (first) s.write(first); return s; };
/** Reads exactly n bytes; fewer if the connection closes first. */
const read = (s: net.Socket, n: number) => new Promise<Buffer>((ok) => {
  let b = Buffer.alloc(0);
  const done = () => { s.off("data", on); s.off("close", done); s.pause(); ok(b); };
  const on = (d: Buffer) => { b = Buffer.concat([b, d]); if (b.length >= n) done(); };
  s.on("data", on); s.on("close", done); s.resume(); if (s.destroyed) done();
});
const until = async (f: () => boolean) => { for (let i = 0; i < 300 && !f(); i++) await new Promise((r) => setTimeout(r, 10)); assert.ok(f(), "condition not reached"); };
async function pair(x = r) {
  const sid = token(16), h = dial(x.port, frame(ticket(sid, "host")));
  await until(() => x.stats().waiting === 1);
  const v = dial(x.port, frame(ticket(sid, "viewer")));
  assert.deepEqual([...await read(h, 1), ...await read(v, 1)], [0, 0]);
  return { h, v };
}
const code = async (first: Buffer, x = r) => { const b = await read(dial(x.port, first), 2); return b.length === 1 ? b[0] : `${b.length} bytes`; };

test("joins two sides and carries bytes both ways, unchanged", async () => {
  const { h, v } = await pair(), a = randomBytes(3_000_000), b = randomBytes(1000);
  h.write(a); v.write(b);
  const [atV, atH] = await Promise.all([read(v, a.length), read(h, b.length)]);
  assert.ok(atV.equals(a)); assert.ok(atH.equals(b));
  assert.equal(r.stats().sessions, 1);
  h.destroy(); await until(() => r.stats().sessions === 0 && r.stats().connections === 0);
  assert.ok(v.destroyed || (await read(v, 1)).length === 0);
});

test("data sent just before closing still arrives", async () => {
  const { h, v } = await pair(), a = randomBytes(2_000_000);
  h.end(a);
  assert.ok((await read(v, a.length)).equals(a));
});

test("a ticket may arrive in pieces", async () => {
  const sid = token(16), f = frame(ticket(sid, "host")), h = dial(r.port);
  for (const part of [f.subarray(0, 2), f.subarray(2, 5), f.subarray(5, 50), f.subarray(50)]) { h.write(part); await new Promise((r) => setTimeout(r, 5)); }
  const v = dial(r.port, frame(ticket(sid, "viewer")));
  assert.equal((await read(v, 1))[0], REPLY.joined);
  h.destroy(); v.destroy();
});

test("bad tickets are refused with the right code", async () => {
  const other = generateKeyPairSync("ed25519").privateKey, now = nowSec(), sid = token(16);
  assert.equal(await code(frame(ticket(sid, "host", {}, other))), REPLY.bad_ticket);
  assert.equal(await code(frame(ticket(sid, "host", { aud: "r2" }))), REPLY.bad_ticket);
  assert.equal(await code(frame(ticket(sid, "admin"))), REPLY.bad_ticket);
  assert.equal(await code(frame(ticket(sid, "host", { exp: now + 9999 }))), REPLY.bad_ticket);
  assert.equal(await code(frame(signJws("JWT", { sid }, privateKey))), REPLY.bad_ticket);
  assert.equal(await code(frame("junk")), REPLY.bad_ticket);
  assert.equal(await code(frame(ticket(sid, "host", { iat: now - 60, exp: now - 30 }))), REPLY.expired);
  const [h, , s] = ticket(sid, "host").split(".");
  assert.equal(await code(frame(`${h}.${ticket(sid, "viewer").split(".")[1]}.${s}`)), REPLY.bad_ticket);
});

test("a ticket works once, and two hosts are not joined", async () => {
  const sid = token(16), t = frame(ticket(sid, "host")), h = dial(r.port, t);
  await until(() => r.stats().waiting === 1);
  assert.equal(await code(t), REPLY.used);
  assert.equal(await code(frame(ticket(sid, "host"))), REPLY.used);
  h.destroy(); await until(() => r.stats().waiting === 0); // giving up is noticed
  assert.equal(await code(t), REPLY.used);
});

test("junk, oversized tickets and early data are dropped without a reply", async () => {
  const big = Buffer.from("RDR1\xff\xff", "latin1");
  for (const f of [Buffer.from("GET / HTTP/1.1\r\n\r\n"), big, Buffer.concat([frame(ticket(token(16), "host")), Buffer.from("x")])]) assert.equal(await code(f), "0 bytes");
  const s = dial(r.port, frame(ticket(token(16), "host")));
  await until(() => r.stats().waiting === 1);
  s.write("early"); assert.equal((await read(s, 1)).length, 0);
});

test("timeouts, session limit and connection rate", async () => {
  const x = await relay({ helloMs: 80, waitMs: 80, maxSessions: 1 });
  try {
    assert.equal(await code(Buffer.from("RD"), x), "0 bytes");
    assert.equal(await code(frame(ticket(token(16), "host")), x), REPLY.peer_timeout);
    const { h, v } = await pair(x);
    assert.equal(await code(frame(ticket(token(16), "host")), x), REPLY.busy);
    await new Promise((r) => setTimeout(r, 200)); // the timeouts above must not end a running session
    h.write("still here"); assert.equal(String(await read(v, 10)), "still here");
    const flood = await Promise.all(Array.from({ length: 60 }, () => code(frame("junk"), x)));
    assert.ok(flood.includes("0 bytes"));
    h.destroy(); await until(() => x.stats().sessions === 0);
  } finally { await x.close(); }
});

/** Joins a host and a viewer of this account. Returns the relay's answer to the viewer. */
async function as(x: typeof r, acct: string) {
  const sid = token(16), before = x.stats().waiting, h = dial(x.port, frame(ticket(sid, "host")));
  await until(() => x.stats().waiting === before + 1);
  const v = dial(x.port, frame(ticket(sid, "viewer", { acct })));
  const answer = (await read(v, 1))[0];
  if (answer === REPLY.joined) await read(h, 1);
  return { h, v, answer };
}

test("each account has its own number of connections", async () => {
  const x = await relay({ accountSessions: 2 }), a = token(16), b = token(16);
  try {
    const one = await as(x, a), two = await as(x, a), three = await as(x, a), other = await as(x, b);
    assert.deepEqual([one.answer, two.answer, three.answer, other.answer], [REPLY.joined, REPLY.joined, REPLY.limit, REPLY.joined]);
    one.v.destroy(); await until(() => x.stats().sessions === 2);
    assert.equal((await as(x, a)).answer, REPLY.joined); // a place is free again
    assert.ok(await pair(x)); // a control service that names no account has no limit
  } finally { await x.close(); }
});

test("viewers that wait for their host count too", async () => {
  const x = await relay({ accountSessions: 1 }), acct = token(16);
  try {
    const w = dial(x.port, frame(ticket(token(16), "viewer", { acct })));
    await until(() => x.stats().waiting === 1);
    assert.equal(await code(frame(ticket(token(16), "viewer", { acct })), x), REPLY.limit);
    w.destroy(); await until(() => x.stats().waiting === 0);
    assert.equal((await as(x, acct)).answer, REPLY.joined);
  } finally { await x.close(); }
});

test("an account's traffic is limited for each day, in both directions together", async () => {
  let t = nowSec();
  const x = await relay({ accountBytesPerDay: 1_000_000, now: () => t }), a = token(16), b = token(16);
  try {
    const one = await as(x, a), other = await as(x, b);
    one.h.write(Buffer.alloc(600_000)); assert.equal((await read(one.v, 600_000)).length, 600_000);
    one.v.write(Buffer.alloc(600_000)); one.h.resume(); await until(() => one.v.destroyed && x.stats().sessions === 1);
    assert.equal((await as(x, a)).answer, REPLY.limit);
    other.h.write("fine"); assert.equal(String(await read(other.v, 4)), "fine"); // others go on
    t += 86400;
    const iat = t, sid = token(16), h = dial(x.port, frame(ticket(sid, "host", { iat, exp: iat + 30 })));
    await until(() => x.stats().waiting === 1);
    const v = dial(x.port, frame(ticket(sid, "viewer", { acct: a, iat, exp: iat + 30 })));
    assert.equal((await read(v, 1))[0], REPLY.joined); // the next day
    h.destroy();
  } finally { await x.close(); }
});

test("a stalled viewer stops the host instead of filling the relay", async () => {
  const { h, v } = await pair(), before = process.memoryUsage().arrayBuffers;
  v.pause();
  const chunk = Buffer.alloc(65536); let sent = 0;
  const end = Date.now() + 700;
  while (Date.now() < end) { if (h.writableLength < 1 << 20) { h.write(chunk); sent += chunk.length; } await new Promise((r) => setImmediate(r)); }
  assert.ok(h.writableLength > 0, "the host was never held back");
  assert.ok(sent < 32 << 20, `${sent} bytes accepted`);
  assert.ok(process.memoryUsage().arrayBuffers - before < 24 << 20);
  h.destroy(); v.destroy(); await until(() => r.stats().sessions === 0);
});

test("outer TLS", async () => {
  const dir = mkdtempSync(`${tmpdir()}/rd-test-`);
  try {
    execFileSync("openssl", ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "1", "-subj", "/CN=relay.test", "-addext", "subjectAltName=DNS:relay.test", "-keyout", `${dir}/k`, "-out", `${dir}/c`], { stdio: "ignore" });
    const cert = readFileSync(`${dir}/c`), x = await relay({ tls: { cert, key: readFileSync(`${dir}/k`) } }), sid = token(16);
    const go = (role: string) => { const s = tls.connect({ port: x.port, host: "127.0.0.1", servername: "relay.test", ca: cert }); s.on("error", () => {}); s.write(frame(ticket(sid, role))); return s; };
    try {
      const h = go("host"), v = go("viewer"), a = randomBytes(500_000);
      assert.deepEqual([...await read(h, 1), ...await read(v, 1)], [0, 0]);
      h.write(a); assert.ok((await read(v, a.length)).equals(a));
      h.destroy(); await until(() => x.stats().sessions === 0);
      assert.equal((await read(dial(x.port, frame(ticket(sid, "host"))), 1))[0] === REPLY.joined, false); // plain TCP
    } finally { await x.close(); }
  } finally { rmSync(dir, { recursive: true }); }
});

test("tickets from the real control service open a session", async () => {
  const s = await start(), a = await s.device("x"), b = await s.device("x"), x = await relay({ ticketKey: s.ticketPub });
  try {
    const v = await a.ok("connect", { host: b.key.id }), h = await b.wait("session.offer");
    const hs = dial(x.port, frame(h.relay.ticket)), vs = dial(x.port, frame(v.relay.ticket));
    const claims = (t: string) => JSON.parse(Buffer.from(t.split(".")[1]!, "base64url").toString());
    assert.equal(claims(v.relay.ticket).acct, a.user);
    assert.equal("acct" in claims(h.relay.ticket), false); // the host's side may be someone else, and is not charged
    assert.deepEqual([...await read(hs, 1), ...await read(vs, 1)], [0, 0]);
    hs.write("hi"); assert.equal(String(await read(vs, 2)), "hi");
    hs.destroy(); vs.destroy();
  } finally { await x.close(); await s.stop(); }
});

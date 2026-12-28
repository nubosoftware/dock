// Cost of TLS around the relay connection, using the real relay. node bench.ts (about 40 seconds)
import { execFileSync, spawn } from "node:child_process";
import { generateKeyPairSync, createPrivateKey } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import net from "node:net";
import { tmpdir } from "node:os";
import tls from "node:tls";
import { signJws, token } from "../../src/crypto.ts";
import { buildRelay } from "../../src/relay.ts";

if (process.argv[2] === "relay") {
  const [, , , dir, mode] = process.argv, key = createPrivateKey(readFileSync(`${dir}/t`));
  const { createPublicKey } = await import("node:crypto");
  const r = buildRelay({ id: "r1", ticketKey: createPublicKey(key), ...(mode === "tls" ? { tls: { cert: readFileSync(`${dir}/c`), key: readFileSync(`${dir}/k`) } } : {}) });
  r.server.listen(0, "127.0.0.1", () => process.send!((r.server.address() as net.AddressInfo).port));
  process.on("message", () => { const c = process.cpuUsage(); process.send!(c.user + c.system); });
} else {
  const N = 15, SECS = 4, dir = mkdtempSync(`${tmpdir()}/rd-bench-`), { privateKey } = generateKeyPairSync("ed25519");
  const { writeFileSync } = await import("node:fs");
  writeFileSync(`${dir}/t`, privateKey.export({ format: "pem", type: "pkcs8" }), { mode: 0o600 });
  execFileSync("openssl", ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "1", "-subj", "/CN=relay.test", "-addext", "subjectAltName=DNS:relay.test", "-keyout", `${dir}/k`, "-out", `${dir}/c`], { stdio: "ignore" });
  console.log("| Outer | Mbit/s each | Run | p50 ms | p95 ms | Relay CPU % of a core | Frames got/sent |\n|---|---|---|---|---|---|---|");
  for (const mbit of [4, 30]) for (const run of [1, 2]) for (const mode of ["none", "tls"]) {
    const c = spawn(process.execPath, [import.meta.filename, "relay", dir, mode], { stdio: ["ignore", "inherit", "inherit", "ipc"] });
    const [port] = await once(c, "message") as [number];
    const cpu = async () => { c.send("cpu"); return (await once(c, "message"))[0] as number; };
    const size = Math.round(mbit * 1e6 / 8 / 60), delays: number[] = []; let sent = 0;
    const dial = async (sid: string, role: string) => {
      const o = { port, host: "127.0.0.1" }, s: net.Socket = mode === "tls" ? tls.connect({ ...o, servername: "relay.test", ca: readFileSync(`${dir}/c`) }) : net.connect(o);
      s.setNoDelay(true);
      const iat = Math.floor(Date.now() / 1000), t = signJws("rd-ticket+jwt", { sid, role, dev: token(), aud: "r1", iat, exp: iat + 30, jti: token(16) }, privateKey), h = Buffer.alloc(6);
      h.write("RDR1"); h.writeUInt16LE(t.length, 4); s.write(Buffer.concat([h, Buffer.from(t)]));
      const [b] = await once(s, "data") as [Buffer]; if (b[0] !== 0 || b.length !== 1) throw new Error(`refused ${b[0]}`);
      return s;
    };
    const pairs = await Promise.all(Array.from({ length: N }, () => { const sid = token(16); return Promise.all([dial(sid, "host"), dial(sid, "viewer")]); }));
    const before = await cpu();
    await Promise.all(pairs.map(async ([h, v], i) => {
      let got = 0; const times: number[] = [];
      v.on("data", (d: Buffer) => { got += d.length; while (got >= size) { got -= size; delays.push(performance.now() - times.shift()!); v.write(Buffer.alloc(24)); } });
      h.on("data", () => {});
      const t0 = performance.now() + 50 + i / N * 1000 / 60;
      for (let k = 0; k < SECS * 60; k++) { await new Promise((r) => setTimeout(r, t0 + k * 1000 / 60 - performance.now())); times.push(performance.now()); h.write(Buffer.alloc(size, 0xa5)); sent++; }
    }));
    await new Promise((r) => setTimeout(r, 200));
    const used = (await cpu() - before) / (SECS * 1e4);
    delays.sort((a, b) => a - b);
    const q = (p: number) => delays[Math.floor(p * (delays.length - 1))]!.toFixed(2);
    console.log(`| ${mode} | ${mbit} | ${run} | ${q(.5)} | ${q(.95)} | ${used.toFixed(1)} | ${delays.length}/${sent} |`);
    for (const [h, v] of pairs) { h.destroy(); v.destroy(); }
    c.kill(); await once(c, "exit");
  }
  rmSync(dir, { recursive: true });
}

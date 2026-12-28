// THROWAWAY: node bench.ts   Runs the matrix and prints a Markdown table.
import { spawn, type ChildProcess } from "node:child_process";
import { once } from "node:events";
const dir = import.meta.dirname, secs = Number(process.env.SECS ?? 3);
let port = 47310;
type P = { c: ChildProcess; lines: string[]; until: (n: number) => Promise<void> };
function run(cmd: string, args: string[], env = {}): P {
  const c = spawn(cmd, args, { cwd: dir, stdio: ["ignore", "pipe", "inherit"], env: { ...process.env, ...env } });
  const lines: string[] = []; let buf = "";
  c.stdout!.on("data", (d) => { buf += d; const x = buf.split("\n"); buf = x.pop()!; lines.push(...x); c.emit("lines"); });
  return { c, lines, until: async (n) => { while (lines.length < n) { if (c.exitCode !== null) throw new Error(`${cmd} ${args} exited`); await once(c, "lines"); } } };
}
const done = async (p: P) => { if (p.c.exitCode === null) await once(p.c, "exit"); return JSON.parse(p.lines.at(-1)!); };
async function stats(r: P) { const n = r.lines.length + 1; r.c.kill("SIGUSR2"); await r.until(n); return JSON.parse(r.lines[n - 1]); }

console.log("| Path | Sessions | Mbit/s each | p50 ms | p95 ms | p99 ms | max ms | Relay CPU % of a core | Relay RSS MiB | Frames got/sent |\n|---|---|---|---|---|---|---|---|---|---|");
for (const mbit of [4, 30]) for (const n of (process.env.SESSIONS ?? "1,30").split(",").map(Number)) for (const path of ["direct", "node", "bun"]) {
  const p = String(port++), kind = path === "direct" ? "direct" : "relay";
  const relay = path === "direct" ? null : run(path, ["relay.ts", p]);
  await relay?.until(1);
  const args = [kind, p, String(n), String(mbit), String(secs)];
  const before = relay && await stats(relay), t0 = performance.now();
  const v = run("node", ["load.ts", "viewer", ...args]); await v.until(1);
  const h = run("node", ["load.ts", "host", ...args]);
  const r = await done(v);
  const after = relay && await stats(relay);
  const s = await done(h);
  relay?.c.kill();
  // Active time is `secs`; the idle second or two around it uses almost no CPU.
  const cpu = after ? ((after.cpuUs - before.cpuUs) / (secs * 1e6) * 100).toFixed(1) : "-";
  console.log(`| ${path} | ${n} | ${mbit} | ${r.p50} | ${r.p95} | ${r.p99} | ${r.max} | ${cpu} | ${after ? Math.round(after.rss / 1048576) : "-"} | ${r.frames}/${s.sent} |`);
}
console.log("\nViewer stops reading: KiB queued along the path");
for (const [path, hwm] of [["direct", ""], ["node", "65536"], ["node", "16384"], ["bun", "65536"]]) {
  const p = String(port++), kind = path === "direct" ? "direct" : "relay";
  const relay = path === "direct" ? null : run(path, ["relay.ts", p], { HWM: hwm });
  await relay?.until(1);
  const v = run("node", ["load.ts", "stall-viewer", kind, p]); await v.until(1);
  const h = run("node", ["load.ts", "stall-host", kind, p]);
  console.log(`- ${path} ${hwm}: ${(await done(h)).queuedKiB}`);
  v.c.kill(); relay?.c.kill();
}

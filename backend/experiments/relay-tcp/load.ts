// THROWAWAY: synthetic sessions. 60 frames/s each way of a real session: frames one way, 24-byte ACKs back.
// load.ts host|viewer <relay|direct> <port> <sessions> <mbit/s> <seconds>
// load.ts stall-host|stall-viewer <relay|direct> <port>
// Delay uses process.hrtime, one monotonic clock shared by processes on this Mac.
import net from "node:net";
const [mode, path, portS, sessS = "1", mbitS = "4", secS = "10"] = process.argv.slice(2);
const port = Number(portS), sessions = Number(sessS), mbit = Number(mbitS), secs = Number(secS);
const isHost = mode.endsWith("host");
const now = () => process.hrtime.bigint();

function open(i: number, cb: (s: net.Socket) => void) {
  if (path === "direct" && !isHost) return; // viewer listens instead, below
  const s = net.connect({ port, host: "127.0.0.1", noDelay: true }, () => {
    if (path === "relay") s.write(`s${i} ${isHost ? "host" : "viewer"}\n`);
    cb(s);
  });
  s.on("error", (e) => { console.error(mode, e.message); process.exit(1); });
}
function each(cb: (s: net.Socket, i: number) => void) {
  if (path === "direct" && !isHost) {
    let i = 0;
    net.createServer({ noDelay: true }, (s) => { s.on("error", () => {}); cb(s, i++); }).listen(port, "127.0.0.1", () => console.log("ready"));
  } else {
    for (let i = 0; i < sessions; i++) open(i, (s) => cb(s, i));
    console.log("ready");
  }
}

if (mode === "host") {
  const size = Math.round((mbit * 1e6) / 8 / 60);
  let sent = 0, blocked = 0;
  each((s, i) => {
    s.on("data", () => {});
    const start = now() + BigInt(Math.round((i / sessions) * 16_666_667)) + 500_000_000n;
    let k = 0;
    const tick = () => {
      if (k >= secs * 60) return;
      const f = Buffer.alloc(size, 0xa5);
      f.writeUInt32LE(size, 0);
      f.writeBigUInt64LE(now(), 4);
      if (!s.write(f)) blocked++;
      sent++; k++;
      setTimeout(tick, Math.max(0, Number(start + BigInt(k) * 16_666_667n - now()) / 1e6));
    };
    setTimeout(tick, Number(start - now()) / 1e6);
  });
  setTimeout(() => { console.log(JSON.stringify({ sent, blocked })); process.exit(0); }, secs * 1000 + 2500);
} else if (mode === "viewer") {
  const ack = Buffer.alloc(24), delays: number[] = [];
  let bytes = 0;
  each((s) => {
    let head = Buffer.alloc(0), left = 0, ts = 0n;
    s.on("data", (d: Buffer) => {
      bytes += d.length;
      while (d.length) {
        if (!left) {
          const need = 12 - head.length;
          head = Buffer.concat([head, d.subarray(0, need)]);
          d = d.subarray(need);
          if (head.length < 12) return;
          left = head.readUInt32LE(0) - 12; ts = head.readBigUInt64LE(4); head = Buffer.alloc(0);
        }
        const n = Math.min(left, d.length);
        left -= n; d = d.subarray(n);
        if (!left) { delays.push(Number(now() - ts) / 1e6); s.write(ack); }
      }
    });
  });
  setTimeout(() => {
    delays.sort((a, b) => a - b);
    const q = (p: number) => +(delays[Math.floor(p * (delays.length - 1))] ?? NaN).toFixed(3);
    console.log(JSON.stringify({ frames: delays.length, p50: q(0.5), p95: q(0.95), p99: q(0.99), max: q(1), bytes }));
    process.exit(0);
  }, secs * 1000 + 2300);
} else if (mode === "stall-viewer") {
  each((s) => s.pause()); // never reads: whatever the host manages to send is queued along the path
  setTimeout(() => process.exit(0), 5000);
} else if (mode === "stall-host") {
  each((s) => {
    const b = Buffer.alloc(16384);
    const push = () => { while (s.write(b)); };
    s.on("drain", push);
    push();
    setTimeout(() => { console.log(JSON.stringify({ queuedKiB: Math.round((s.bytesWritten - s.writableLength) / 1024) })); process.exit(0); }, 3000);
  });
}

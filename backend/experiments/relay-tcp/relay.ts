// THROWAWAY: measures a TCP relay in TypeScript. No tickets, no limits; never expose it to a network.
// Each side sends "<session> <role>\n" (role: host or viewer), then raw bytes flow both ways.
import net from "node:net";

const port = Number(process.argv[2] ?? 47300);
const HWM = Number(process.env.HWM ?? 65536);
const JOIN_TIMEOUT_MS = 8000;
const waiting = new Map<string, net.Socket>();

function join(a: net.Socket, b: net.Socket) {
  // pipe() stops reading one side while the other side is slow.
  a.pipe(b);
  b.pipe(a);
  const end = () => { a.destroy(); b.destroy(); };
  a.on("close", end);
  b.on("close", end);
}

const server = net.createServer({ noDelay: true, pauseOnConnect: false, highWaterMark: HWM }, (s) => {
  s.on("error", () => s.destroy());
  const timer = setTimeout(() => s.destroy(), JOIN_TIMEOUT_MS);
  let head = Buffer.alloc(0);
  const onData = (d: Buffer) => {
    head = Buffer.concat([head, d]);
    const nl = head.indexOf(10);
    if (nl < 0) { if (head.length > 128) s.destroy(); return; }
    s.off("data", onData);
    s.pause();
    if (nl + 1 < head.length) s.unshift(head.subarray(nl + 1));
    const [id, role] = head.subarray(0, nl).toString("latin1").split(" ");
    if (!id || (role !== "host" && role !== "viewer")) return void s.destroy();
    const mine = `${id} ${role}`, other = `${id} ${role === "host" ? "viewer" : "host"}`;
    const peer = waiting.get(other);
    if (peer) {
      waiting.delete(other);
      clearTimeout(timer);
      peer.emit("joined");
      join(peer, s);
    } else {
      if (waiting.has(mine)) return void s.destroy();
      waiting.set(mine, s);
      s.once("joined", () => clearTimeout(timer));
      s.once("close", () => { if (waiting.get(mine) === s) waiting.delete(mine); });
    }
  };
  s.on("data", onData);
});
server.listen(port, "127.0.0.1", () => console.log("ready"));
process.on("SIGUSR2", () => {
  const c = process.cpuUsage();
  console.log(JSON.stringify({ cpuUs: c.user + c.system, rss: process.memoryUsage().rss }));
});

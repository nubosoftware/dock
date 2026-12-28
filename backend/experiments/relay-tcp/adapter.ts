// THROWAWAY: lets the unchanged app use the relay.
// adapter.ts <viewer listen port> <relay port> <host port>
import net from "node:net";
const [listen, relay, host] = process.argv.slice(2).map(Number);
let n = 0;
const link = (a: net.Socket, b: net.Socket) => {
  a.pipe(b); b.pipe(a);
  for (const s of [a, b]) { s.on("error", () => {}); s.on("close", () => { a.destroy(); b.destroy(); }); }
};
net.createServer({ noDelay: true }, (viewer) => {
  const id = `app${process.pid}-${n++}`;
  const v = net.connect({ port: relay, host: "127.0.0.1", noDelay: true });
  const h = net.connect({ port: relay, host: "127.0.0.1", noDelay: true });
  v.write(`${id} viewer\n`); h.write(`${id} host\n`);
  link(viewer, v);
  link(net.connect({ port: host, host: "127.0.0.1", noDelay: true }), h);
}).listen(listen, "127.0.0.1", () => console.log("ready"));

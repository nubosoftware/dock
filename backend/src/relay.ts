// The relay: checks two tickets, joins two connections and forwards bytes it cannot read.
import type { KeyObject } from "node:crypto";
import net from "node:net";
import tls from "node:tls";
import { RateLimit } from "./limits.ts";
import { checkTicket } from "./ticket.ts";

export type RelayConfig = {
  id: string;
  ticketKey: KeyObject; // the control service's public key
  tls?: { cert: string | Buffer; key: string | Buffer }; // outer encryption, on top of the apps' own
  maxSessions?: number;
  helloMs?: number; // to send the ticket
  waitMs?: number; // for the other side to join
  now?: () => number;
  log?: (line: string) => void;
};
export const REPLY = { joined: 0, bad_ticket: 1, expired: 2, used: 3, peer_timeout: 4, busy: 5 } as const;
const MAX_TICKET = 2048, CLOSE_MS = 5000;

export function buildRelay(cfg: RelayConfig): { server: net.Server; stats: () => { waiting: number; sessions: number; connections: number }; close: () => Promise<void> } {
  const max = cfg.maxSessions ?? 500, now = cfg.now ?? (() => Math.floor(Date.now() / 1000)), log = cfg.log ?? (() => {});
  const waiting = new Map<string, { s: net.Socket; join: (peer: net.Socket) => void }>();
  const used = new Map<string, number>(); // ticket ID to the time it stops mattering
  const all = new Set<net.Socket>();
  const perIp = new RateLimit(40, 2);
  let sessions = 0;

  const refuse = (s: net.Socket, why: Exclude<keyof typeof REPLY, "joined">) => {
    s.removeAllListeners("data");
    s.resume(); // unread input would turn the close into a reset and lose the reply
    s.end(Buffer.from([REPLY[why]]));
    setTimeout(() => s.destroy(), 1000).unref();
  };

  function pair(a: net.Socket, b: net.Socket, sid: string) {
    sessions++;
    const start = performance.now();
    let open = 2;
    for (const [x, y] of [[a, b], [b, a]] as const) {
      x.write(Buffer.from([REPLY.joined]));
      x.on("close", (failed) => {
        // After a clean end, give the other side a moment to receive what is still on its way.
        if (failed) y.destroy(); else { y.end(); setTimeout(() => y.destroy(), CLOSE_MS).unref(); }
        if (--open) return;
        sessions--;
        log(JSON.stringify({ event: "session.ended", session: sid, seconds: Math.round((performance.now() - start) / 1000), bytes: a.bytesRead + b.bytesRead }));
      });
    }
    // pipe() stops reading one side while the other is slow, so nothing piles up here.
    a.pipe(b);
    b.pipe(a);
  }

  function hello(s: net.Socket, head: Buffer) {
    const why = (() => {
      const t = checkTicket(head.subarray(6).toString("latin1"), cfg.ticketKey, cfg.id, now());
      if (typeof t === "string") return t;
      if (used.has(t.jti)) return "used";
      if (sessions + waiting.size >= max && !waiting.has(`${t.sid} ${t.role === "host" ? "viewer" : "host"}`)) return "busy";
      used.set(t.jti, t.exp);
      return t;
    })();
    if (typeof why === "string") return refuse(s, why);
    const { sid, role } = why, mine = `${sid} ${role}`, peer = waiting.get(`${sid} ${role === "host" ? "viewer" : "host"}`);
    if (peer) return peer.join(s);
    if (waiting.has(mine)) return refuse(s, "used");
    const leave = () => { clearTimeout(timer); waiting.delete(mine); s.off("data", early); s.off("close", leave); };
    // Keep reading, so a side that gives up is noticed. Sending before the reply is not allowed.
    const early = () => { leave(); s.destroy(); };
    const timer = setTimeout(() => { leave(); refuse(s, "peer_timeout"); }, cfg.waitMs ?? 10_000);
    waiting.set(mine, { s, join: (other) => { leave(); pair(s, other, sid); } });
    s.on("data", early); s.on("close", leave);
    s.resume();
  }

  const onSocket = (s: net.Socket) => {
    s.setNoDelay(true);
    s.setKeepAlive(true, 10_000);
    let head = Buffer.alloc(0);
    const timer = setTimeout(() => s.destroy(), cfg.helloMs ?? 5000);
    s.on("close", () => clearTimeout(timer));
    const onData = (d: Buffer) => {
      head = Buffer.concat([head, d]);
      if (!"RDR1".startsWith(head.toString("latin1", 0, Math.min(4, head.length)))) return void s.destroy(); // not our protocol
      if (head.length < 6) return;
      const need = 6 + head.readUInt16LE(4);
      if (need > 6 + MAX_TICKET || head.length > need) return void s.destroy();
      if (head.length < need) return;
      clearTimeout(timer);
      s.off("data", onData);
      hello(s, head);
    };
    s.on("data", onData);
  };

  /** Runs on the raw connection, so it also covers clients that never finish the outer handshake. */
  const admit = (s: net.Socket) => {
    s.on("error", () => s.destroy());
    if (all.size >= max * 2 + 200 || !perIp.allow(s.remoteAddress ?? "")) return void s.destroy();
    all.add(s);
    s.on("close", () => all.delete(s));
  };
  let server: net.Server;
  if (cfg.tls) {
    server = tls.createServer({ ...cfg.tls, minVersion: "TLSv1.3", handshakeTimeout: cfg.helloMs ?? 5000 }, (s) => { s.on("error", () => s.destroy()); onSocket(s); });
    server.on("connection", admit);
    server.on("tlsClientError", (_e, s: net.Socket) => s.destroy());
  } else server = net.createServer((s) => { admit(s); if (!s.destroyed) onSocket(s); });

  const sweep = setInterval(() => { const t = now(); for (const [k, exp] of used) if (exp < t) used.delete(k); }, 30_000);
  sweep.unref();
  return {
    server, stats: () => ({ waiting: waiting.size, sessions, connections: all.size }),
    close: async () => { clearInterval(sweep); const c = new Promise((r) => server.close(r)); for (const s of all) s.destroy(); await c; },
  };
}

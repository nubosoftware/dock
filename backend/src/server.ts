import { createPublicKey } from "node:crypto";
import { createServer, type IncomingMessage } from "node:http";
import { WebSocketServer } from "ws";
import { Auth, HttpError, json } from "./auth.ts";
import { Channel } from "./channel.ts";
import { originOf, type Config } from "./config.ts";
import { Db } from "./db.ts";
import { RateLimit } from "./limits.ts";
import { page } from "./page.ts";

export function build(cfg: Config, now?: () => number) {
  const db = new Db(cfg.dbPath), channel = new Channel(cfg, db, now), auth = new Auth(cfg, db, (u) => channel.enrolled(u));
  const wss = new WebSocketServer({ noServer: true, maxPayload: 65536, perMessageDeflate: false });
  const upgrades = new RateLimit(60, 1);
  const ticketJwk = createPublicKey(cfg.ticketKey).export({ format: "jwk" });
  const ipOf = (req: IncomingMessage) => (cfg.trustProxy && String(req.headers["x-forwarded-for"] ?? "").split(",").at(-1)!.trim()) || req.socket.remoteAddress || "";

  const server = createServer({ requestTimeout: 15_000, headersTimeout: 10_000 }, async (req, res) => {
    const browser = !!req.headers.accept?.includes("text/html");
    try {
      const url = URL.parse(req.url ?? "", "http://x");
      if (!url) throw new HttpError(400, "bad_request");
      if (req.method === "GET" && url.pathname === "/healthz") return json(res, 200, { ok: true });
      if (req.method === "GET" && url.pathname === "/v1/ticket-key") return json(res, 200, ticketJwk);
      if (!await auth.handle(req, res, url, ipOf(req))) throw new HttpError(404, "not_found");
    } catch (e) {
      const known = e instanceof HttpError;
      if (!known) console.error("request failed:", e);
      if (res.headersSent) return void res.destroy();
      const status = known ? e.status : 500, code = known ? e.message : "internal";
      if (browser) page(res, status, "Something went wrong", `<p>Go back to the app and try again. (${code})</p>`);
      else json(res, status, { error: code });
    }
  });
  server.on("upgrade", (req, socket, head) => {
    socket.on("error", () => socket.destroy());
    if (req.url !== "/v1/ws") return void socket.end("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
    if (!upgrades.allow(ipOf(req))) return void socket.end("HTTP/1.1 429 Too Many Requests\r\nConnection: close\r\n\r\n");
    wss.handleUpgrade(req, socket, head, (ws) => channel.accept(ws, originOf(cfg, req)));
  });
  const clean = () => { if (db.purge(now?.() ?? Math.floor(Date.now() / 1000))) channel.refresh(); };
  clean();
  const timer = setInterval(clean, 3600_000);
  timer.unref();
  const close = async () => {
    clearInterval(timer);
    const closed = new Promise((r) => server.close(r));
    // Wait for the sockets, because their close handlers still write to the database.
    await Promise.all([...wss.clients].map((c) => new Promise((r) => { c.once("close", r); c.terminate(); })));
    server.closeAllConnections();
    await closed;
    db.close();
  };
  return { server, channel, db, close };
}

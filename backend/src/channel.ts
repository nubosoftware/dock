// The control channel: one WebSocket per online device.
import type { WebSocket } from "ws";
import { isToken, parseKey, signJws, token, verifyEs256 } from "./crypto.ts";
import type { Config } from "./config.ts";
import type { Db, Device, Join, Role } from "./db.ts";
import { Expiring, RateLimit } from "./limits.ts";
import { Policy, type Statement } from "./policy.ts";
import { checkVouch } from "./vouch.ts";

class Refuse extends Error { detail: string | undefined; constructor(code: string, detail?: string) { super(code); this.detail = detail; } }
type Msg = Record<string, unknown>;
type VouchFlow = { step: "started" | "accepted" | "revealed" | "approved"; device: string; host: string; approver: string | null };
const TICKET_LIFE = 30, MAX_STATEMENTS = 10_000;
const text = (v: unknown, max: number) => {
  const s = typeof v === "string" ? v.replace(/[\p{C}]/gu, "").trim() : "";
  if (!s || s.length > max) throw new Refuse("bad_request");
  return s;
};
const role = (v: unknown): Role => { if (v === "user" || v === "host") return v; throw new Refuse("bad_request"); };

export class Channel {
  private cfg: Config;
  private db: Db;
  private online = new Map<string, WebSocket>();
  private policies = new Map<string, Policy>();
  private sessions = new Expiring<{ viewer: string; host: string }>(60);
  private vouches = new Expiring<VouchFlow>(300);
  private limit = new RateLimit(60, 5);
  private now: () => number;
  authTimeoutMs = 10_000;

  constructor(cfg: Config, db: Db, now = () => Math.floor(Date.now() / 1000)) { this.cfg = cfg; this.db = db; this.now = now; }

  /** `origin` is the address that this computer connected to, and has to sign. */
  accept(ws: WebSocket, origin = this.cfg.publicUrl) {
    const nonce = token();
    let me: string | null = null, seen = performance.now();
    const timer = setTimeout(() => ws.close(4001, "unauthorized"), this.authTimeoutMs);
    const ping = setInterval(() => { if (performance.now() - seen > 45_000) ws.terminate(); else ws.ping(); }, 20_000);
    ws.on("pong", () => { seen = performance.now(); });
    ws.on("error", () => ws.terminate());
    ws.on("close", () => {
      clearTimeout(timer); clearInterval(ping);
      if (!me || this.online.get(me) !== ws) return;
      this.online.delete(me);
      this.db.run("UPDATE devices SET last_seen=? WHERE id=?", this.now(), me);
      this.presenceChanged(me);
    });
    ws.on("message", (data, binary) => {
      if (ws.readyState !== ws.OPEN) return;
      seen = performance.now();
      let m: Msg;
      try { m = JSON.parse(binary ? "" : String(data)); if (!m || typeof m !== "object" || Array.isArray(m)) throw 0; } catch { return ws.close(4002, "bad_request"); }
      if (!me) {
        const d = m.type === "auth" && typeof m.device === "string" ? this.db.device(m.device) : undefined;
        if (!d || !verifyEs256(parseKey(d.public_key)!.key, `rd-ws-auth-v1\0${origin}\0${nonce}`, m.sig)) return ws.close(4001, "unauthorized");
        if (d.revoked) return ws.close(4003, "revoked");
        if (d.left_at) return ws.close(4001, "unauthorized"); // signed out; enrolling again brings it back
        clearTimeout(timer);
        me = d.id;
        const old = this.online.get(me);
        this.online.set(me, ws);
        old?.close(4000, "replaced");
        this.db.run("UPDATE devices SET last_seen=? WHERE id=?", this.now(), me);
        // Includes revoked devices, so a computer that was offline still drops them from its trusted list.
        const gone = this.db.all<Device>("SELECT * FROM devices WHERE user_id=? AND revoked IS NOT NULL", d.user_id);
        this.send(ws, { type: "ready", device: d.id, user: d.user_id, revoked: gone.map((x) => x.id), revoked_with_vouched: gone.filter((x) => x.revoked_vouched).map((x) => x.id) });
        for (const o of this.db.orgsOf(me, "host")) this.sendOrgState(me, o.id);
        if (!old) this.presenceChanged(me);
        return;
      }
      const id = typeof m.id === "string" || typeof m.id === "number" ? m.id : null;
      try {
        if (!this.limit.allow(me)) throw new Refuse("rate_limited");
        const d = this.db.device(me);
        if (!d || d.revoked) return ws.close(4003, "revoked");
        this.send(ws, { ...this.handle(d, m), id, type: "ok" });
        if (m.type === "device.leave") ws.close(1000, "left");
      } catch (e) {
        if (!(e instanceof Refuse)) console.error("control message failed:", e);
        this.send(ws, { id, type: "error", error: e instanceof Refuse ? e.message : "internal", ...(e instanceof Refuse && e.detail ? { detail: e.detail } : {}) });
      }
    });
    this.send(ws, { type: "challenge", nonce });
  }

  private send(ws: WebSocket | undefined, m: object) {
    if (!ws || ws.readyState !== ws.OPEN) return;
    if (ws.bufferedAmount > 4 << 20) return ws.terminate(); // not reading
    ws.send(JSON.stringify(m));
  }
  private push(device: string, m: object) { this.send(this.online.get(device), m); }

  private handle(d: Device, m: Msg): object {
    switch (m.type) {
      case "devices.list": return { devices: this.visible(d) };
      case "device.revoke": return this.revoke(d, m);
      case "device.leave": return this.leave(d);
      case "access.publish": return this.publish(d, m);
      case "access.ask": return this.ask(d, m);
      case "access.cancel": return this.cancelAsk(d, m);
      case "access.decline": return this.decline(d, m);
      case "connect": return this.connect(d, m);
      case "vouch.start": case "vouch.accept": case "vouch.reveal": case "vouch.approve": case "vouch.result": case "vouch.cancel": return this.vouch(d, m);
      case "session.reject": {
        const s = typeof m.session === "string" ? this.sessions.get(m.session) : undefined;
        if (!s || s.host !== d.id) throw new Refuse("not_found");
        this.sessions.delete(m.session as string);
        this.push(s.viewer, { type: "session.rejected", session: m.session, error: text(m.error, 32) });
        return {};
      }
      case "session.signal": {
        const s = typeof m.session === "string" ? this.sessions.get(m.session) : undefined;
        if (!s || (s.viewer !== d.id && s.host !== d.id)) throw new Refuse("not_found");
        if (!m.data || typeof m.data !== "object" || Array.isArray(m.data) || Buffer.byteLength(JSON.stringify(m.data)) > 32 * 1024) throw new Refuse("bad_request");
        this.push(s.viewer === d.id ? s.host : s.viewer, { type: "session.signal", session: m.session, data: m.data });
        return {};
      }
      case "org.create": return this.orgCreate(d, m);
      case "org.list": return { orgs: (["user", "host"] as const).flatMap((r) => this.db.orgsOf(d.id, r).map((o) => ({ org: o.id, name: o.name, role: r, admin: this.policy(o.id).isAdmin(d.id, this.now()) }))) };
      case "org.get": return this.orgGet(d, m);
      case "org.join": return this.orgJoin(d, m);
      case "org.leave": return this.orgLeave(d, m);
      case "invite.create": return this.inviteCreate(d, m);
      case "statements.put": return this.statementsPut(d, m);
      default: throw new Refuse("bad_request");
    }
  }

  // --- devices ---

  private policy(org: string): Policy {
    let p = this.policies.get(org);
    if (!p) {
      const root = this.db.org(org)!.root_key;
      try { p = Policy.load(root, this.db.statements(org), this.now()); }
      catch (e) { console.error(`organization ${org} denied, its statements do not load:`, e); p = new Policy(root); } // allows nobody
      this.policies.set(org, p);
    }
    return p;
  }

  private visible(d: Device) {
    const out = new Map<string, { device: Device; own: boolean; orgs: string[] }>();
    for (const x of this.db.devicesOf(d.user_id)) out.set(x.id, { device: x, own: true, orgs: [] });
    for (const o of this.db.orgsOf(d.id, "user")) for (const h of this.policy(o.id).hostsFor(d.id, this.now())) {
      const x = this.db.active(h);
      if (!x || !x.can_host || !this.db.joined(o.id, h, "host")) continue;
      const e = out.get(h) ?? { device: x, own: x.user_id === d.user_id, orgs: [] };
      e.orgs.push(o.id); out.set(h, e);
    }
    const allowing = this.db.allowing(d.id), requests = this.db.requests(d.id, this.now());
    return [...out.values()].map(({ device: x, own, orgs }) => ({
      allows_me: allowing.has(x.id), host_state: own ? x.host_state : null,
      asks_me: requests.some((r) => r.viewer === x.id && !r.declined),
      asked: requests.some((r) => r.host === x.id && !r.declined), ask_declined: requests.some((r) => r.host === x.id && !!r.declined),
      device: x.id, key: x.public_key, name: x.name, platform: x.platform, can_host: !!x.can_host, online: this.online.has(x.id), last_seen: x.last_seen, own, orgs,
    }));
  }

  /** Tells everyone who can see this device to list again. */
  private presenceChanged(device: string) {
    const d = this.db.device(device);
    if (!d) return;
    const to = new Set(this.db.devicesOf(d.user_id).map((x) => x.id));
    for (const o of this.db.orgsOf(device, "host")) for (const v of this.policy(o.id).viewersOf(device, this.now())) to.add(v);
    to.delete(device);
    for (const t of to) this.push(t, { type: "devices.changed" });
  }
  enrolled(user: string) { for (const x of this.db.devicesOf(user)) this.push(x.id, { type: "devices.changed" }); }

  private revoke(d: Device, m: Msg) {
    const x = typeof m.device === "string" ? this.db.device(m.device) : undefined;
    const vouched = m.with_vouched === true;
    if (!x || x.user_id !== d.user_id || x.revoked) throw new Refuse("not_found");
    this.db.tx(() => {
      this.db.run("UPDATE devices SET revoked=?, revoked_vouched=?, host_state=NULL WHERE id=?", this.now(), vouched ? 1 : 0, x.id);
      this.db.run("DELETE FROM access WHERE host=?1 OR viewer=?1", x.id);
      this.db.run("DELETE FROM access_requests WHERE host=?1 OR viewer=?1", x.id);
      this.db.audit(this.now(), "device.revoked", { user: d.user_id, device: d.id, target: x.id });
    });
    this.presenceChanged(x.id);
    // The user's other computers must drop it from their own trusted lists.
    for (const o of this.db.devicesOf(d.user_id)) this.push(o.id, { type: "device.revoked", device: x.id, with_vouched: vouched });
    this.online.get(x.id)?.close(4003, "revoked");
    return {};
  }

  /** Signing out. Unlike revoking, the same key can enroll again. The caller closes the connection. */
  private leave(d: Device) {
    const now = this.now();
    this.db.tx(() => {
      this.db.run("UPDATE devices SET left_at=?, last_seen=? WHERE id=?", now, now, d.id);
      // Declined ones stay, so that signing in again is no way around the pause.
      this.db.run("DELETE FROM access_requests WHERE (host=?1 OR viewer=?1) AND declined IS NULL", d.id);
      this.db.audit(now, "device.left", { user: d.user_id, device: d.id });
    });
    this.online.delete(d.id);
    this.presenceChanged(d.id);
    return {};
  }

  // --- who may control whom: only for display, never checked by `connect` ---

  private publish(d: Device, m: Msg) {
    const now = this.now(), { state, viewers } = m;
    if (state !== "ready" && state !== "needs_setup" && state !== "off") throw new Refuse("bad_request");
    if (!Array.isArray(viewers) || viewers.length > 100 || viewers.some((v) => typeof v !== "string")) throw new Refuse("bad_request");
    const own = new Set(this.db.devicesOf(d.user_id).map((x) => x.id));
    const next = new Set((viewers as string[]).filter((v) => v !== d.id && own.has(v))), before = new Set(this.db.viewersOf(d.id));
    const answered = this.db.requests(d.id, now).filter((r) => r.host === d.id && next.has(r.viewer));
    const same = d.host_state === state && next.size === before.size && [...next].every((v) => before.has(v));
    if (same && !answered.length) return {};
    this.db.tx(() => {
      this.db.run("UPDATE devices SET host_state=? WHERE id=?", state, d.id);
      this.db.run("DELETE FROM access WHERE host=?", d.id);
      for (const v of next) this.db.run("INSERT INTO access VALUES (?,?)", d.id, v);
      for (const r of answered) this.db.run("DELETE FROM access_requests WHERE host=? AND viewer=?", d.id, r.viewer);
      this.db.audit(now, "access.published", { user: d.user_id, device: d.id, target: `${state}, ${next.size} allowed` });
    });
    for (const x of own) if (x !== d.id) this.push(x, { type: "devices.changed" });
    return {};
  }

  private ask(d: Device, m: Msg) {
    const now = this.now(), h = this.db.active(m.host);
    if (m.host === d.id) throw new Refuse("bad_request");
    if (!h || !h.can_host || h.user_id !== d.user_id) throw new Refuse("not_found");
    if (this.db.requests(d.id, now).some((r) => r.host === h.id && r.declined)) throw new Refuse("rate_limited");
    this.db.run("INSERT INTO access_requests VALUES (?,?,?,NULL) ON CONFLICT DO UPDATE SET asked=excluded.asked, declined=NULL", h.id, d.id, now);
    this.db.audit(now, "access.asked", { user: d.user_id, device: d.id, target: h.id });
    this.requestChanged(h.id, d.id);
    return {};
  }

  // Taking back or declining what is no longer waiting is fine: both sides may act at the same moment.
  private cancelAsk(d: Device, m: Msg) {
    if (typeof m.host !== "string") throw new Refuse("bad_request");
    if (this.db.run("DELETE FROM access_requests WHERE host=? AND viewer=? AND declined IS NULL", m.host, d.id)) this.requestChanged(m.host, d.id);
    return {};
  }

  private decline(d: Device, m: Msg) {
    const now = this.now(), viewer = m.device;
    if (typeof viewer !== "string") throw new Refuse("bad_request");
    if (!this.db.requests(d.id, now).some((r) => r.host === d.id && r.viewer === viewer && !r.declined)) return {};
    this.db.run("UPDATE access_requests SET declined=? WHERE host=? AND viewer=?", now, d.id, viewer);
    this.db.audit(now, "access.declined", { user: d.user_id, device: d.id, target: viewer });
    this.requestChanged(d.id, viewer);
    return {};
  }
  private requestChanged(host: string, viewer: string) { for (const x of [host, viewer]) this.push(x, { type: "devices.changed" }); }

  private connect(d: Device, m: Msg) {
    const h = this.db.active(m.host), now = this.now();
    const purpose = m.purpose ?? "control";
    if (m.host === d.id || (purpose !== "control" && purpose !== "pair")) throw new Refuse("bad_request");
    let statements: { org: string; statements: string[] }[] = [];
    if (h) for (const o of this.db.orgsOf(d.id, "user")) {
      const c = this.db.joined(o.id, h.id, "host") && this.policy(o.id).chain(d.id, h.id, now);
      if (c) statements.push({ org: o.id, statements: c });
    }
    // Owning both devices is enough to ask. The host still decides from its own trusted list.
    if (!h || !h.can_host || (h.user_id !== d.user_id && (purpose === "pair" || !statements.length))) {
      this.db.audit(now, "connect.refused", { user: d.user_id, device: d.id, target: h?.id });
      throw new Refuse("not_found");
    }
    if (!this.online.has(h.id)) throw new Refuse("offline");
    const session = token(16), relays = this.cfg.relays, relay = relays[Math.floor(Math.random() * relays.length)];
    if (!this.sessions.set(session, { viewer: d.id, host: h.id })) throw new Refuse("busy");
    const offer = (dev: Device, peer: Device, r: "host" | "viewer") => ({
      session, purpose, role: r, stun: this.cfg.stun, peer: peer.id, peer_key: peer.public_key, peer_name: peer.name,
      relay: relay ? { ...relay, ticket: signJws("rd-ticket+jwt", { sid: session, dev: dev.id, role: r, aud: relay.id, iat: now, exp: now + TICKET_LIFE, jti: token(16), ...(r === "viewer" ? { acct: d.user_id } : {}) }, this.cfg.ticketKey) } : null,
    });
    this.db.audit(now, purpose === "pair" ? "pair.offered" : "connect.offered", { user: d.user_id, device: d.id, target: h.id, org: statements[0]?.org });
    this.push(h.id, { type: "session.offer", ...offer(h, d, "host"), organizations: purpose === "pair" ? [] : statements });
    return offer(d, h, "viewer");
  }

  // --- approving a new viewer ---

  /** Passes messages between the new viewer, an approving viewer and the host, in one fixed order. */
  private vouch(d: Device, m: Msg) {
    const now = this.now();
    if (m.type === "vouch.start") {
      const h = this.db.active(m.host);
      if (!isToken(m.commit, 43, 43) || m.host === d.id) throw new Refuse("bad_request");
      if (!h || !h.can_host || h.user_id !== d.user_id) throw new Refuse("not_found");
      if (!this.online.has(h.id)) throw new Refuse("offline");
      const others = this.db.devicesOf(d.user_id).filter((x) => x.id !== d.id && x.id !== h.id && this.online.has(x.id));
      if (!others.length) throw new Refuse("no_approver");
      const vouch = token(16);
      if (!this.vouches.set(vouch, { step: "started", device: d.id, host: h.id, approver: null })) throw new Refuse("busy");
      for (const x of others) this.push(x.id, { type: "vouch.requested", vouch, device: d.id, name: d.name, host: h.id, commit: m.commit });
      return { vouch };
    }
    const id = typeof m.vouch === "string" ? m.vouch : "", v = this.vouches.get(id);
    if (!v || this.db.active(v.device)?.user_id !== d.user_id) throw new Refuse("not_found");
    const at = (step: VouchFlow["step"], who: string | null) => { if (v.step !== step || who !== d.id) throw new Refuse("not_found"); };
    const finish = (error: string | null) => {
      this.vouches.delete(id);
      for (const x of new Set([v.device, v.approver, v.step === "approved" ? v.host : null])) if (x && x !== d.id) this.push(x, { type: "vouch.finished", vouch: id, error });
    };
    switch (m.type) {
      case "vouch.accept":
        if (v.step !== "started" || d.id === v.device || d.id === v.host) throw new Refuse("not_found");
        if (!isToken(m.nonce, 43, 43) || parseKey(m.host_key)?.id !== v.host) throw new Refuse("bad_request");
        v.step = "accepted"; v.approver = d.id;
        this.push(v.device, { type: "vouch.accepted", vouch: id, approver: d.id, name: d.name, host_key: m.host_key, nonce: m.nonce });
        return {};
      case "vouch.reveal":
        at("accepted", v.device);
        if (!isToken(m.nonce, 43, 43)) throw new Refuse("bad_request");
        v.step = "revealed";
        this.push(v.approver!, { type: "vouch.revealed", vouch: id, key: d.public_key, nonce: m.nonce });
        return {};
      case "vouch.approve": {
        at("revealed", v.approver);
        const s = checkVouch(m.statement, d.public_key, now);
        if (!s || s.device !== v.device || s.host !== v.host) throw new Refuse("bad_statement");
        if (!this.online.has(v.host)) throw new Refuse("offline");
        v.step = "approved";
        this.db.audit(now, "vouch.approved", { user: d.user_id, device: d.id, target: v.device });
        this.push(v.host, { type: "vouch.deliver", vouch: id, statement: m.statement });
        return {};
      }
      case "vouch.result":
        at("approved", v.host);
        finish(m.error == null ? null : text(m.error, 32));
        return {};
      default: // vouch.cancel
        if (v.step === "approved" || (d.id !== v.device && d.id !== v.approver)) throw new Refuse("not_found");
        finish("cancelled");
        return {};
    }
  }

  // --- organizations ---

  private orgAs(d: Device, m: Msg, admin: boolean) {
    const o = typeof m.org === "string" ? this.db.org(m.org) : undefined;
    if (!o || (admin && !this.policy(o.id).isAdmin(d.id, this.now()))) throw new Refuse("not_found");
    return o;
  }
  private save(org: string, s: Statement) {
    if (s.type === "revocations") this.db.run("DELETE FROM statements WHERE org_id=? AND type='revocations'", org);
    this.db.run("INSERT INTO statements VALUES (?,?,?,?,?)", org, s.jti, s.type, Number.isFinite(s.exp) ? s.exp : null, s.jws);
  }
  private addJoin(org: string, device: string, r: Role, lookup: string | null, proof: string | null) {
    this.db.run("INSERT INTO org_joins VALUES (?,?,?,?,?,?) ON CONFLICT DO UPDATE SET lookup=excluded.lookup, proof=excluded.proof", org, device, r, lookup, proof, this.now());
  }
  private notifyAdmins(org: string) {
    for (const j of this.db.all<Join>("SELECT * FROM org_joins WHERE org_id=? AND role='user'", org))
      if (this.policy(org).isAdmin(j.device_id, this.now())) this.push(j.device_id, { type: "org.changed", org });
  }
  private sendOrgState(device: string, org: string) {
    this.push(device, { type: "org.state", org, revocations: this.policy(org).revocationList() });
  }

  private orgCreate(d: Device, m: Msg) {
    const root = parseKey(m.root_key), name = text(m.name, 64);
    if (!root) throw new Refuse("bad_request");
    if (this.db.org(root.id)) throw new Refuse("exists");
    if (this.db.orgsOf(d.id, "user").length >= 20) throw new Refuse("too_many");
    const p = new Policy(root.spki), s = p.add(m.admin, this.now());
    if (typeof s === "string") throw new Refuse("bad_statement", s);
    if (!p.isAdmin(d.id, this.now())) throw new Refuse("bad_statement", "must name this device as admin");
    this.db.tx(() => {
      this.db.run("INSERT INTO orgs VALUES (?,?,?,?)", root.id, root.spki, name, this.now());
      this.save(root.id, s);
      this.addJoin(root.id, d.id, "user", null, null);
      this.db.audit(this.now(), "org.created", { user: d.user_id, device: d.id, org: root.id });
    });
    this.policies.set(root.id, p);
    return { org: root.id };
  }

  private orgGet(d: Device, m: Msg) {
    const o = this.orgAs(d, m, true);
    const joins = this.db.all<Join & Device>("SELECT j.role, j.lookup, j.proof, d.* FROM org_joins j JOIN devices d ON d.id=j.device_id WHERE j.org_id=? AND d.revoked IS NULL AND d.left_at IS NULL", o.id);
    return {
      org: o.id, name: o.name, root_key: o.root_key, statements: this.db.statements(o.id).map((s) => s.jws),
      joined: joins.map((j) => ({ device: j.id, key: j.public_key, user: j.user_id, name: j.name, role: j.role, online: this.online.has(j.id), lookup: j.lookup, proof: j.proof })),
    };
  }

  private inviteCreate(d: Device, m: Msg) {
    const o = this.orgAs(d, m, true), r = role(m.role), ttl = m.ttl ?? 86400;
    if (!isToken(m.lookup, 43, 43) || !Number.isSafeInteger(ttl) || (ttl as number) < 60 || (ttl as number) > 7 * 86400) throw new Refuse("bad_request");
    if (this.db.get("SELECT 1 FROM org_invites WHERE lookup=?", m.lookup)) throw new Refuse("exists");
    if (this.db.get<{ n: number }>("SELECT count(*) n FROM org_invites WHERE org_id=?", o.id)!.n >= 1000) throw new Refuse("too_many");
    this.db.run("INSERT INTO org_invites VALUES (?,?,?,?)", m.lookup, o.id, r, this.now() + (ttl as number));
    return {};
  }

  private orgJoin(d: Device, m: Msg) {
    const r = role(m.role);
    if (!isToken(m.lookup, 43, 43) || !isToken(m.proof, 43, 43)) throw new Refuse("bad_request");
    const lookup = m.lookup, proof = m.proof;
    const i = this.db.get<{ org_id: string }>("SELECT org_id FROM org_invites WHERE lookup=? AND role=? AND expires>?", lookup, r, this.now());
    if (!i) throw new Refuse("not_found");
    if (r === "host" && !d.can_host) throw new Refuse("bad_request");
    this.db.tx(() => {
      this.db.run("DELETE FROM org_invites WHERE lookup=?", lookup);
      this.addJoin(i.org_id, d.id, r, lookup, proof);
      this.db.audit(this.now(), `org.joined_as_${r}`, { user: d.user_id, device: d.id, org: i.org_id });
    });
    this.notifyAdmins(i.org_id);
    const o = this.db.org(i.org_id)!;
    return { org: o.id, name: o.name, root_key: o.root_key, revocations: this.policy(o.id).revocationList() };
  }

  private orgLeave(d: Device, m: Msg) {
    const o = this.orgAs(d, m, false), r = role(m.role);
    if (!this.db.joined(o.id, d.id, r)) throw new Refuse("not_found");
    const viewers = r === "host" ? this.policy(o.id).viewersOf(d.id, this.now()) : [];
    this.db.run("DELETE FROM org_joins WHERE org_id=? AND device_id=? AND role=?", o.id, d.id, r);
    this.db.audit(this.now(), "org.left", { user: d.user_id, device: d.id, org: o.id });
    for (const v of viewers) this.push(v, { type: "devices.changed" });
    this.notifyAdmins(o.id);
    return {};
  }

  private statementsPut(d: Device, m: Msg) {
    const o = this.orgAs(d, m, false), before = this.policy(o.id), next = before.clone(), now = this.now();
    if (!Array.isArray(m.statements) || !m.statements.length || m.statements.length > 100) throw new Refuse("bad_request");
    const added: Statement[] = [];
    for (const [i, jws] of m.statements.entries()) {
      const s = next.add(jws, now);
      if (typeof s === "string") throw new Refuse("bad_statement", `${i}: ${s}`);
      if (s.exp <= now) throw new Refuse("bad_statement", `${i}: expired`);
      if (s.type === "member_device" && (!this.db.joined(o.id, s.device, "user") || this.db.device(s.device)?.user_id !== s.user)) throw new Refuse("bad_statement", `${i}: device has not joined as this user`);
      if (s.type === "grant" && !this.db.joined(o.id, s.host, "host")) throw new Refuse("bad_statement", `${i}: host has not joined`);
      added.push(s);
    }
    // After the change the sender must be an admin, or have been one before (an admin may revoke itself).
    // A new device holding the recovery key qualifies by adding its own admin statement.
    if (!next.isAdmin(d.id, now) && !before.isAdmin(d.id, now)) throw new Refuse("not_found");
    if (this.db.get<{ n: number }>("SELECT count(*) n FROM statements WHERE org_id=?", o.id)!.n + added.length > MAX_STATEMENTS) throw new Refuse("too_many");
    this.db.tx(() => {
      for (const s of added) {
        this.save(o.id, s);
        this.db.audit(now, `statement.${s.type}`, { user: d.user_id, device: d.id, org: o.id, target: s.jti });
      }
      if (added.some((s) => s.type === "admin" && s.device === d.id) && !this.db.joined(o.id, d.id, "user")) this.addJoin(o.id, d.id, "user", null, null);
    });
    this.policies.set(o.id, next);
    const revoked = added.some((s) => s.type === "revocations");
    for (const j of this.db.all<Join>("SELECT * FROM org_joins WHERE org_id=?", o.id)) {
      if (revoked && j.role === "host") this.sendOrgState(j.device_id, o.id);
      if (j.role === "user" && j.device_id !== d.id) this.push(j.device_id, { type: "devices.changed" });
    }
    this.notifyAdmins(o.id);
    return {};
  }

  /** Forgets cached policies, so purged statements also leave memory. */
  refresh() { this.policies.clear(); }
}

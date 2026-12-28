import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { DatabaseSync, type SQLInputValue } from "node:sqlite";
import { token } from "./crypto.ts";

export type Device = { id: string; user_id: string; public_key: string; name: string; platform: string; can_host: number; created: number; last_seen: number; revoked: number | null; revoked_vouched: number };
export type Role = "user" | "host";
export type Join = { org_id: string; device_id: string; role: Role; lookup: string | null; proof: string | null; created: number };
export type Org = { id: string; root_key: string; name: string; created: number };

const SCHEMA = `
CREATE TABLE users (id TEXT PRIMARY KEY, created INTEGER NOT NULL) STRICT;
CREATE TABLE identities (issuer TEXT NOT NULL, subject TEXT NOT NULL, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, PRIMARY KEY (issuer, subject)) STRICT;
CREATE TABLE devices (id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, public_key TEXT NOT NULL,
  name TEXT NOT NULL, platform TEXT NOT NULL, can_host INTEGER NOT NULL, created INTEGER NOT NULL, last_seen INTEGER NOT NULL, revoked INTEGER) STRICT;
CREATE INDEX devices_user ON devices(user_id);
CREATE TABLE orgs (id TEXT PRIMARY KEY, root_key TEXT NOT NULL, name TEXT NOT NULL, created INTEGER NOT NULL) STRICT;
CREATE TABLE org_invites (lookup TEXT PRIMARY KEY, org_id TEXT NOT NULL REFERENCES orgs(id) ON DELETE CASCADE, role TEXT NOT NULL, expires INTEGER NOT NULL) STRICT;
CREATE TABLE org_joins (org_id TEXT NOT NULL REFERENCES orgs(id) ON DELETE CASCADE, device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  role TEXT NOT NULL, lookup TEXT, proof TEXT, created INTEGER NOT NULL, PRIMARY KEY (org_id, device_id, role)) STRICT;
CREATE INDEX org_joins_device ON org_joins(device_id);
CREATE TABLE statements (org_id TEXT NOT NULL REFERENCES orgs(id) ON DELETE CASCADE, jti TEXT NOT NULL, type TEXT NOT NULL, exp INTEGER, jws TEXT NOT NULL, PRIMARY KEY (org_id, jti)) STRICT;
CREATE TABLE audit_events (id INTEGER PRIMARY KEY, time INTEGER NOT NULL, user_id TEXT, device_id TEXT, org_id TEXT, event TEXT NOT NULL, target TEXT) STRICT;
CREATE INDEX audit_time ON audit_events(time);
`;

export class Db {
  private db: DatabaseSync;
  constructor(path: string) {
    if (path !== ":memory:") mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    this.db = new DatabaseSync(path);
    this.db.exec("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=2000;");
    const { user_version: v } = this.get<{ user_version: number }>("PRAGMA user_version")!;
    if (v === 0) this.tx(() => this.db.exec(SCHEMA + "PRAGMA user_version=1;"));
    if (v <= 1) this.tx(() => this.db.exec("ALTER TABLE devices ADD COLUMN revoked_vouched INTEGER NOT NULL DEFAULT 0; PRAGMA user_version=2;"));
    else if (v !== 2) throw new Error(`database version ${v} is newer than this program`);
  }
  close() { this.db.close(); }
  get<T>(sql: string, ...a: SQLInputValue[]) { return this.db.prepare(sql).get(...a) as T | undefined; }
  all<T>(sql: string, ...a: SQLInputValue[]) { return this.db.prepare(sql).all(...a) as T[]; }
  run(sql: string, ...a: SQLInputValue[]) { return Number(this.db.prepare(sql).run(...a).changes); }
  tx<T>(f: () => T): T {
    this.db.exec("BEGIN IMMEDIATE");
    try { const r = f(); this.db.exec("COMMIT"); return r; } catch (e) { this.db.exec("ROLLBACK"); throw e; }
  }

  findUser(issuer: string, subject: string) {
    return this.get<{ user_id: string }>("SELECT user_id FROM identities WHERE issuer=? AND subject=?", issuer, subject)?.user_id;
  }
  createUser(issuer: string, subject: string, now: number): string {
    const id = token(16);
    this.tx(() => {
      this.run("INSERT INTO users VALUES (?,?)", id, now);
      this.run("INSERT INTO identities VALUES (?,?,?)", issuer, subject, id);
    });
    return id;
  }
  device(id: string) { return this.get<Device>("SELECT * FROM devices WHERE id=?", id); }
  devicesOf(user: string) { return this.all<Device>("SELECT * FROM devices WHERE user_id=? AND revoked IS NULL ORDER BY name, id", user); }
  org(id: string) { return this.get<Org>("SELECT * FROM orgs WHERE id=?", id); }
  joined(org: string, device: string, role: Role) {
    return this.get<Join>("SELECT * FROM org_joins WHERE org_id=? AND device_id=? AND role=?", org, device, role);
  }
  orgsOf(device: string, role: Role) {
    return this.all<Org>("SELECT o.* FROM orgs o JOIN org_joins j ON j.org_id=o.id WHERE j.device_id=? AND j.role=?", device, role);
  }
  statements(org: string) { return this.all<{ type: string; jws: string }>("SELECT type, jws FROM statements WHERE org_id=?", org); }

  audit(now: number, event: string, a: { user?: string; device?: string; org?: string; target?: string }) {
    this.run("INSERT INTO audit_events (time,user_id,device_id,org_id,event,target) VALUES (?,?,?,?,?,?)",
      now, a.user ?? null, a.device ?? null, a.org ?? null, event, a.target ?? null);
  }
  /** Admin statements stay: an older revocation list may need one to verify its signer. */
  purge(now: number) {
    this.run("DELETE FROM audit_events WHERE time<?", now - 90 * 86400);
    this.run("DELETE FROM org_invites WHERE expires<?", now);
    return this.run("DELETE FROM statements WHERE type IN ('member_device','grant') AND exp<?", now);
  }
}

// Who may control whom, and asking for it. First against a small server in this file that follows the backend's PROTOCOL.md,
// then against its real dev server if that is there and knows about access. Keys are throwaway.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; var broken = false; func load() throws -> Data? { d }; func save(_ x: Data) throws { if broken { throw Failure("full") }; d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }

/// What the server keeps, and what it answers.
final class Hub {
  var macs: [Mac] = [], lists: [String: (String, [String])] = [:], asks = Set<String>(), noes = Set<String>(), old = false, away = Set<String>(), log: [String] = [], refuse: String?, quiet: String?, names: [String: String] = [:]
  func name(_ id: String) -> String { macs.first { $0.id == id }!.name }
  func list(_ me: String) -> [AccountDevice] { macs.filter { $0.id != me }.map { m in
    var d: [String: Any] = ["device": m.id, "key": base64url(m.trust.identity.spki), "name": names[m.id] ?? m.name, "own": true, "can_host": true, "online": !away.contains(m.id)]
    if !old { d["allows_me"] = lists[m.id]?.1.contains(me) ?? false; d["host_state"] = lists[m.id]?.0 ?? NSNull(); d["asks_me"] = asks.contains(m.id + me); d["asked"] = asks.contains(me + m.id); d["ask_declined"] = noes.contains(me + m.id) }
    return AccountDevice(d)! } }
  func tell(except me: String?) { for m in macs where m.id != me { m.access.heard(away.contains(m.id) ? nil : list(m.id)) } }
  func tell() { for m in macs { m.access.heard(away.contains(m.id) ? nil : list(m.id)) } }
  func call(_ me: String, _ type: String, _ f: [String: Any]) -> String? {
    quiet = nil; log.append("\(name(me)) \(type)"); if let r = refuse { return r }; if old { return "bad_request" }
    switch type {
    case "access.publish": let v = (f["viewers"] as! [String]).filter { id in macs.contains { $0.id == id } }; quiet = me; lists[me] = (f["state"] as! String, v); v.forEach { asks.remove($0 + me); noes.remove($0 + me) }
    case "access.ask": let h = f["host"] as! String; if noes.contains(me + h) { return "rate_limited" }; asks.insert(me + h)
    case "access.cancel": asks.remove(me + (f["host"] as! String))
    case "access.decline": let v = f["device"] as! String; asks.remove(v + me); noes.insert(v + me)
    default: return "bad_request" }
    let not = quiet; DispatchQueue.main.async { self.tell(except: not) }; return nil } }
let hub = Hub()
final class Mac { let name: String, vault = Mem(), trust: Trust; var access: Access!, removed: [Data] = [], changes = 0, stale = 0; var id: String { trust.identity.id }
  init(_ n: String) { name = n; trust = try! Trust(vault: vault); let id = trust.identity.id
    access = Access(trust: trust) { type, f, done in let e = hub.call(id, type, f); DispatchQueue.main.async { done(e.map { .failure(Refusal(code: $0)) } ?? .success([:])) } }
    access.onStale = { [unowned self] in stale += 1; access.heard(hub.list(id)) }; access.onRemoved = { [unowned self] in removed += $0 }; access.onChange = { [unowned self] in changes += 1 }; hub.macs.append(self) }
  func row(_ o: Mac) -> Access.Row? { access.rows.first { $0.id == o.id } } }
func settle() { wait(0.15) { false } }

let a = Mac("Mini"), b = Mac("Book"), c = Mac("Air"); hub.tell(); settle()
ok(a.access.rows.map(\.name) == ["Air", "Book"] && a.row(b)! == .init(id: b.id, key: b.trust.identity.publicKey, name: "Book", online: true, nearby: false, allowed: false, asksMe: false, action: .ask, isNew: true, listed: true), "the other Macs are listed, new and without access")
ok(a.trust.viewers.isEmpty && a.trust.hosts.isEmpty, "the list alone gives no trust")
a.access.setState("ready"); a.access.allow(b.id, true); settle()
ok(a.trust.viewers.map(\.key) == [b.trust.identity.publicKey] && a.row(b)!.allowed && !a.row(b)!.isNew && b.row(a)!.action == .connect && a.row(b)!.action == .ask, "the switch gives access in one direction, and the other Mac can connect")
ok(b.trust.hosts.map(\.key) == [a.trust.identity.publicKey] && b.row(a)!.isNew, "it remembers who allows it, still marked new"); b.trust.used(a.trust.identity.publicKey); hub.tell(); settle(); ok(!b.row(a)!.isNew, "no longer new after connecting")
var n = hub.log.count; hub.tell(); settle(); a.access.setState("ready"); settle(); ok(hub.log.count == n, "nothing is published again without a change")
a.access.setState("needs_setup"); settle(); ok(b.row(a)!.action == .setupThere, "permission missing there"); a.access.setState("ready"); settle(); ok(b.row(a)!.action == .connect, "and given")
a.access.allow(b.id, false); settle(); ok(a.trust.viewers.isEmpty && a.removed == [b.trust.identity.publicKey] && b.row(a)!.action == .ask && !b.row(a)!.isNew, "off again: sessions end, the other Mac knows, and keeps the key it used")

// asking
b.access.ask(a.id); settle(); ok(b.row(a)!.action == .asked && a.row(b)!.asksMe && !a.row(b)!.allowed && a.trust.viewers.isEmpty, "a question gives nothing by itself")
b.access.cancel(a.id); settle(); ok(b.row(a)!.action == .ask && !a.row(b)!.asksMe, "taken back")
b.access.ask(a.id); settle(); a.access.allow(b.id, true); settle(); ok(!a.row(b)!.asksMe && b.row(a)!.action == .connect, "asked and allowed")
c.access.ask(a.id); settle(); a.access.decline(c.id); settle(); ok(c.row(a)!.action == .declined && !a.row(c)!.asksMe && a.trust.viewers.count == 1, "asked and declined")
c.access.ask(a.id); settle(); ok(c.access.problem.contains("said no"), "asking again at once: \(c.access.problem)"); hub.noes = []; c.access.onStale(); ok(c.row(a)!.action == .ask, "may ask again when the no has run out")
b.access.wasRefused(a.id); ok(b.row(a)!.action == .ask, "refused although the server shows access: offers to ask"); b.access.ask(a.id); settle(); ok(b.row(a)!.action == .asked, "asked"); hub.asks = []; hub.tell(); ok(b.row(a)!.action == .connect, "and answered")

// the server lies or is away
hub.lists[c.id] = ("ready", [a.id]); hub.tell(); settle(); ok(a.trust.viewers.count == 1 && a.trust.viewer(c.trust.identity.publicKey) == nil && a.row(c)!.allowed == false, "a server that says others allow this Mac gives them nothing here")
let twice = hub.list(a.id); a.access.heard(twice + twice); ok(a.access.rows.count == 2, "a list with everything twice")
hub.away = [b.id]; hub.tell(); settle(); ok(b.row(a)?.action == .connect && b.row(a)?.online == false && b.row(c) == nil, "without the server: the Macs known before"); b.access.found([a.id]); ok(b.row(a)!.nearby, "found on this network")
n = hub.log.count; b.access.allow(a.id, true); settle(); ok(b.trust.viewers.count == 1 && hub.log.count == n, "the switch works without the server"); hub.away = []; hub.tell(); settle(); ok(hub.lists[b.id]?.1 == [a.id] && a.row(b)!.action == .connect, "and is published once it is back")
hub.macs.removeAll { $0 === b }; hub.tell(); settle(); ok(a.row(b)?.allowed == true && a.row(b)?.listed == false, "who may control this Mac stays visible after signing out"); hub.lists[a.id] = ("ready", []); hub.macs.append(b); hub.tell(); settle(); ok(hub.lists[a.id]?.1 == [b.id] && b.row(a)!.action == .connect, "published again when it signs in again")
hub.names = [b.id: "Fake", a.id: "Fake", c.id: "Air 2"]; hub.tell(); settle(); ok(a.row(b)!.name == "Book" && b.row(a)!.name == "Mini" && a.row(c)!.name == "Air 2", "a trusted or used Mac keeps the name stored with its key"); hub.names = [:]
let twin = Mac("Mini"); hub.tell(); settle(); ok(b.access.rows.filter { $0.name == "Mini" }.map(\.isNew).sorted { !$0 && $1 } == [false, true] && b.access.rows.count == 3, "another Mac under a known name is a new one"); hub.macs.removeAll { $0 === twin || $0 === b }; hub.tell(); settle()
a.access.revoked([b.id]); ok(a.row(b) == nil && a.trust.viewers.isEmpty && a.removed.count == 2, "removed from the account"); hub.macs.append(b); hub.tell(); settle()

// signing out on this Mac, which is not the same as a server that is away
a.access.allow(b.id, true); settle(); n = a.removed.count; let before = a.trust.viewers.map(\.key); ok(a.access.shares && !a.access.rows.isEmpty, "signed in: shared and listed")
a.access.signedOut = true; settle(); ok(a.access.rows.isEmpty && !a.access.shares && a.trust.viewers.map(\.key) == before && a.removed.count == n, "signed out: no Macs listed and nothing shared, but the switches are kept")
a.access.heard(nil); a.access.found([b.id]); hub.tell(); settle(); ok(a.access.rows.isEmpty && !a.access.shares, "also when one is found on this network")
a.access.signedOut = false; a.access.heard(nil); ok(a.row(b)?.allowed == true && a.access.shares, "signed in again: as before"); hub.tell(); settle()
b.access.heard(nil); ok(b.row(a)?.action == .connect, "a server that is away changes nothing"); a.access.allow(b.id, false); settle(); ok(!a.access.shares, "nobody may control it: not shared"); a.access.found([]); hub.tell(); settle()

// things that go wrong
a.vault.broken = true; a.access.allow(b.id, true); settle(); ok(a.trust.viewers.isEmpty && !a.row(b)!.allowed && !a.access.problem.isEmpty, "not on when it could not be saved: \(a.access.problem)"); a.vault.broken = false
hub.refuse = "rate_limited"; a.access.allow(c.id, true); settle(); hub.refuse = nil; wait(3) { hub.lists[a.id]?.1 == [c.id] }; settle(); ok(hub.lists[a.id]?.1 == [c.id], "publishing is tried again")
hub.old = true; for m in hub.macs { m.access.heard(nil) }; hub.tell(); settle(); n = hub.log.count; for _ in 0..<5 { wait(1) { false } }
ok(a.access.oldServer && a.row(b)!.action == .connect && b.row(a)!.action == .none && c.row(a)!.action == .connect, "an older server: no asking, and known Macs stay"); ok(hub.log.count == n, "an older server is not asked again and again")

// The real server, with real sessions
let backend = ProcessInfo.processInfo.environment["BACKEND"] ?? "", source = (try? String(contentsOfFile: backend + "/src/channel.ts", encoding: .utf8)) ?? ""
if !source.contains("access.publish") || !FileManager.default.fileExists(atPath: backend + "/node_modules") { print("note: the backend does not know about access yet, so the part with the real server was skipped") } else {
  let port = 18290, origin = "http://127.0.0.1:\(port)", server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/bin/env"); server.arguments = ["node", "--disable-warning=ExperimentalWarning", "test/dev-server.ts"]
  server.currentDirectoryURL = URL(fileURLWithPath: backend); server.environment = ProcessInfo.processInfo.environment.merging(["PORT": "\(port)", "RELAY_PORT": "17644"]) { $1 }; server.standardOutput = FileHandle.nullDevice; try server.run()
  var up = false; for _ in 0..<50 where !up { URLSession.shared.dataTask(with: URL(string: origin + "/healthz")!) { d, _, _ in if d != nil { DispatchQueue.main.async { up = true } } }.resume(); wait(0.2) { up } }
  final class Real { let trust = try! Trust(vault: Mem()), account: Account; var access: Access!, door: RelayHost, host: Host?, connector: Connector?, refused: String??
    init(_ o: String) { account = Account(origin: o, trust: trust); door = RelayHost(trust: trust); door.host = { [unowned self] in host }
      access = Access(trust: trust) { [unowned self] in account.call($0, $1, done: $2) }; access.onRemoved = { [unowned self] in $0.forEach { host?.dismiss($0) } }
      access.onStale = { [unowned self] in account.list() }; account.onChange = { [unowned self] in access.heard(account.listed ? account.devices : nil) }; account.onRevoked = { [unowned self] in access.revoked($0) }; account.onKeyRefused = { [unowned self] in refused = .some($0) }
      account.onPush = { [unowned self] m in if m["type"] as? String == "session.offer" { door.offer(m, account: account) } else { connector?.rejected(m) } } }
    func signIn() { account.signIn(provider: "google") { u in URLSession(configuration: .ephemeral).dataTask(with: u).resume() }; wait(8) { self.account.state == .online || self.account.state == .signedOut }; wait(3) { self.account.listed || self.account.state != .online } }
    func row(_ o: Real) -> Access.Row? { access.rows.first { $0.id == o.trust.identity.id } }
    func see(_ o: Real, _ secs: Double = 8) -> String { var frames = 0, why: String?, route: Route?; let c = Connector(to: Device(key: row(o)?.key ?? o.trust.identity.publicKey, name: "H"), direct: { nil }, trust: trust, account: account, alwaysRelay: true); connector = c
      c.prepare = { v in v.onPicture = { _, _ in DispatchQueue.main.async { frames += 1 } } }; c.onConnected = { _, r in route = r }; c.onEnd = { why = $0 }; c.start(); wait(secs) { why != nil || frames > 20 }; let s = why ?? "\(route!.rawValue)"; if c.notAllowed != s.contains("not_trusted") { return "notAllowed is wrong" }; c.cancel(); return s } }
  let h = Real(origin), v = Real(origin); h.signIn(); v.signIn(); wait(3) { h.row(v) != nil && v.row(h) != nil }
  ok(h.row(v) != nil && v.row(h)?.action == .ask, "real server: both listed, no access")
  var o = Host.Options(identity: h.trust.identity, trusted: { h.trust.viewer($0)?.name }, port: 47251, loopbackOnly: true, advertise: false, dryRunInput: true); o.makeSource = { q, _ in TestSource(queue: q, width: 640, height: 360) }; o.makePointer = { TestPointer() }
  h.host = Host(o); try h.host!.start(); wait(2) { h.host!.listeningPort != 0 }; h.access.setState("ready")
  var s = v.see(h); ok(s.contains("not_trusted"), "before access: \(s)")
  v.access.ask(h.trust.identity.id); wait(3) { h.row(v)!.asksMe && v.row(h)!.action == .asked }; ok(h.row(v)!.asksMe && v.row(h)!.action == .asked, "the question arrives")
  h.access.allow(v.trust.identity.id, true); wait(3) { v.row(h)!.action == .connect && !h.row(v)!.asksMe }; ok(v.row(h)!.action == .connect && !h.row(v)!.asksMe, "allowed with one click, no code"); s = v.see(h); ok(s == "Relay", "and connects: \(s)")
  h.access.allow(v.trust.identity.id, false); wait(3) { v.row(h)!.action == .ask }; s = v.see(h); ok(v.row(h)!.action == .ask && s.contains("not_trusted"), "off again: \(s)")
  v.access.ask(h.trust.identity.id); wait(3) { h.row(v)!.asksMe }; h.access.decline(v.trust.identity.id); wait(3) { v.row(h)!.action == .declined }; ok(v.row(h)!.action == .declined && !h.row(v)!.asksMe, "declined")
  h.access.allow(v.trust.identity.id, true); wait(3) { v.row(h)!.action == .connect }
  var left = false; v.account.signOut { left = true }; wait(4) { left && h.row(v)?.listed == false }; ok(left && v.account.state == .signedOut && h.row(v)?.listed == false && h.row(v)?.allowed == true, "signed out: gone from the account's list, still allowed here")
  v.signIn(); wait(3) { h.row(v)?.listed == true && v.row(h)?.action == .connect }; ok(v.account.state == .online && v.row(h)?.action == .connect, "signed in again with the same key: \(v.account.problem)"); s = v.see(h); ok(s == "Relay", "and connects: \(s)")
  var seen = 0, ended: String?, live: Viewer?; let open = Connector(to: Device(key: h.trust.identity.publicKey, name: "H"), direct: { nil }, trust: v.trust, account: v.account, alwaysRelay: true)
  v.connector = open; open.prepare = { x in live = x; x.onPicture = { _, _ in DispatchQueue.main.async { seen += 1 } } }; open.onLost = { ended = $0 }; open.onEnd = { ended = $0 }; open.start(); wait(8) { seen > 5 }
  h.access.onChange = { if !h.access.shares { h.door.stop(); h.host?.stop(); h.host = nil } }; h.access.signedOut = true; wait(3) { ended != nil }; ok(seen > 5 && live != nil && ended?.contains("turned off") == true, "signing out ends an open session, and the other Mac is told: \(ended ?? "still open")"); open.cancel()
  s = v.see(h); ok(s != "Relay", "and no new one opens: \(s)")
  h.access.onChange = {}; h.access.signedOut = false; h.host = Host(o); try h.host!.start(); wait(2) { h.host!.listeningPort != 0 }; s = v.see(h); ok(s == "Relay", "signed in again: \(s)")
  h.account.disconnect(); wait(3) { v.row(h)?.online == false }; ok(v.row(h)?.action == .connect && v.row(h)?.online == false, "access is known while the other Mac is offline"); h.account.connect(); wait(4) { h.account.listed }
  var gone = false; h.account.revoke(v.trust.identity.id) { gone = $0 == nil }; wait(4) { gone && v.account.state == .signedOut && h.row(v) == nil }; ok(gone && h.row(v) == nil && h.trust.viewers.isEmpty && v.refused == .some(nil), "removed: trusted nowhere, and that Mac knows its key is no longer taken")
  v.refused = nil; v.signIn(); wait(2) { v.refused != nil }; ok(v.refused == .some("google"), "signing in with it says so: \(v.account.problem)")
  h.host!.stop(); server.terminate(); server.waitUntilExit() }
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

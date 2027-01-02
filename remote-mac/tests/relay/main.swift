// Connecting through the backend's own relay, started by its dev server. Keys are throwaway: nothing touches the
// keychain or the app's settings. BACKEND is the backend folder.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
/// Waiting for something to happen gets extra time, so that a busy computer passes too.
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
func at(_ p: UInt16) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: .init(rawValue: p)!) }

let port = 18190, relayPort: UInt16 = 17544, origin = "http://127.0.0.1:\(port)"
let server = Process(), out = Pipe(); var log = ""
server.executableURL = URL(fileURLWithPath: "/usr/bin/env"); server.arguments = ["node", "--disable-warning=ExperimentalWarning", "test/dev-server.ts"]
server.currentDirectoryURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BACKEND"]!)
server.environment = ProcessInfo.processInfo.environment.merging(["PORT": "\(port)", "RELAY_PORT": "\(relayPort)"]) { $1 }
server.standardOutput = out; out.fileHandleForReading.readabilityHandler = { h in let s = String(decoding: h.availableData, as: UTF8.self); DispatchQueue.main.async { log += s } }
try server.run(); wait(10) { log.contains("relay 127.0.0.1") }
if !log.contains("relay 127.0.0.1") { print("FAIL the dev server did not start"); server.terminate(); exit(1) }

let hb = NSPasteboard(name: .init("com.nubosoftware.dock.test.rh.\(getpid())")), vb = NSPasteboard(name: .init("com.nubosoftware.dock.test.rv.\(getpid())")); hb.clearContents(); vb.clearContents()
let files = FileManager.default.temporaryDirectory.appendingPathComponent("blood-relay-\(getpid())"); try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true); FileFetch.folder = files.appendingPathComponent("received")
final class Mac { let trust = try! Trust(vault: Mem()), account: Account; var door: RelayHost, host: Host?, status = "", ends: ((String) -> Void)?; var connector: Connector?, pushes: [[String: Any]] = []
  init() { account = Account(origin: origin, trust: trust); door = RelayHost(trust: trust); door.host = { [unowned self] in host }
    account.onRevoked = { [unowned self] ids in trust.revoke(ids).forEach { host?.dismiss($0) } }
    account.onPush = { [unowned self] m in pushes.append(m); if m["type"] as? String == "session.offer" { door.offer(m, account: account) } else if m["type"] as? String == "session.rejected" { connector?.rejected(m) } }
    account.signIn(provider: "google") { u in URLSession(configuration: .ephemeral).dataTask(with: u).resume() }; wait(8) { self.account.state == .online || self.account.state == .signedOut } }
  func share(_ p: UInt16) { var o = Host.Options(identity: trust.identity, trusted: { [trust] in trust.viewer($0)?.name }, port: p, loopbackOnly: true, advertise: false, dryRunInput: true)
    o.makeSource = { q, _ in TestSource(queue: q, width: 1920, height: 1080) }; o.makePointer = { TestPointer() }; o.clipboard = hb
    let h = Host(o); h.onStatus = { s in DispatchQueue.main.async { self.status = s } }; try! h.start(); host = h; wait(2) { h.listeningPort != 0 } } }
final class Try { var route: Route?, why: String?, frames = 0, lost = 0, viewer: Viewer?; let c: Connector; let started = Date(); var took = 0.0
  init(_ m: Mac, _ h: Mac, _ direct: NWEndpoint?, always: Bool = false, account: Bool = true) {
    c = Connector(to: Device(key: h.trust.identity.publicKey, name: "Host"), direct: { direct }, trust: m.trust, account: account ? m.account : nil, alwaysRelay: always); m.connector = c
    c.prepare = { [unowned self] v in viewer = v; v.board = vb; frames = 0; v.onPicture = { [weak self] _, _ in DispatchQueue.main.async { self?.frames += 1 } } }
    c.onConnected = { [unowned self] _, r in route = r; took = Date().timeIntervalSince(started) }; c.onEnd = { [unowned self] in why = $0 }; c.onLost = { [unowned self] _ in lost += 1; route = nil }; c.start() }
  func settle(_ t: Double = 8, _ n: Int = 30) -> Try { wait(t) { self.why != nil || self.frames > n }; return self }
  var text: String { "\(route?.rawValue ?? "not connected"), \(frames) frames\(why.map { ", " + $0 } ?? "")" } }
func pace(_ t: Try) -> String { let n0 = t.frames, l0 = t.viewer!.takeLatencies().count, d0 = Date(); for _ in 0..<5 { wait(1) { false } }
  let l = t.viewer!.takeLatencies().dropFirst(l0).sorted(), fps = Double(t.frames - n0) / Date().timeIntervalSince(d0); lastFps = fps
  return String(format: "%.0f fps, capture to decoded p50 %.1f ms, p95 %.1f ms", fps, Double(l[l.count / 2]) / 1000, Double(l[l.count * 95 / 100]) / 1000) }
var lastFps = 0.0

// The host answers no UDP offer, as an older version, so that these sessions take the relay. The udp suite races them.
RelayHost.udpEnabled = false
let h = Mac(), v = Mac(), x = Mac()
ok([h, v, x].allSatisfy { $0.account.state == .online }, "three Macs signed in")
var t = Try(v, h, nil).settle(); ok(t.route == nil && t.why!.contains("not_sharing"), "host not sharing: \(t.text)")
h.share(47151); try h.trust.add(viewer: Device(key: v.trust.identity.publicKey, name: "V"))

t = Try(v, h, at(47151)).settle(); ok(t.route == .direct && t.frames > 30, "direct when possible: \(t.text)"); ok(h.status.contains("(Direct)"), "host shows: \(h.status)")
print("     direct: \(pace(t))"); t.c.cancel(); wait(2) { h.status.hasPrefix("Ready") }
t = Try(v, h, at(47151), always: true).settle(); ok(t.route == .relay && t.frames > 30, "always use relay: \(t.text)"); wait(1) { h.status.contains("Relay") }; ok(h.status.contains("(Relay)"), "host shows: \(h.status)")
print("     relay:  \(pace(t))"); let relayFps = lastFps
t.viewer!.send(rd_Input(kind: UInt32(IN_MOVE), x: 9, y: 9, code: 0, mods: 0, clicks: 0, dx: 0, dy: 0)); wait(1) { h.host!.snapshot().inputs > 0 }; ok(h.host!.snapshot().inputs > 0, "input arrives through the relay")
// 20 MB, which come without a paste, one way and then the other.
for (from, to, way) in [(vb, hb, "to the host"), (hb, vb, "to the viewer")] {
  var d = Data(count: 20_000_000); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }; let u = files.appendingPathComponent("\(way).bin"); try d.write(to: u); t.viewer!.focus(true)
  let n0 = t.frames, t0 = Date(); from.clearContents(); from.writeObjects([u as NSURL]); wait(3) { to.pasteboardItems?.first?.string(forType: FileFetch.mark) == u.lastPathComponent }
  let got = (to.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first, s = Date().timeIntervalSince(t0), f = Double(t.frames - n0) / s
  ok(got != nil && FileManager.default.contentsEqual(atPath: u.path, andPath: got!.path), String(format: "a 20 MB file %@ through the relay in %.1f s, video %.0f fps meanwhile", way, s, f)) }
let y = Try(x, h, nil).settle(); ok(y.route == nil && y.frames == 0 && y.why!.contains("not_trusted") && t.why == nil, "untrusted viewer, told early: \(y.text)")
h.door.answersEarly = false
let z = Try(x, h, nil).settle(); ok(z.route == nil && z.frames == 0 && z.why != nil && t.why == nil, "untrusted viewer with a valid ticket, stopped by the key check: \(z.text)")
let n0 = t.frames; wait(2) { t.frames > n0 + 20 }; ok(t.frames > n0 + 20, "the trusted session was not disturbed"); h.door.answersEarly = true
/// The most bytes that the relay reports for one finished session. The refused ones are small.
func carried() -> Int { log.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["bytes"] as? Int }.max() ?? 0 }
let ended = Date(); t.c.cancel(); wait(3) { h.status.hasPrefix("Ready") }; let quiet = Date().timeIntervalSince(ended); ok(quiet < 1.5, String(format: "the host stops sharing %.2f s after the viewer closes", quiet)); wait(4) { carried() > 500_000 }
ok(carried() > 500_000, String(format: "the relay itself reports %d bytes carried, %.1f s after closing", carried(), Date().timeIntervalSince(ended)))
wait(2) { h.status.hasPrefix("Ready") }

// The dev server has no STUN servers here: no UDP offer, and with no direct address the relay is joined at once.
h.pushes = []; v.pushes = []
t = Try(v, h, nil).settle(); let signals = (h.pushes + v.pushes).filter { $0["type"] as? String == "session.signal" }.count
ok(t.route == .relay && t.frames > 30 && t.took < 1.5 && signals == 0, String(format: "without STUN servers, no UDP and the relay at once, after %.2f s: ", t.took) + "\(t.text), \(signals) signals")
t.c.cancel(); wait(2) { h.status.hasPrefix("Ready") }
t = Try(v, h, at(1)).settle(); ok(t.route == .relay && t.frames > 30, String(format: "direct refused, then relay after %.1f s: ", t.took) + t.text); t.c.cancel()
t = Try(v, h, .hostPort(host: "192.0.2.1", port: 47100)).settle(); ok(t.route == .relay && t.frames > 30, String(format: "direct never answers, then relay after %.1f s: ", t.took) + t.text)
h.door.stop(); wait(4) { t.lost > 0 }; wait(12) { t.route == .relay && t.frames > 30 }; ok(t.lost == 1 && t.route == .relay && t.frames > 30, "a broken relay connection is made again: \(t.text)")
try h.trust.removeViewer(v.trust.identity.publicKey); h.host!.dismiss(v.trust.identity.publicKey); wait(3) { t.why != nil }; ok(t.why != nil && t.why!.contains("no longer allows"), "removing the viewer ends its relay session: \(t.text)")
try h.trust.add(viewer: Device(key: v.trust.identity.publicKey, name: "V"))

// Sessions of older versions, and tickets
v.pushes = []; v.account.call("connect", ["host": h.trust.identity.id, "purpose": "pair"]) { _ in }; wait(3) { v.pushes.contains { $0["type"] as? String == "session.rejected" } }
ok(v.pushes.contains { $0["error"] as? String == "not_pairing" }, "a pairing session is refused and never reaches sharing")
func seat() -> RelaySeat? { var s: RelaySeat?, over = false; v.account.call("connect", ["host": h.trust.identity.id]) { r in if case .success(let m) = r { s = RelaySeat(m, role: "viewer") }; over = true }; wait(3) { over }; return s }
func bridge(_ r: (endpoint: NWEndpoint, tls: Bool, ticket: Data), _ secs: Double = 4) -> String? { var why: String?, over = false; let b = RelayBridge(r); b.onEnd = { w in DispatchQueue.main.async { why = w; over = true } }; b.join { _ in DispatchQueue.main.async { why = "joined"; over = true } }; wait(secs) { over }; b.cancel(); return why }
var s = seat()!.relay!; var broken = s.ticket; broken[broken.count - 9] ^= 1; ok(bridge((s.endpoint, false, broken)) == "bad_ticket", "changed ticket: \(relayReason("bad_ticket"))")
s = seat()!.relay!; let first = bridge(s); ok(first == "joined" && bridge(s) == "used", "used ticket: \(relayReason("used"))")
ok(bridge((at(1), false, s.ticket)) == "relay_unreachable", relayReason("relay_unreachable")); ok(bridge((s.endpoint, false, Data(count: 3000))) == "bad_ticket", "a ticket that is too long is not sent")
let full = try NWListener(using: .tcp, on: .any); full.newConnectionHandler = { c in c.start(queue: .global()); c.receive(minimumIncompleteLength: 6, maximumLength: 4096) { _, _, _, _ in c.send(content: Data([6]), completion: .contentProcessed { _ in }) } }; full.start(queue: .global()); wait(2) { (full.port?.rawValue ?? 0) != 0 }
ok(bridge((at(full.port!.rawValue), false, s.ticket)) == "limit" && relayReason("limit").contains("limit for the relay"), "an account over its limit is told so: \(relayReason("limit"))"); full.cancel()
s = seat()!.relay!; let outer = bridge((s.endpoint, true, s.ticket), 15); ok(outer != nil && outer != "joined", "a relay that should use TLS but does not: \(outer ?? "nothing")")

// Other side missing. Both of these take the relay's 10 seconds, so they run together with the backpressure check.
let keep = h.account.onPush; h.account.onPush = { _ in }
let late = Try(v, h, nil)
/// A sender that never stops, and a receiver that never reads.
let q = DispatchQueue(label: "bp"); var taken = 0, readers: [NWConnection] = []
let deaf = try NWListener(using: .tcp, on: .any); deaf.newConnectionHandler = { c in readers.append(c); c.start(queue: q) }; deaf.start(queue: q)
let fake = try NWListener(using: .tcp, on: .any); fake.newConnectionHandler = { c in readers.append(c); c.start(queue: q); c.receive(minimumIncompleteLength: 6, maximumLength: 4096) { _, _, _, _ in
  func more() { c.send(content: Data(count: 65_536), completion: .contentProcessed { e in if e == nil { taken += 65_536; more() } }) }
  c.send(content: Data([0]), completion: .idempotent); more() } }; fake.start(queue: q)
wait(2) { deaf.port != nil && fake.port != nil && deaf.port!.rawValue != 0 && fake.port!.rawValue != 0 }
let bp = RelayBridge((at(fake.port!.rawValue), false, Data("x".utf8))); bp.join(listenerPort: deaf.port!.rawValue) { _ in }
for _ in 0..<2 { wait(1) { false } }; let t1 = q.sync { taken }; for _ in 0..<2 { wait(1) { false } }; let t2 = q.sync { taken }
ok(t1 > 0 && t2 == t1 && t2 < 16 << 20, "a receiver that stops reading stops the sender, after \(t2 / 1024) KiB"); bp.cancel()
_ = late.settle(16); ok(late.route == nil && late.why!.contains("peer_timeout"), "host never joins: \(late.text)"); h.account.onPush = keep

h.account.disconnect(); wait(3) { v.account.devices.first { $0.id == h.trust.identity.id }?.online == false }
t = Try(v, h, nil).settle(); ok(t.why!.contains("(offline)"), "host offline: \(t.text)")
t = Try(v, h, .hostPort(host: "192.0.2.1", port: 47100)).settle(); ok(t.why!.hasPrefix("No direct connection") && t.why!.contains("(offline)"), "host offline, and its address does not answer: \(t.text)")
v.account.disconnect(); server.terminate(); server.waitUntilExit()
t = Try(v, h, at(47151)).settle(); ok(t.route == .direct && t.frames > 30, "direct with the backend off: \(t.text)"); t.c.cancel()
t = Try(v, h, nil, always: true).settle(); ok(t.why!.contains("no_server"), "relay with the backend off: \(t.text)")
if relayFps < 55 { print("note: only \(Int(relayFps)) fps through the relay; is this Mac busy?") }
h.host!.stop(); hb.releaseGlobally(); vb.releaseGlobally(); try? FileManager.default.removeItem(at: files); print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

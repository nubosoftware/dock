// Lost connections, goodbyes and staying awake. Keys are throwaway: nothing touches the keychain or the app's settings.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
/// Waiting for something to happen gets extra time, so that a busy computer passes too.
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
func pause(_ s: Int) { for _ in 0..<s { wait(1) { false } } }
func at(_ p: UInt16) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: .init(rawValue: p)!) }
/// One picture, then a still screen.
final class Still: FrameSource { var onFrame: ((CVPixelBuffer, UInt64) -> Void)?, onStop: ((String) -> Void)?; let t: TestSource; var n = 0
  init(_ q: DispatchQueue) { t = TestSource(queue: q, width: 640, height: 360) }
  func start() { t.onFrame = { [weak self] b, u in guard let self else { return }; self.n += 1; if self.n == 1 { self.onFrame?(b, u) }; self.t.stop() }; t.start() }; func stop() { t.stop() } }
final class Fixed: PointerSource { func place() -> (x: UInt32, y: UInt32, visible: Bool) { (5, 5, true) }; func shape() -> Data? { nil } }
/// Stands between the two sides. `cut` closes, `freeze` just stops passing anything, like a network that went away. `hold` delays what the host sends.
final class Proxy { let q = DispatchQueue(label: "proxy"), l: NWListener, to: UInt16; var c: [NWConnection] = [], frozen = false, count = 0, hold = 0.0
  init(_ p: UInt16, to: UInt16) { self.to = to; let n = NWParameters.tcp; n.requiredLocalEndpoint = at(p); l = try! NWListener(using: n); l.newConnectionHandler = { [unowned self] a in count += 1; frozen = false; let b = NWConnection(to: at(self.to), using: .tcp); c += [a, b]; a.start(queue: q); b.start(queue: q); pass(a, b); pass(b, a, late: true) }; l.start(queue: q) }
  func pass(_ a: NWConnection, _ b: NWConnection, late: Bool = false) { a.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [unowned self] d, _, done, e in if frozen { return }; if let d { q.asyncAfter(deadline: .now() + (late ? hold : 0)) { b.send(content: d, completion: .contentProcessed { _ in self.pass(a, b, late: late) }) } } else if done || e != nil { a.cancel(); b.cancel() } } }
  func cut() { q.sync { c.forEach { $0.forceCancel() }; c = [] } }; func freeze() { q.sync { frozen = true } } }

let ht = try Trust(vault: Mem()), v1 = try Trust(vault: Mem()), v2 = try Trust(vault: Mem())
for (t, n) in [(v1, "One"), (v2, "Two")] { try ht.add(viewer: Device(key: t.identity.publicKey, name: n)) }
var viewer: String?, sources: [FrameSource] = []
func host(_ port: UInt16, still: Bool = false) -> Host { var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, dryRunInput: true)
  o.makeSource = { q, _ in let s: FrameSource = still ? Still(q) : TestSource(queue: q, width: 640, height: 360); DispatchQueue.main.async { sources.append(s) }; return s }; o.makePointer = { () -> PointerSource? in if still { return Fixed() }; return TestPointer() }
  let h = Host(o); h.onViewer = { n in DispatchQueue.main.async { viewer = n } }; try! h.start(); wait(2) { h.listeningPort != 0 }; return h }
final class Try { var up = false, why: String?, frames = 0, lost = 0, sessions = 0, viewer: Viewer?; let c: Connector
  init(_ t: Trust, _ p: UInt16) { c = Connector(to: Device(key: ht.identity.publicKey, name: "Host"), direct: { at(p) }, trust: t, account: nil, alwaysRelay: false)
    c.prepare = { [unowned self] v in frames = 0; viewer = v; v.onPicture = { [weak self] _, _ in DispatchQueue.main.async { self?.frames += 1 } } }
    c.onConnected = { [unowned self] _, _ in up = true; sessions += 1 }; c.onLost = { [unowned self] _ in up = false; lost += 1 }; c.onEnd = { [unowned self] in up = false; why = $0 }; c.start(); wait(5) { self.why != nil || self.up && self.frames > 0 } } }

var h = host(47161); let proxy = Proxy(47162, to: 47161), quiet = host(47163, still: true)
let idle = Try(v2, 47163), idleSince = Date(); ok(idle.up && idle.frames == 1, "a still screen sends one picture")

var a = Try(v1, 47162); ok(a.up, "connected"); wait(1) { viewer == "One" }; ok(viewer == "One", "the host knows who: \(viewer ?? "nobody")")
var t0 = Date(); proxy.cut(); wait(3) { a.lost == 1 }; wait(5) { a.up && a.frames > 10 }; ok(a.sessions == 2 && a.frames > 10 && a.why == nil, String(format: "cut: connected again after %.1f s", Date().timeIntervalSince(t0)))
t0 = Date(); viewer = "?"; proxy.freeze(); wait(14) { a.lost == 2 }; let noticed = Date().timeIntervalSince(t0); ok(a.lost == 2 && noticed > 7 && noticed < 14, String(format: "silent network: noticed after %.1f s", noticed))
wait(10) { a.up && a.frames > 10 }; ok(a.sessions == 3 && a.frames > 10, String(format: "and connected again after %.1f s", Date().timeIntervalSince(t0)))
// The host goes away without a goodbye, as when its app restarts, and is back a few seconds later.
proxy.l.newConnectionHandler = { $0.forceCancel() }; proxy.cut(); wait(3) { a.lost >= 3 }; h.stop(); pause(3); h = host(47161)
proxy.l.newConnectionHandler = { [unowned proxy] x in let b = NWConnection(to: at(47161), using: .tcp); proxy.c += [x, b]; x.start(queue: proxy.q); b.start(queue: proxy.q); proxy.pass(x, b); proxy.pass(b, x) }
wait(15) { a.up && a.frames > 10 }; ok(a.up && a.frames > 10 && a.why == nil, "host restarted: connected again after \(a.lost - 2) tries")

let b = Try(v2, 47161); wait(3) { a.why != nil }; ok(b.up && a.why?.contains("took over") == true, "another Mac takes over: \(a.why ?? "-")"); pause(3); ok(b.up && b.lost == 0 && a.why != nil, "the first one does not fight back")
h.disconnect(); wait(3) { b.why != nil }; ok(b.why?.contains("ended the session") == true, "disconnected by hand: \(b.why ?? "-")"); wait(2) { viewer == nil }; ok(viewer == nil, "the host shows nobody")
a = Try(v1, 47161); let s = sources.last!; s.onStop?("test"); wait(2) { a.lost == 1 }; wait(5) { a.up && a.frames > 10 }; ok(a.sessions == 2 && a.up, "failed capture: the viewer returns")
a.c.cancel(); wait(2) { viewer == nil }; pause(2); ok(a.why == "" && viewer == nil, "closing the window ends it for good")
a = Try(v1, 47161); h.stop(); wait(3) { a.why != nil }; ok(a.why?.contains("turned off") == true, "sharing turned off: \(a.why ?? "-")")
// What the host sends comes late, and input is still on its way to it. The goodbye must arrive anyway, or the viewer would connect again.
h = host(47161)
let late = Proxy(47164, to: 47161)
var goodbyes = 0, other: Set<String> = []
for _ in 0..<5 {
    late.hold = 0; let t = Try(v1, 47164); late.hold = 0.3; wait(0.2) { false }
    let busy = DispatchSource.makeTimerSource(queue: .main); busy.schedule(deadline: .now(), repeating: .milliseconds(5))
    busy.setEventHandler { var e = rd_Input(); e.kind = UInt32(IN_MOVE); t.viewer?.send(e) }; busy.resume()
    h.disconnect(); wait(3) { t.why != nil || t.lost > 0 }; busy.cancel()
    if t.why?.contains("ended the session") == true { goodbyes += 1 } else { other.insert(t.lost > 0 ? "lost" : t.why ?? "nothing") }; t.c.cancel(); wait(2) { viewer == nil }
}
ok(goodbyes == 5, "a late goodbye still arrives: \(goodbyes) of 5 \(other.sorted())")
// Connections that say nothing get 8 seconds. The time of one that is gone must not end a newer one in its place.
final class Silent { let c = NWConnection(to: at(47161), using: .tcp), since = Date(); var lived: Double?
  init() { c.stateUpdateHandler = { [unowned self] s in if case .ready = s { c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in if let self { self.lived = Date().timeIntervalSince(self.since) } } } }; c.start(queue: .main) } }
for _ in 0..<200 { let c = Silent(); wait(0.02) { false }; c.c.cancel() }
let silent = (0..<6).map { _ in Silent() }; wait(4) { silent.allSatisfy { $0.lived != nil } }
let lives = silent.map { $0.lived ?? 99 }; ok(lives.allSatisfy { $0 > 7 && $0 < 12 }, "silent connections all get their 8 s: " + lives.map { String(format: "%.1f", $0) }.joined(separator: " "))
h.stop(); wait(2) { viewer == nil }
a = Try(v1, 47161); ok(!a.up && a.lost == 0 && a.why != nil, "a first try that fails is not repeated: \(a.why ?? "-")")
while Date().timeIntervalSince(idleSince) < 25 { pause(1) }
ok(idle.up && idle.lost == 0 && idle.frames == 1, "a still screen stays connected for 25 s"); idle.c.cancel()
quiet.stop()

func held() -> String { let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["-g", "assertions"]; p.standardOutput = o; try! p.run(); let d = o.fileHandleForReading.readDataToEndOfFile(); return String(decoding: d, as: UTF8.self).split(separator: "\n").filter { $0.contains("pid \(getpid())(") }.joined(separator: "\n") }
let w = Awake(); w.stayAwake(true); ok(held().contains("PreventSystemSleep"), "stays awake while sharing"); ok(!held().contains("PreventUserIdleDisplaySleep"), "the display may still sleep")
w.session(true); ok(held().contains("PreventUserIdleDisplaySleep"), "the display stays on during a session")
w.session(false); w.stayAwake(false); ok(!held().contains("PreventSystemSleep") && !held().contains("PreventUserIdleDisplaySleep"), "both end afterwards")
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

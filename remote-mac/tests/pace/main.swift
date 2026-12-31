// A large moving picture keeps the encoder busy. That is not a slow network: the bit rate must stay, and input must not wait. Keys are throwaway.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
/// Waiting for something to happen gets extra time, so that a busy computer passes too.
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
func pause(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func middle(_ v: [UInt64]) -> Double { v.isEmpty ? .infinity : Double(v.sorted()[v.count / 2]) / 1000 }
let ht = try Trust(vault: Mem()), v = try Trust(vault: Mem()); try ht.add(viewer: Device(key: v.identity.publicKey, name: "One"))

/// Passes the host's pictures on at a fixed speed, like a slow link, and everything else at once.
final class Slow { let q = DispatchQueue(label: "slow"), l: NWListener, speed: Double; var c: [NWConnection] = []
  init(_ p: UInt16, to: UInt16, bits: Double) { speed = bits / 8; let n = NWParameters.tcp; n.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: p)!); l = try! NWListener(using: n)
    l.newConnectionHandler = { [unowned self] a in let b = NWConnection(host: "127.0.0.1", port: .init(rawValue: to)!, using: .tcp); c += [a, b]; a.start(queue: q); b.start(queue: q); pass(a, b, false); pass(b, a, true) }; l.start(queue: q) }
  func pass(_ a: NWConnection, _ b: NWConnection, _ slow: Bool) { a.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [unowned self] d, _, done, e in
    if let d { b.send(content: d, completion: .contentProcessed { _ in self.q.asyncAfter(deadline: .now() + (slow ? Double(d.count) / self.speed : 0)) { self.pass(a, b, slow) } }) } else if done || e != nil { a.cancel(); b.cancel() } } }
  func stop() { q.sync { l.cancel(); c.forEach { $0.forceCancel() } } } }

func run(_ w: Int, _ h: Int, _ port: UInt16) {
  var late: [UInt64] = [], shown: [UInt64] = [], sent: [UInt32: UInt64] = [:]
  var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, dryRunInput: true)
  o.makeSource = { q, _ in TestSource(queue: q, width: w, height: h) }; o.makePointer = { nil }
  o.onInput = { e in let t = nowUs(); DispatchQueue.main.async { if let s = sent[e.x] { late.append(t - s) } } }
  let host = Host(o); try! host.start(); wait(2) { host.listeningPort != 0 }
  let view = Viewer(); view.onPicture = { _, t in let n = nowUs(); DispatchQueue.main.async { shown.append(n - t) } }
  view.connect(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!), identity: v.identity, hostKey: ht.identity.publicKey)
  wait(5) { shown.count > 10 }; pause(1); shown = []; let t0 = Date()
  for n in 1...300 as ClosedRange<UInt32> { sent[n] = nowUs(); view.send(rd_Input(kind: UInt32(IN_MOVE), x: n, y: 5, code: 0, mods: 0, clicks: 0, dx: 0, dy: 0)); pause(1.0 / 60) }
  let fps = Double(shown.count) / Date().timeIntervalSince(t0), rate = host.snapshot().bitrate
  wait(2) { late.count == 300 }
  print(String(format: "--- %d x %d: %.0f pictures a second, %.0f ms from the screen to the viewer", w, h, fps, middle(shown)))
  ok(rate >= 25_000_000, "the bit rate stays without a slow network: \(rate / 1000) kbit/s")
  ok(middle(late) < 40, String(format: "input does not wait for the encoder: %.1f ms", middle(late)))
  ok(middle(shown) < 80, "nor do pictures")
  view.close(); host.stop(); pause(0.3)
}
func slowLink() {
  TestSource.testNoise = true; defer { TestSource.testNoise = false }
  var shown: [UInt64] = []
  var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: 47183, loopbackOnly: true, advertise: false, dryRunInput: true)
  o.makeSource = { q, _ in TestSource(queue: q, width: 1280, height: 720) }; o.makePointer = { nil }
  let host = Host(o); try! host.start(); wait(2) { host.listeningPort != 0 }; let link = Slow(47184, to: 47183, bits: 10_000_000)
  let view = Viewer(); view.onPicture = { _, t in let n = nowUs(); DispatchQueue.main.async { shown.append(n - t) } }
  view.connect(to: .hostPort(host: "127.0.0.1", port: 47184), identity: v.identity, hostKey: ht.identity.publicKey)
  wait(5) { !shown.isEmpty }; pause(8); let settled = shown.suffix(shown.count / 4)
  print(String(format: "--- a link of 10 Mbit/s: %d pictures, %.0f ms from the screen to the viewer at the end", shown.count, middle(Array(settled))))
  let rate = host.snapshot().bitrate; ok(rate < 15_000_000, "a slow link still lowers the bit rate: \(rate / 1000) kbit/s")
  view.close(); host.stop(); link.stop(); pause(0.3)
}
slowLink()
run(3840, 2160, 47181); run(2880, 1800, 47182)
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

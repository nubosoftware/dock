// The direct UDP path over a link like a VPN on Wi-Fi: its delay swings, and large frames take several round trips. That is not
// a full link, so the bit rate must stay. On a slower link pictures must not queue. Keys are throwaway.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func pause(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
@discardableResult func wait(_ t: Double, _ f: () -> Bool) -> Bool { let e = Date().addingTimeInterval(t); while !f() { if Date() > e { return false }; pause(0.01) }; return true }

/// Round trips in ms as measured through a VPN over Wi-Fi, one each 200 ms.
let measured: [Double] = [66, 23, 23, 22, 23, 93, 35, 16, 29, 13, 15, 13, 20, 47, 13, 26, 15, 33, 72, 14, 26, 23, 32, 103, 21, 19, 17, 19, 13, 17, 30, 41, 14, 17, 12, 16, 68, 24, 27, 20, 12, 96, 27, 29, 36, 22, 15, 19, 25, 52, 30, 25, 37, 35, 83, 25, 19, 20, 13, 101, 12, 23, 31, 37, 28, 22, 20, 58, 23, 21, 19, 13, 87, 27, 12, 16, 27, 111, 22, 16, 27, 19, 24, 25, 27, 56, 39, 19, 20, 36, 87, 23, 21, 35, 14, 21, 14, 14, 44, 25]
/// Carries UDP both ways with those delays, at a fixed speed, and drops what would wait over 200 ms for its turn.
final class Link {
  let q = DispatchQueue(label: "link", qos: .userInteractive); var fds: [Int32] = [], ports: [UInt16] = [], to: [UInt16] = [0, 0]
  let bits: Double, began = nowUs(); var free: [UInt64] = [0, 0], last: [UInt64] = [0, 0]
  var line: [[(at: UInt64, d: Data)]] = [[], []], src: [DispatchSourceRead] = [], timer: DispatchSourceTimer!
  init(bits: Double) { self.bits = bits
    for i in 0..<2 {
      let fd = socket(AF_INET, SOCK_DGRAM, 0); var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); var n = socklen_t(MemoryLayout<sockaddr_in>.size)
      withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in _ = Darwin.bind(fd, p, n); getsockname(fd, p, &n) } }
      _ = fcntl(fd, F_SETFL, O_NONBLOCK); var b: Int32 = 4 << 20; setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &b, 4); setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &b, 4)
      fds.append(fd); ports.append(UInt16(bigEndian: a.sin_port))
      let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q); s.setEventHandler { [unowned self] in took(i) }; s.resume(); src.append(s)
    }
    timer = DispatchSource.makeTimerSource(flags: .strict, queue: q); timer.schedule(deadline: .now(), repeating: .microseconds(500), leeway: .nanoseconds(0)); timer.setEventHandler { [unowned self] in tick() }; timer.resume()
  }
  func took(_ i: Int) { var b = [UInt8](repeating: 0, count: 2048)
    while true { let n = recv(fds[i], &b, 2048, 0); if n <= 0 { return }; let now = nowUs(), start = max(now, free[i])
      if start - now > 200_000 { continue }
      free[i] = start + UInt64(Double(n) * 8 / bits * 1e6); last[i] = max(last[i], free[i] + UInt64(measured[Int((now - began) / 200_000) % measured.count] * 500)); line[i].append((last[i], Data(b[0..<n]))) } }
  func tick() { let now = nowUs()
    for i in 0..<2 { var k = 0; while k < line[i].count, line[i][k].at <= now { let o = 1 - i; if to[o] != 0 { var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); a.sin_port = to[o].bigEndian
      _ = line[i][k].d.withUnsafeBytes { p in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fds[o], p.baseAddress, p.count, 0, $0, 16) } } } }; k += 1 }; if k > 0 { line[i].removeFirst(k) } } }
  /// Socket 0 faces the host, 1 the viewer. Takes the sender's candidate and gives the link's instead.
  func swap(_ d: [String: Any], from side: Int) -> [String: Any]? {
    var d = d
    func fix(_ c: String) -> String? { var f = c.split(separator: " ").map(String.init); guard f.count >= 8, f[2].uppercased() == "UDP", let p = UInt16(f[5]) else { return nil }
      if to[side] != 0 && to[side] != p { return nil }; to[side] = p; f[4] = "127.0.0.1"; f[5] = String(ports[1 - side]); return f.joined(separator: " ") }
    if let s = d["sdp"] as? String { d["sdp"] = s.components(separatedBy: "\r\n").compactMap { $0.hasPrefix("a=candidate:") ? fix($0) : $0 }.joined(separator: "\r\n") }
    if let c = d["candidate"] as? String { guard let x = fix(c) else { return nil }; d["candidate"] = x }
    return d }
}
/// Work in an editor: a small blinking spot 15 times a second for 1 s, then scrolling for 1 s, and so on.
final class Work: FrameSource { var onFrame: ((CVPixelBuffer, UInt64) -> Void)?, onStop: ((String) -> Void)?
  let t: TestSource; var n = 0, a: CVPixelBuffer?, b: CVPixelBuffer?
  init(_ q: DispatchQueue, _ w: Int, _ h: Int) { t = TestSource(queue: q, width: w, height: h) }
  func start() { t.onFrame = { [weak self] f, now in guard let self else { return }; self.n += 1; let k = self.n % 120
    if k >= 60 { self.onFrame?(f, now); return }
    if k == 0 || self.a == nil { self.a = f; return }
    if k == 1 { CVPixelBufferLockBaseAddress(f, []); CVPixelBufferLockBaseAddress(self.a!, .readOnly)
      for p in 0..<2 { memcpy(CVPixelBufferGetBaseAddressOfPlane(f, p)!, CVPixelBufferGetBaseAddressOfPlane(self.a!, p)!, CVPixelBufferGetBytesPerRowOfPlane(f, p) * CVPixelBufferGetHeightOfPlane(f, p)) }
      let r = CVPixelBufferGetBytesPerRowOfPlane(f, 0), y = CVPixelBufferGetBaseAddressOfPlane(f, 0)!; for i in 400..<430 { memset(y + i * r + 600, 30, 4) }
      CVPixelBufferUnlockBaseAddress(self.a!, .readOnly); CVPixelBufferUnlockBaseAddress(f, []); self.b = f }
    if k % 4 == 1, self.b != nil { self.onFrame?((k / 4) % 2 == 0 ? self.a! : self.b!, now) } }; t.start() }
  func stop() { t.stop() } }

let ht = try Trust(vault: Mem()), v = try Trust(vault: Mem()); try ht.add(viewer: Device(key: v.identity.publicKey, name: "One"))

/// Runs a session for a while, and gives the lowest bit rate of its second half and the middle age of the pictures then.
func run(_ mbit: Double, _ port: UInt16, seconds: Double) -> (lowest: UInt32, ms: Double) {
  let link = Link(bits: mbit * 1e6); var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, dryRunInput: true)
  o.makeSource = { q, _ in Work(q, 2880, 1800) }; o.makePointer = { nil }
  let host = Host(o); try! host.start(); wait(5) { host.listeningPort != 0 }
  let rh = RTCPath(role: .host, stun: [], queue: .main), rv = RTCPath(role: .viewer, stun: [], queue: .main); var open = 0
  rv.onSignal = { d in if let x = link.swap(d, from: 1) { rh.signal(x) } }; rh.onSignal = { d in if let x = link.swap(d, from: 0) { rv.signal(x) } }
  rv.onOpen = { open += 1 }; rh.onOpen = { open += 1 }
  ok(wait(20) { open == 2 }, "the path opens over a link of \(Int(mbit)) Mbit/s")
  rh.bridgeControl(listenerPort: port) { f in host.relayOpens(f, as: .udp, path: rh) }
  let view = Viewer(); var shown: [UInt64] = []; view.onPicture = { _, t in let n = nowUs(); DispatchQueue.main.async { shown.append(n - t) } }
  var at: NWEndpoint?; rv.bridgeControl { at = $0 }; wait(5) { at != nil }
  guard let at else { ok(false, "the viewer can connect"); return (0, .infinity) }
  view.connect(to: at, identity: v.identity, hostKey: ht.identity.publicKey, path: rv); wait(20) { !shown.isEmpty }
  pause(seconds / 2); shown = []; var lowest = UInt32.max
  for _ in 0..<Int(seconds) { pause(0.5); lowest = min(lowest, host.snapshot().bitrate) }
  let ages = shown.sorted(), ms = ages.isEmpty ? .infinity : Double(ages[ages.count / 2]) / 1000
  print(String(format: "--- %.0f Mbit/s: %d pictures, %.0f ms from the screen to the viewer, never under %d kbit/s", mbit, shown.count, ms, lowest / 1000))
  view.close(); host.stop(); rv.close(); rh.close(); pause(0.3)
  return (lowest, ms)
}
let fast = run(100, 47191, seconds: 30)
ok(fast.lowest >= 12_000_000, "a delay that swings does not lower the bit rate: \(fast.lowest / 1000) kbit/s")
ok(fast.ms < 200, "and pictures come soon")
let slow = run(20, 47192, seconds: 20)
ok(slow.ms < 1000, String(format: "on a slower link pictures do not queue: %.0f ms", slow.ms))
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

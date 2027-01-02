// The WebRTC path between two RTCPaths in this process, over host candidates on this Mac. Signals go straight across,
// through JSON as they would through the server. No STUN, no backend. Then, in part 7, two Macs that race UDP
// against the relay through the backend's dev server (BACKEND is the backend folder). Its STUN list holds one
// address where nothing answers, because UDP is offered only with STUN servers; host candidates connect anyway.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
/// Waits at most `t` seconds, running the main queue meanwhile. Returns whether `f` came true.
/// Calls `f` until it gives true, so `f` may have an effect.
@discardableResult func wait(_ t: Double, _ f: () -> Bool) -> Bool { let e = Date().addingTimeInterval(t); while !f() { if Date() > e { return false }; RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }; return true }
func json(_ d: [String: Any]) -> [String: Any] { try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: d)) as! [String: Any] }
func random(_ n: Int) -> Data { var d = Data(count: n); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }; return d }

final class Pair {
  let v = RTCPath(role: .viewer, stun: [], queue: .main), h = RTCPath(role: .host, stun: [], queue: .main)
  var opens = (v: 0, h: 0), fails = (v: [String](), h: [String]()), took = 0.0
  init() {
    let t0 = Date()
    v.onSignal = { [weak h] d in h?.signal(json(d)) }; h.onSignal = { [weak v] d in v?.signal(json(d)) }
    v.onOpen = { [unowned self] in opens.v += 1; took = Date().timeIntervalSince(t0) }; h.onOpen = { [unowned self] in opens.h += 1 }
    v.onFailed = { [unowned self] in fails.v.append($0) }; h.onFailed = { [unowned self] in fails.h.append($0) }
  }
  var open: Bool { opens.v > 0 && opens.h > 0 }
}

/// Reads until `n` bytes came, or the connection ends.
func read(_ c: NWConnection, _ n: Int, into got: @escaping (Data) -> Void) {
  var buf = Data()
  func more() { c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { d, _, done, e in if let d { buf += d }; if buf.count >= n || done || e != nil { got(buf) } else { more() } } }
  more()
}

// 1. Opening
let p = Pair()
wait(5) { p.open }
ok(p.open && p.opens == (1, 1) && p.fails.v.isEmpty && p.fails.h.isEmpty, String(format: "two paths open over host candidates in %.2f s", p.took) + " (opens \(p.opens), fails \(p.fails.v) \(p.fails.h))")

// 2. The control channel, bridged to TCP on both sides
let listener = try NWListener(using: .tcp, on: .any); var hostEnd: NWConnection?, listening = false
listener.newConnectionHandler = { c in hostEnd = c; c.start(queue: .main) }
listener.stateUpdateHandler = { if case .ready = $0 { listening = true } }; listener.start(queue: .main)
// Its port is known a little before it takes connections.
wait(2) { listening }
p.h.bridgeControl(listenerPort: listener.port!.rawValue)
var viewerAt: NWEndpoint?; p.v.bridgeControl { viewerAt = $0 }
wait(2) { viewerAt != nil }
let viewerEnd = NWConnection(to: viewerAt ?? .hostPort(host: "127.0.0.1", port: 1), using: .tcp); viewerEnd.start(queue: .main)
let up = random(1_000_000), down = random(1_000_000); var gotUp: Data?, gotDown: Data?
viewerEnd.send(content: up, completion: .contentProcessed { _ in })
wait(5) { hostEnd != nil }
if let hostEnd { read(hostEnd, up.count) { gotUp = $0 } }
wait(10) { gotUp != nil }
ok(gotUp == up, "control bridge carries 1 MB from the viewer to the host (\(gotUp?.count ?? 0) bytes, equal: \(gotUp == up))")
hostEnd?.send(content: down, completion: .contentProcessed { _ in }); read(viewerEnd, down.count) { gotDown = $0 }
wait(10) { gotDown != nil }
ok(gotDown == down, "control bridge carries 1 MB from the host to the viewer (\(gotDown?.count ?? 0) bytes, equal: \(gotDown == down))")
// More than control holds at once, so that reading waits for room.
let big = random(8_000_000); var gotBig: Data?; let t0 = Date()
viewerEnd.send(content: big, completion: .contentProcessed { _ in }); if let hostEnd { read(hostEnd, big.count) { gotBig = $0 } }
wait(20) { gotBig != nil }
ok(gotBig == big, String(format: "8 MB through the control bridge in %.2f s, equal: %@", Date().timeIntervalSince(t0), gotBig == big ? "yes" : "no"))

// 3. Video messages, unordered and unreliable
var sent: [Data] = [], got: [Data] = [], refused = 0
p.h.onVideo = { got.append($0) }
for i in 0..<100 {
  var m = random(30_000); m[0] = UInt8(i); sent.append(m)
  // A full buffer refuses the frame: the app skips it, the test waits for room and sends it again.
  if !wait(2, { if p.v.sendVideo(m) { return true }; refused += 1; return false }) { break }
}
wait(5) { got.count >= 100 }
let intact = got.filter { $0.count == 30_000 && sent[Int($0[0])] == $0 }.count
ok(got.count >= 95 && got.count <= 100 && intact == got.count, "video messages arrive: \(got.count) of 100, \(intact) intact, the full buffer refused \(refused) tries")
var full = 0; p.h.onVideo = nil
for _ in 0..<1000 where !p.v.sendVideo(sent[0]) { full += 1 }
ok(full > 0 && wait(5) { p.v.sendVideo(Data(count: 10)) }, "a full video buffer refuses frames (\(full) of 1000), then takes them again")
var back = 0; p.v.onVideo = { _ in back += 1 }; _ = p.h.sendVideo(random(1000)); wait(2) { back > 0 }
ok(back == 1, "video goes the other way too"); p.v.onVideo = nil

// 4. Fingerprints
let fv = p.v.fingerprints, fh = p.h.fingerprints
ok(fv != nil && fh != nil && fv!.local.count == 32 && fv!.local == fh!.remote && fh!.local == fv!.remote && fv!.local != fv!.remote,
   "fingerprints match across: viewer \(fv?.local.prefix(4).map { String(format: "%02X", $0) }.joined() ?? "nil"), host \(fh?.local.prefix(4).map { String(format: "%02X", $0) }.joined() ?? "nil")")

// A stray signal after the path opened, such as a second description or a broken candidate, changes nothing.
for x in [p.v, p.h] {
  x.signal(["type": "offer", "sdp": "v=0"]); x.signal(["type": "answer", "sdp": "garbage"]); x.signal(["candidate": 7, "mid": "0"]); x.signal([:])
}
var stray = 0; p.h.onVideo = { _ in stray += 1 }; wait(0.3) { false }
for _ in 0..<5 { _ = p.v.sendVideo(random(1000)) }; wait(2) { stray > 0 }
ok(p.fails.v.isEmpty && p.fails.h.isEmpty && stray > 0, "stray signals after opening are ignored: fails \(p.fails.v) \(p.fails.h), \(stray) video messages after them")
p.h.onVideo = nil

// 5. Hostile signals fail cleanly, once
for (role, data, name) in [(RTCPath.Role.host, ["sdp": 42] as [String: Any], "sdp a number"), (.host, ["type": "offer", "sdp": "garbage"], "an offer that is not SDP"),
                           (.viewer, ["type": "offer", "sdp": "v=0"], "an offer sent to the viewer"), (.host, ["candidate": 7, "mid": "0"], "a candidate that is a number"),
                           (.host, [:], "an empty object"), (.host, ["type": ["offer"], "sdp": NSNull()], "wrong types")] {
  let x = RTCPath(role: role, stun: [], queue: .main); var why: [String] = []
  x.onFailed = { why.append($0) }; x.signal(data); x.signal(data)
  wait(1) { !why.isEmpty }; wait(0.1) { false }
  ok(why == ["bad signal"], "garbage signal fails cleanly: \(name) gives \(why)")
  x.close(); x.close()
}
// A rewritten answer whose fingerprint DTLS would check differs from the one reported is refused.
let other = (0..<32).map { String(format: "%02X", $0) }.joined(separator: ":"), sha1 = (0..<20).map { String(format: "%02X", $0) }.joined(separator: ":")
for (name, rewrite) in [("a media-level fingerprint added to the genuine session-level one", { (sdp: String) in sdp.replacingOccurrences(of: "a=mid:0\r\n", with: "a=mid:0\r\na=fingerprint:sha-256 \(other)\r\n") }),
                        ("only a sha-1 fingerprint", { (sdp: String) in sdp.split(separator: "\r\n").map { $0.hasPrefix("a=fingerprint:") ? "a=fingerprint:sha-1 \(sha1)" : String($0) }.joined(separator: "\r\n") + "\r\n" })] {
  let q = Pair(); var rewritten = false
  q.h.onSignal = { [weak v = q.v] d in var d = json(d); if let sdp = d["sdp"] as? String { let r = rewrite(sdp); rewritten = r != sdp; d["sdp"] = r }; v?.signal(d) }
  wait(2) { !q.fails.v.isEmpty }; wait(1) { false }
  ok(rewritten && q.fails.v == ["bad signal"] && q.opens == (0, 0), "an answer with \(name) gives \(q.fails.v), opens \(q.opens)")
  q.v.close(); q.h.close()
}
// An IPv6 candidate is ignored, not an error.
let six = RTCPath(role: .host, stun: [], queue: .main); var sixWhy: [String] = []; six.onFailed = { sixWhy.append($0) }
six.signal(["candidate": "a=candidate:1 1 UDP 2114977791 2001:db8::1 50000 typ host", "mid": "0"]); wait(0.3) { false }
ok(sixWhy.isEmpty, "an IPv6 candidate is ignored: \(sixWhy)"); six.close()

// 6. Ending
p.v.onVideo = nil; p.h.close(); p.h.close()
wait(5) { !p.fails.v.isEmpty }
ok(p.fails.v.count == 1 && p.fails.h.isEmpty && p.opens == (1, 1), "closing one side fails the other once, and not itself: viewer \(p.fails.v), host \(p.fails.h)")
var ended = false; viewerEnd.stateUpdateHandler = { if case .cancelled = $0 { ended = true } }
read(viewerEnd, 1) { _ in ended = true }; wait(3) { ended }
ok(ended, "the viewer's bridged TCP connection ends too")
ok(!p.v.sendVideo(Data(count: 10)) && !p.h.sendVideo(Data(count: 10)), "nothing is sent after the end")
p.v.close(); viewerEnd.cancel(); hostEnd?.cancel(); listener.cancel()

// 7. Racing UDP between two Macs, with the dev server for signaling and the relay. Keys are throwaway.
let port = 18490, origin = "http://127.0.0.1:\(port)"
let server = Process(), out = Pipe(); var log = ""
server.executableURL = URL(fileURLWithPath: "/usr/bin/env"); server.arguments = ["node", "--disable-warning=ExperimentalWarning", "test/dev-server.ts"]
server.currentDirectoryURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BACKEND"]!)
server.environment = ProcessInfo.processInfo.environment.merging(["PORT": "\(port)", "RELAY_PORT": "17744", "STUN": "127.0.0.1:9"]) { $1 }
server.standardOutput = out; out.fileHandleForReading.readabilityHandler = { h in let s = String(decoding: h.availableData, as: UTF8.self); DispatchQueue.main.async { log += s } }
try server.run(); wait(40) { log.contains("relay 127.0.0.1") }
if !log.contains("relay 127.0.0.1") { print("FAIL the dev server did not start"); server.terminate(); exit(1) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
final class Mac { let trust = try! Trust(vault: Mem()), account: Account; var door: RelayHost, host: Host?, status = "", statuses: [String] = [], sessions = 0, connector: Connector?, pushes: [[String: Any]] = [], slow = 0.0
  init() { account = Account(origin: origin, trust: trust); door = RelayHost(trust: trust); door.host = { [unowned self] in host }
    account.onPush = { [unowned self] m in pushes.append(m)
      switch m["type"] as? String {
      case "session.offer": door.offer(m, account: account)
      case "session.rejected": connector?.rejected(m)
      case "session.signal": if slow > 0 { let c = connector; DispatchQueue.main.asyncAfter(deadline: .now() + slow) { c?.signal(m) } } else { connector?.signal(m) }; door.signal(m)
      default: break } }
    account.signIn(provider: "google") { u in URLSession(configuration: .ephemeral).dataTask(with: u).resume() }; wait(30) { self.account.state == .online || self.account.state == .signedOut } }
  func share(_ p: UInt16, bitrate: UInt32 = 30_000_000, opener: ScreenOpener? = nil) { var o = Host.Options(identity: trust.identity, trusted: { [trust] in trust.viewer($0)?.name }, port: p, loopbackOnly: true, advertise: false, dryRunInput: true, bitrate: bitrate)
    if let opener { o.opener = opener }
    o.makeSource = { q, _ in TestSource(queue: q, width: 1920, height: 1080) }; o.makePointer = { TestPointer() }
    let h = Host(o); h.onStatus = { s in DispatchQueue.main.async { self.status = s; self.statuses.append(s); if s.contains(" is connected (") { self.sessions += 1 } } }; try! h.start(); host = h; wait(8) { h.listeningPort != 0 } } }
final class Try { var route: Route?, routes: [Route] = [], viewer: Viewer?, why: String?, frames = 0, lost = 0; let c: Connector; let started = Date(); var took = 0.0
  init(_ m: Mac, _ h: Mac, _ direct: NWEndpoint?, always: Bool = false) {
    c = Connector(to: Device(key: h.trust.identity.publicKey, name: "Host"), direct: { direct }, trust: m.trust, account: m.account, alwaysRelay: always); m.connector = c
    c.prepare = { [unowned self] v in v.onPicture = { [weak self] _, _ in DispatchQueue.main.async { self?.frames += 1 } } }
    c.onConnected = { [unowned self] w, r in route = r; routes.append(r); viewer = w; took = Date().timeIntervalSince(started) }; c.onEnd = { [unowned self] in why = $0 }; c.onLost = { [unowned self] _ in lost += 1; route = nil }; c.start() }
  func settle(_ t: Double = 30, _ n: Int = 30) -> Try { wait(t) { self.why != nil || self.frames > n }; return self }
  var text: String { "\(route?.rawValue ?? "not connected"), \(frames) frames, lost \(lost)\(why.map { ", " + $0 } ?? "")" }
  func end(_ h: Mac) { c.cancel(); wait(10) { h.status.hasPrefix("Ready") } } }

let h = Mac(), v = Mac()
ok(h.account.state == .online && v.account.state == .online, "two Macs signed in to the dev server")
h.share(47351); try h.trust.add(viewer: Device(key: v.trust.identity.publicKey, name: "V"))
var t = Try(v, h, nil).settle()
ok(t.route == .udp && t.frames > 30, String(format: "UDP wins when there is no Bonjour address, after %.2f s: ", t.took) + t.text)
wait(2) { h.status.contains("(Direct UDP)") }; ok(h.status.contains("(Direct UDP)"), "the host shows: \(h.status)")
// Past the relay's 10 seconds of waiting for the viewer, which never joins.
var f0 = t.frames; wait(15) { false }
ok(t.frames > f0 + 300 && t.why == nil && t.lost == 0 && t.route == .udp, "the host's relay timeout after a UDP win changes nothing: \(t.frames - f0) frames in 15 s, \(t.text)")
ok(h.status.contains("(Direct UDP)"), "the host still shows: \(h.status)")
h.door.udpPaths.forEach { $0.close() }
wait(10) { t.lost > 0 }; wait(30) { t.route != nil && t.frames > 30 }
f0 = t.frames; wait(10) { t.frames > f0 + 30 }
ok(t.lost == 1 && t.route != nil && t.frames > f0 + 30 && t.why == nil, "losing the UDP path reconnects: \(t.text)")
t.end(h)
// Direct TCP and UDP both possible: one of them, and one session at the host, which keeps the newer one from a Mac.
// The path that check 3 closed itself stays listed, because close() calls back nothing; only new ones count.
let earlier = Set(h.door.udpPaths.map(ObjectIdentifier.init)); func added() -> Int { h.door.udpPaths.filter { !earlier.contains(ObjectIdentifier($0)) }.count }
h.sessions = 0; t = Try(v, h, .hostPort(host: "127.0.0.1", port: 47351)).settle(); f0 = t.frames; wait(5) { false }; wait(12) { added() == 0 }
ok(t.route == .direct && t.lost == 0 && t.why == nil && t.frames > f0 + 100 && h.sessions == 1 && added() == 0,
   "direct TCP and UDP both possible: \(t.text), \(h.sessions) host sessions, \(added()) UDP paths of this session left at the host")
t.end(h)
h.pushes = []; v.pushes = []
t = Try(v, h, nil, always: true).settle()
let signals = (h.pushes + v.pushes).filter { $0["type"] as? String == "session.signal" }.count
ok(t.route == .relay && t.frames > 30 && signals == 0, "always use relay skips UDP: \(t.text), \(signals) signals")
t.end(h)
RelayHost.udpEnabled = false
t = Try(v, h, nil).settle()
ok(t.route == .relay && t.frames > 30 && t.took < 3.0 + 4.0, String(format: "an old host that never answers falls back to the relay after %.2f s: ", t.took) + t.text)
t.end(h); RelayHost.udpEnabled = true
// The host cannot join the relay: while its UDP path may still open, the viewer is not told, and UDP connects.
RelayHost.testRelayError = "relay_unreachable"; v.pushes = []
t = Try(v, h, nil).settle()
var rejections = v.pushes.filter { $0["type"] as? String == "session.rejected" }.count
ok(t.route == .udp && t.frames > 30 && rejections == 0, "a host relay error leaves the UDP path: \(t.text), \(rejections) rejections")
t.end(h)
// Without a UDP path at the host, the viewer is told at once.
RelayHost.udpEnabled = false; v.pushes = []
t = Try(v, h, nil).settle()
rejections = v.pushes.filter { $0["type"] as? String == "session.rejected" }.count
ok(t.route == nil && rejections == 1 && (t.why ?? "").contains("relay_unreachable") && t.c.route == nil,
   String(format: "a host relay error without UDP tells the viewer after %.2f s: ", Date().timeIntervalSince(t.started)) + t.text)
t.c.cancel(); RelayHost.udpEnabled = true; RelayHost.testRelayError = nil
// 8. Video on the `video` channel, after the fingerprint check over TLS
func counts() -> (udp: Int, control: Int, keyRequests: Int) { h.host!.videoCounts() }
var c0 = counts()
t = Try(v, h, nil).settle(); f0 = t.frames; wait(5) { counts().udp - c0.udp > 30 && t.frames > f0 + 30 }
var c1 = counts()
ok(t.route == .udp && c1.udp - c0.udp > 30 && c1.control - c0.control >= 1 && t.frames > f0 + 30,
   "video goes over the video channel on a UDP session: \(c1.udp - c0.udp) on video, \(c1.control - c0.control) on control, \(t.text)")
// Five messages in a row lost on `video`: the gap asks for a keyframe, which comes on `control`.
c0 = counts(); Viewer.testDropsVideo = 5; wait(2) { Viewer.testDropsVideo == 0 }
f0 = t.frames; let dropped = Date(); wait(2) { t.frames > f0 + 10 && counts().keyRequests > c0.keyRequests }
c1 = counts()
ok(Viewer.testDropsVideo == 0 && t.frames > f0 + 10 && c1.keyRequests > c0.keyRequests && t.lost == 0 && t.route == .udp,
   String(format: "dropped video messages recover with a keyframe in %.2f s: ", Date().timeIntervalSince(dropped)) + "\(c1.keyRequests - c0.keyRequests) key requests, \(t.frames - f0) frames, \(t.text)")
t.end(h)
// Frames over 64 KiB take `control`, and decoding goes on. Noise at 100 Mbit/s makes frames of about 200 KB.
h.host!.stop(); h.share(47352, bitrate: 100_000_000); TestSource.testNoise = true; c0 = counts()
t = Try(v, h, nil).settle(); f0 = t.frames; wait(5) { counts().control - c0.control > 30 && t.frames > f0 + 30 }
c1 = counts()
ok(t.route == .udp && c1.control - c0.control > 30 && t.frames > f0 + 30 && t.lost == 0,
   "big frames take the control channel: \(c1.control - c0.control) on control, \(c1.udp - c0.udp) on video, \(c1.keyRequests - c0.keyRequests) key requests, \(t.text)")
t.end(h); TestSource.testNoise = false; h.host!.stop(); h.share(47351)
// A host that reports a wrong fingerprint for the viewer: no video on `video`, and the viewer falls back to the relay.
Host.testForgesFingerprint = true; c0 = counts(); var statuses: [String] = [], viewers: [Viewer] = []
t = Try(v, h, nil); let before = t.c.prepare; t.c.prepare = { before($0); viewers.append($0) }; t.c.onStatus = { statuses.append($0) }
t = t.settle()
let taken = viewers.map { $0.videoTaken() }.reduce(0, +), told = statuses.contains { $0.contains("security check") }
ok(t.route == .relay && t.frames > 30 && taken == 0 && counts().udp == c0.udp && told && viewers.count >= 2,
   "a forged fingerprint stops UDP video and falls back: \(t.text), \(taken) taken on video, statuses \(statuses)")
t.end(h); Host.testForgesFingerprint = false
// A path that takes longer than the head start: the relay comes first, and the session moves when the path is open.
h.sessions = 0; h.statuses = []; v.slow = 4
t = Try(v, h, nil); wait(8) { t.route == .relay && t.frames > 10 }
let first = t.route, firstTook = t.took; wait(10) { t.route == .udp }; f0 = t.frames; wait(5) { t.frames > f0 + 60 }; wait(3) { h.status.contains("(Direct UDP)") }
ok(first == .relay && firstTook < 5 && t.routes == [.relay, .udp] && t.lost == 0 && t.why == nil && t.frames > f0 + 60 && h.sessions == 2 && h.status.contains("(Direct UDP)"),
   String(format: "a slow UDP path: the relay after %.2f s, UDP after %.2f s: ", firstTook, t.took) + "\(t.text), \(h.sessions) host sessions, \(h.status)")
f0 = t.frames; wait(12) { false }
ok(t.route == .udp && t.lost == 0 && t.frames > f0 + 200, "it stays there after the relay is gone: \(t.frames - f0) frames in 12 s, \(t.text)")
t.end(h)
// Not while a key is down. A move in between would let go of it on the other Mac.
t = Try(v, h, nil); wait(8) { t.route == .relay && t.frames > 10 }
var key = rd_Input(); key.kind = UInt32(IN_KEY_DOWN); key.code = 0; t.viewer?.send(key); wait(4) { false }
let whileDown = t.routes; key.kind = UInt32(IN_KEY_UP); t.viewer?.send(key); wait(5) { t.route == .udp }
ok(whileDown == [.relay] && t.routes == [.relay, .udp] && t.lost == 0, "no move while a key is down: \(whileDown), then \(t.routes), \(t.text)")
t.end(h)
// What the user does during the login waits, and goes to the session that is left.
t = Try(v, h, nil); wait(8) { t.route == .relay && t.frames > 10 }
let relayed = t.viewer, prepared = t.c.prepare, connected = t.c.onConnected, atHost = h.host!.snapshot().inputs; var atLogin = -1
t.c.prepare = { w in prepared(w); for k in [IN_KEY_DOWN, IN_KEY_UP] { relayed?.send(rd_Input(kind: UInt32(k), x: 0, y: 0, code: 0, mods: 0, clicks: 0, dx: 0, dy: 0)) } }
t.c.onConnected = { w, r in Thread.sleep(forTimeInterval: 0.1); atLogin = h.host!.snapshot().inputs - atHost; connected(w, r) }
wait(8) { t.route == .udp }; wait(3) { h.host!.snapshot().inputs == atHost + 2 }
// As the end of a drag that began before.
relayed?.send(rd_Input(kind: UInt32(IN_MOVE), x: 9, y: 9, code: 0, mods: 0, clicks: 0, dx: 0, dy: 0)); wait(3) { h.host!.snapshot().inputs == atHost + 3 }
ok(t.route == .udp && atLogin == 0 && h.host!.snapshot().inputs == atHost + 3, "typed during the login: \(atLogin) at the host by then, \(h.host!.snapshot().inputs - atHost) of 3 in the end, \(t.text)")
t.end(h)
// An unlock whose result is not known yet: the host tells only the session that asked.
final class Lock: ScreenOpener { var isLocked = true; func unlock(_ password: String, _ done: @escaping (UnlockResult) -> Void) { DispatchQueue.global().asyncAfter(deadline: .now() + 6.2) { done(.wrong) } } }
h.host!.stop(); h.share(47353, opener: Lock())
t = Try(v, h, nil); wait(8) { t.route == .relay && t.frames > 10 }
var toldWrong: Route?; t.viewer?.watchLock { s in if s.wrong { DispatchQueue.main.async { toldWrong = t.route } } }
t.viewer?.unlock("wrong"); wait(5.5) { t.route == .udp }; let whileUnlocking = t.routes; wait(8) { t.route == .udp }
ok(whileUnlocking == [.relay] && toldWrong == .relay && t.route == .udp && t.lost == 0, "no move until an unlock is over: \(whileUnlocking), wrong told over \(toldWrong?.rawValue ?? "nothing"), then \(t.text)")
t.end(h); h.host!.stop(); h.share(47351)
// A path that fails its check must not cut the session again and again.
Host.testForgesFingerprint = true
t = Try(v, h, nil); wait(8) { t.route == .relay && t.frames > 10 }; wait(4) { t.lost > 0 }; wait(20) { t.route == .relay && t.frames > 10 }
let cuts = t.lost; f0 = t.frames; wait(12) { false }
ok(cuts <= 1 && t.lost == cuts && t.route == .relay && t.why == nil && t.frames > f0 + 200, "a move that fails is tried once: \(t.routes), \(t.text)")
t.end(h); Host.testForgesFingerprint = false; v.slow = 0
// A host that never sends its fingerprint, as one without the check would not: video stays on `control`.
Host.testSendsNoFingerprint = true; c0 = counts()
t = Try(v, h, nil).settle(); f0 = t.frames; wait(3) { t.frames > f0 + 30 }
c1 = counts()
ok(t.route == .udp && t.frames > f0 + 30 && c1.udp == c0.udp && c1.control - c0.control > 30,
   "without the peer's fingerprint, video stays on control: \(c1.udp - c0.udp) on video, \(c1.control - c0.control) on control, \(t.text)")
t.end(h); Host.testSendsNoFingerprint = false
// A viewer that reports a wrong fingerprint for the host: the host says why after the session ended.
Viewer.testForgesFingerprint = true; h.statuses = []
t = Try(v, h, nil); func reason() -> String? { h.statuses.first { $0.hasPrefix("Ready") && $0.contains("security check") } }
wait(30) { reason() != nil }
ok(reason() != nil, "the host shows why a UDP session failed its check: \(reason() ?? "nothing"), statuses \(h.statuses)")
t.end(h); Viewer.testForgesFingerprint = false
// The goodbye leaves through the same path, in the order in which the app turns sharing off.
t = Try(v, h, nil).settle(); let over = t.route; h.door.stop(); h.host!.stop(); h.host = nil; wait(5) { t.why != nil || t.lost > 0 }
ok(over == .udp && t.lost == 0 && t.why?.contains("turned off") == true, "sharing turned off during a UDP session: \(t.text), lost \(t.lost)")
v.account.disconnect(); h.account.disconnect(); server.terminate(); server.waitUntilExit()
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

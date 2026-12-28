// Pairing, trust and refusals over 127.0.0.1. Keys are throwaway: nothing touches the keychain.
import AppKit
import CryptoKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; var broken = false; func load() throws -> Data? { d }; func save(_ x: Data) throws { if broken { throw Failure("full") }; d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
func at(_ p: UInt16) -> NWEndpoint { .hostPort(host: "127.0.0.1", port: .init(rawValue: p)!) }

let hv = Mem(), vv = Mem()
let hostT = try Trust(vault: hv), viewT = try Trust(vault: vv), strangerT = try Trust(vault: Mem())
print("keys in the enclave:", hostT.inEnclave)
let again = try Trust(vault: hv)
ok(again.identity.publicKey == hostT.identity.publicKey, "the same key after a restart")
ok(hostT.identity.id.count == 43 && hostT.identity.id != viewT.identity.id, "device id \(hostT.identity.id)")
let spki = try P256.Signing.PublicKey(x963Representation: hostT.identity.publicKey).derRepresentation
ok(Data(SHA256.hash(data: spki)).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") == hostT.identity.id, "device id matches the backend's definition")

// sharing
var o = Host.Options(identity: hostT.identity, trusted: { hostT.viewer($0)?.name }, port: 47131, loopbackOnly: true, advertise: false, dryRunInput: true)
o.makeSource = { q, _ in TestSource(queue: q, width: 640, height: 360) }; o.makePointer = { TestPointer() }
let host = Host(o); var status = ""; host.onStatus = { status = $0 }; try host.start()
/// Waits for enough frames instead of a fixed time, because a busy computer is slow.
func view(_ t: Trust, _ key: Data, _ secs: Double = 15) -> (connected: Bool, frames: Int, why: String?, v: Viewer) {
  let v = Viewer(); var c = false, n = 0, why: String?
  v.onConnected = { c = true }; v.onPicture = { _, _ in n += 1 }; v.onClosed = { why = $0 }
  v.connect(to: at(47131), identity: t.identity, hostKey: key); wait(secs) { why != nil || n > 30 }
  return (c, n, why, v)
}
var r = view(viewT, hostT.identity.publicKey); ok(!r.connected && r.frames == 0 && r.why != nil, "not paired: \(r.why ?? "-")")

// pairing
func pairOnce(_ code: String, _ t: Trust, port: UInt16 = 47132) -> Result<Device, Error>? { var out: Result<Device, Error>?; pair(with: at(port), code: PairingCode.normalize(code)!, trust: t) { out = $0 }; wait(12) { out != nil }; return out }
func text(_ r: Result<Device, Error>?) -> String { switch r { case .success(let d)?: return "paired with \(d.name), \(d.address ?? "-"):\(d.port ?? 0)"; case .failure(let e)?: return e.localizedDescription; case nil: return "nothing" } }
var hostSide: [Result<Device, Error>?] = []
let ph = PairingHost(trust: hostT, sharingPort: 47131) { hostSide.append($0) }; try ph.start(port: 47132, loopbackOnly: true); wait(0.3) { false }
var x = pairOnce(PairingCode.make(), strangerT); ok(hostT.viewers.isEmpty && strangerT.hosts.isEmpty, "wrong code: \(text(x))")
x = pairOnce(ph.code, hostT); ok(hostT.viewers.isEmpty, "a Mac cannot pair with itself: \(text(x))")
x = pairOnce(ph.code, viewT); wait(1) { !hostSide.isEmpty }
ok(hostT.viewers.map(\.key) == [viewT.identity.publicKey] && viewT.hosts.map(\.key) == [hostT.identity.publicKey] && hostSide.count == 1, text(x))
ok(viewT.hosts.first?.address == "127.0.0.1" && viewT.hosts.first?.port == 47131, "address and port saved")
x = pairOnce(ph.code, strangerT); ok(hostT.viewers.count == 1 && strangerT.hosts.isEmpty, "a used code does not work again: \(text(x))")

// connecting
r = view(viewT, hostT.identity.publicKey); ok(r.connected && r.frames > 30, "paired: \(r.frames) frames; host says: \(status)")
let live = r.v; var liveWhy: String?; live.onClosed = { liveWhy = $0 }
r = view(strangerT, hostT.identity.publicKey); ok(!r.connected && r.frames == 0 && liveWhy == nil, "a stranger is refused and does not disturb the session: \(r.why ?? "-")")
r = view(viewT, strangerT.identity.publicKey); ok(!r.connected && r.frames == 0, "the wrong host is refused: \(r.why ?? "-")")
try hostT.removeViewer(viewT.identity.publicKey); host.dismiss(viewT.identity.publicKey); wait(1) { liveWhy != nil }
ok(liveWhy != nil, "removing ends the running session: \(liveWhy ?? "-")")
r = view(viewT, hostT.identity.publicKey); ok(!r.connected && r.frames == 0, "a removed Mac is refused: \(r.why ?? "-")")
// other clients
func raw(_ p: NWParameters) -> Int { let c = NWConnection(to: at(47131), using: p); var got = 0, over = false
  func more() { c.receive(minimumIncompleteLength: 1, maximumLength: 9999) { d, _, done, e in got += d?.count ?? 0; if done || e != nil { over = true } else { more() } } }
  c.stateUpdateHandler = { if case .ready = $0 { more() }; if case .waiting = $0 { over = true }; if case .failed = $0 { over = true } }; c.start(queue: .main); wait(1.5) { over }; c.cancel(); return got }
ok(raw(.tcp) == 0, "no encryption: no data")
let anon = NWProtocolTLS.Options(); sec_protocol_options_set_verify_block(anon.securityProtocolOptions, { _, _, d in d(true) }, .global()); ok(raw(NWParameters(tls: anon)) == 0, "TLS without a device key: no data")
ok(raw(secureParameters(code: PairingCode.normalize(ph.code)!)) == 0, "a pairing code on the sharing port: no data")
// storage
hv.broken = true; ok((try? hostT.add(viewer: Device(key: strangerT.identity.publicKey, name: "x"))) == nil && hostT.viewers.isEmpty, "not trusted when it could not be saved"); hv.broken = false
let junk = Mem(); junk.d = Data("junk".utf8); ok((try? Trust(vault: junk)) == nil && junk.d == Data("junk".utf8), "damaged storage is reported, not replaced")
ok(cleanName("a\u{202e}b\nc\u{0}") == "abc" && cleanName(" \n") == "Unnamed Mac" && cleanName(String(repeating: "é", count: 200)).utf8.count <= 128, "names are cleaned")
for (a, w) in [("10:20.33.105:64726", "10.20.33.105:64726"), ("10:20.33.105", "10.20.33.105:47101"), ("10.20.33.105", "10.20.33.105:47101"), ("mac.local", "mac.local:47101"), ("10.20.33:105", "10.20.33.105:47101"), ("10.20.33.999", "nil"), ("", "nil"), ("12", "nil")] { let g = parseAddress(a, defaultPort: 47101).map { "\($0)" } ?? "nil"; ok(g == w, "address '\(a)' -> \(g)") }
// taken port
let q = DispatchQueue(label: "d"); var p1: UInt16 = 0, p2: UInt16 = 0
let d1 = Door(queue: q, port: 47133, service: nil, refused: "") { trustedParameters(hostT.identity) { _ in false } }, d2 = Door(queue: q, port: 47133, service: nil, refused: "") { trustedParameters(hostT.identity) { _ in false } }
d1.onOpen = { p1 = $0 }; d2.onOpen = { p2 = $0 }; try d1.open(); wait(1) { p1 != 0 }; try d2.open(); wait(2) { p2 != 0 }
ok(p1 == 47133 && p2 != 0 && p2 != 47133, "ports \(p1), then \(p2) when taken"); q.sync { d1.close(); d2.close() }
host.stop(); print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

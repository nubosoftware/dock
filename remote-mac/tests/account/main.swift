// Sign-in and the control channel against the backend's own dev server, and against a server that misbehaves.
// Keys are throwaway: nothing touches the keychain or the app's settings. BACKEND is the backend folder.
import AppKit
import CryptoKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
/// `t` is for an idle computer. Waiting for something to happen gets more time, so that a busy one passes too.
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }

// Values from the backend's test/vectors.ts
let vk = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
let vi = try Identity(key: SecKeyCreateWithData(vk.x963Representation as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil)!)
ok(base64url(vi.spki) == "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEHhhTL9R1TALzBB2cdc6zO4P_2BrHzk_ogsyxyYvFiW6kbDEcTi_0DdlqNlPm5FRF0y3-SG7O11x6kMahiIHAow", "public key matches the published value")
ok(vi.id == "zpfsINQ2YaGbIVyy43ammNC0qiqltMeFTpFr0FCC_O4", "device ID matches the published value")
ok(codeChallenge(String(repeating: "a", count: 43)) == "ZtNPunH49FD35FWYhT5Tv8I7vRKQJ8uxMaL0_9eHjNA", "code challenge matches the published value")
let sig = try vi.sign("a\0b"), parsed = try P256.Signing.ECDSASignature(rawRepresentation: sig); ok(sig.count == 64 && vk.publicKey.isValidSignature(parsed, for: Data("a\0b".utf8)), "signatures are 64 bytes and valid")
for (a, w) in [("remote.example.com", "https://remote.example.com"), ("HTTPS://Remote.Example.com:443/", "https://remote.example.com"), ("https://a.b:8443", "https://a.b:8443"), ("http://127.0.0.1:8090/", "http://127.0.0.1:8090"), ("http://localhost:1", "http://localhost:1"),
  ("http://remote.example.com", "nil"), ("http://127.0.0.1.evil.com", "nil"), ("https://a.b/path", "nil"), ("https://u:p@a.b", "nil"), ("https://a.b?x=1", "nil"), ("ftp://a.b", "nil"), ("", "nil"), ("https://a.b:99999", "nil")] { let g = serverOrigin(a) ?? "nil"; ok(g == w, "server '\(a)' -> \(g)") }
ok(AccountDevice(["device": vi.id, "key": base64url(vi.spki), "name": "x"]) != nil && AccountDevice(["device": "other", "key": base64url(vi.spki), "name": "x"]) == nil, "a device whose ID does not fit its key is ignored")

// The real dev server
let port = 18090, origin = "http://127.0.0.1:\(port)", backend = ProcessInfo.processInfo.environment["BACKEND"]!
func startServer() -> Process {
  let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["node", "--disable-warning=ExperimentalWarning", "test/dev-server.ts"]; p.currentDirectoryURL = URL(fileURLWithPath: backend)
  p.environment = ProcessInfo.processInfo.environment.merging(["PORT": "\(port)", "RELAY_PORT": "17444"]) { $1 }; p.standardOutput = FileHandle.nullDevice; try! p.run()
  var up = false; for _ in 0..<50 where !up { URLSession.shared.dataTask(with: URL(string: origin + "/healthz")!) { d, _, _ in if d != nil { DispatchQueue.main.async { up = true } } }.resume(); wait(0.2) { up } }
  if !up { print("FAIL the dev server did not start"); p.terminate(); exit(1) }; return p }
var server = startServer()
/// Stands in for the browser: follows redirects and keeps cookies.
var lastPage = ""
func browser(_ u: URL) { let s = URLSession(configuration: .ephemeral); s.dataTask(with: u) { d, _, _ in DispatchQueue.main.async { lastPage = d.map { String(decoding: $0, as: UTF8.self) } ?? "" } }.resume() }
final class Mac { let trust: Trust, account: Account; var signedIn: Bool?, who: [String?] = [], revoked: [String] = [], keys: [Data] = []
  init(_ t: Trust? = nil, _ o: String = origin) { trust = try! t ?? Trust(vault: Mem()); account = Account(origin: o, trust: trust)
    account.onSignedIn = { [unowned self] in signedIn = $0 }; account.onEnrolled = { [unowned self] in who = [$0, $1] }; account.onRevoked = { [unowned self] ids in revoked += ids; keys += trust.revoke(ids) } }
  func signIn() { account.signIn(provider: "google", open: browser); wait(8) { self.account.state == .online || self.account.state == .signedOut } } }

let a = Mac(), b = Mac()
a.account.connect(); wait(5) { a.account.state == .signedOut }; ok(a.account.state == .signedOut && a.signedIn == false, "not registered: \(a.account.problem)")
a.signIn(); ok(a.account.state == .online && a.signedIn == true, "signed in and online \(a.account.problem)")
ok(a.who == ["google", "alice@example.com"], "learns which account it is: \(a.who)")
for (e, p, w) in [("a@b.com", "google", "Signed in as a@b.com (Google)"), ("a@b.com", "microsoft", "Signed in as a@b.com (Microsoft)"), (nil, "microsoft", "Signed in with Microsoft"), (nil, nil, "Signed in"), ("a@b.com", nil, "Signed in as a@b.com")] as [(String?, String?, String)] { let g = signedInLine(email: e, provider: p); ok(g == w, "says '\(g)'") }
for x in ["a\u{202e}b@c.com", "a\nb@c.com", "nobody", String(repeating: "x", count: 250) + "@c.com"] { ok(shownEmail(x) == nil, "an email that could mislead is not shown") }
wait(1) { !lastPage.isEmpty }; ok(lastPage.contains("Go back to Nubo Dock. You can close this tab."), "the browser says to go back")
b.signIn(); wait(3) { a.account.devices.first?.online == true && !b.account.devices.isEmpty }
ok(a.account.devices.map(\.id) == [b.trust.identity.id] && a.account.devices[0].online && b.account.devices.map(\.id) == [a.trust.identity.id], "each sees the other online: \(a.account.devices.map(\.name))")
ok(a.account.devices.first?.key == b.trust.identity.publicKey && a.trust.viewers.isEmpty && a.trust.hosts.isEmpty, "being on the same account gives no trust")
b.account.disconnect(); wait(3) { a.account.devices.first?.online == false }; ok(a.account.devices.first?.online == false, "shown as offline after it left")
b.account.connect(); wait(4) { a.account.devices.first?.online == true }; ok(b.account.state == .online && a.account.devices.first?.online == true, "back without signing in again")

// Direct session, then removal from the account
try a.trust.add(viewer: Device(key: b.trust.identity.publicKey, name: "B")); try b.trust.add(host: Device(key: a.trust.identity.publicKey, name: "A"))
var o = Host.Options(identity: a.trust.identity, trusted: { a.trust.viewer($0)?.name }, port: 47141, loopbackOnly: true, advertise: false, dryRunInput: true)
o.makeSource = { q, _ in TestSource(queue: q, width: 640, height: 360) }; o.makePointer = { TestPointer() }
let host = Host(o); try host.start(); wait(0.3) { false }
func view(_ m: Mac) -> (Viewer, () -> Int, () -> String?) { let v = Viewer(); var n = 0, why: String?; v.onPicture = { _, _ in n += 1 }; v.onClosed = { why = $0 }
  v.connect(to: .hostPort(host: "127.0.0.1", port: 47141), identity: m.trust.identity, hostKey: a.trust.identity.publicKey); return (v, { n }, { why }) }
let s1 = view(b); wait(3) { s1.1() > 20 }; ok(s1.1() > 20, "direct session runs")
a.account.onRevoked = { ids in a.revoked += ids; a.trust.revoke(ids).forEach { a.keys.append($0); host.dismiss($0) } }
var revokeError: String? = "none"; a.account.revoke(b.trust.identity.id) { revokeError = $0 }; wait(4) { s1.2() != nil && b.account.state == .signedOut }
ok(revokeError == nil && a.trust.viewers.isEmpty && s1.2() != nil, "removing it from the account drops the trust and ends the session")
ok(b.account.state == .signedOut && b.signedIn == false, "the removed Mac: \(b.account.problem)")
b.signIn(); ok(b.account.state == .signedOut, "signing in again: \(b.account.problem)")
// Removed while a computer was offline
let c = Mac(), d = Mac(); c.signIn(); d.signIn(); try c.trust.add(viewer: Device(key: d.trust.identity.publicKey, name: "D")); c.account.disconnect()
wait(3) { a.account.devices.contains { $0.id == d.trust.identity.id } }; var gone = false; a.account.revoke(d.trust.identity.id) { gone = $0 == nil }; wait(3) { gone }
c.account.connect(); wait(4) { c.account.state == .online }; ok(gone && c.trust.viewers.isEmpty, "learns at its next connection what was removed while it was away")
// Same key twice
let a2 = Mac(a.trust); a2.account.connect(); wait(4) { a.account.state == .stopped && a2.account.state == .online }
ok(a.account.state == .stopped && a2.account.state == .online, "replaced: \(a.account.problem)"); for _ in 0..<3 { wait(1) { false } }; ok(a2.account.state == .online && a.account.state == .stopped, "the two copies do not fight")
// Sign-in that goes wrong
let e = Mac(); var url: URL?; e.account.signIn(provider: "google", timeout: 1.5) { url = $0 }; wait(2) { url != nil }
let back = URLComponents(url: url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "redirect_uri" }!.value!
lastPage = ""; browser(URL(string: back + "?code=stolen&state=wrong")!); wait(1) { !lastPage.isEmpty }; ok(lastPage.contains("no longer active") && e.account.state == .signingIn, "a wrong state is refused and the real one is still awaited")
wait(3) { e.account.state != .signingIn }; ok(e.account.state == .signedOut, "nobody finishes: \(e.account.problem)")
url = nil; e.account.signIn(provider: "google") { url = $0 }; wait(2) { url != nil }; e.account.cancelSignIn(); let late = url!; browser(late); wait(1) { false }; ok(e.account.state == .signedOut && e.signedIn == nil, "a cancelled sign-in stays cancelled")
// Server gone and back
try a.trust.add(viewer: Device(key: b.trust.identity.publicKey, name: "B")) // allowed again by hand
server.terminate(); server.waitUntilExit(); wait(4) { a2.account.state == .waiting }; ok(a2.account.state == .waiting, "server gone: \(a2.account.problem)")
let s2 = view(b); wait(3) { s2.1() > 20 }; ok(s2.1() > 20, "a direct connection works without the server"); s2.0.close()
server = startServer(); wait(20) { a2.account.state == .signedOut }; ok(a2.account.state == .signedOut, "comes back by itself; the server forgot it: \(a2.account.problem)")
server.terminate(); server.waitUntilExit(); host.stop()

// A server that misbehaves
final class Fake { let l: NWListener; var greet: (NWConnection) -> Void; var got: [[String: Any]] = [], count = 0
  init(_ g: @escaping (NWConnection) -> Void) { greet = g; let p = NWParameters.tcp; p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 18091); p.allowLocalEndpointReuse = true; p.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
    l = try! NWListener(using: p); l.newConnectionHandler = { [unowned self] c in count += 1; c.stateUpdateHandler = { [unowned self] in if case .ready = $0 { greet(c); read(c) } }; c.start(queue: .main) }; l.start(queue: .main) }
  func read(_ c: NWConnection) { c.receiveMessage { [weak self] d, _, _, e in guard let self, let d, e == nil else { return }; if let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { self.got.append(m) }; self.read(c) } }
  static func say(_ c: NWConnection, _ s: String, _ op: NWProtocolWebSocket.Opcode = .text, _ code: UInt16? = nil) { let m = NWProtocolWebSocket.Metadata(opcode: op); if let code { m.closeCode = .privateCode(code) }; c.send(content: Data(s.utf8), contentContext: .init(identifier: "m", metadata: [m]), completion: .idempotent) } }
let fake = Fake { _ in }; wait(0.3) { false }
let nonce = randomToken()
func against(_ name: String, _ want: Account.State, _ g: @escaping (NWConnection) -> Void) { let m = Mac(nil, "http://127.0.0.1:18091"); fake.greet = g; fake.got = []; m.account.connect(); wait(5) { m.account.state != .connecting }
  ok(m.account.state == want, "\(name): \(m.account.state) \(m.account.problem)"); m.account.onChange = {}; m.account.disconnect() }
against("not JSON", .waiting) { Fake.say($0, "hello") }
against("binary", .waiting) { Fake.say($0, "{}", .binary) }
against("ready for another device", .waiting) { Fake.say($0, "{\"type\":\"ready\",\"device\":\"x\",\"revoked\":[]}") }
against("a strange challenge", .waiting) { Fake.say($0, "{\"type\":\"challenge\",\"nonce\":\"a b\\u0000\"}") }
ok(fake.got.isEmpty, "nothing was signed for it")
for (code, w) in [(UInt16(4000), Account.State.stopped), (4001, .signedOut), (4002, .waiting), (4003, .signedOut)] { against("close \(code)", w) { Fake.say($0, "", .close, code) } }
let before = fake.count; fake.greet = { Fake.say($0, "", .close, 4003) }; let z = Mac(nil, "http://127.0.0.1:18091"); z.account.connect(); wait(4) { fake.count > before }; for _ in 0..<4 { wait(1) { false } }; ok(fake.count == before + 1, "no reconnecting after revoked")
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

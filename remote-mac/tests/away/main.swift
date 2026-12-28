// Pairing while away: approval by a trusted viewer, and pairing with a code through the relay. First against a service
// that lies, then against the backend's own dev server. Keys are throwaway: nothing touches the keychain or the settings.
import AppKit
import CryptoKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; var full = false; func load() throws -> Data? { d }; func save(_ x: Data) throws { if full { throw Failure("full") }; d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
func newTrust() -> Trust { try! Trust(vault: Mem()) }
extension Trust { var me: Device { Device(key: identity.publicKey, name: "x") } }

print("--- the backend's test values")
let id7 = "zpfsINQ2YaGbIVyy43ammNC0qiqltMeFTpFr0FCC_O4"
ok(approvalCommit(id7, String(repeating: "n", count: 43)) == "WKGnGfs23myS_mLTsY26VMRvwRK8W7tYBMJCPt1i9zo", "commitment")
ok(approvalCode(new: id7, approver: String(repeating: "T", count: 43), host: String(repeating: "H", count: 43), newNonce: String(repeating: "n", count: 43), approverNonce: String(repeating: "t", count: 43)) == "621853", "code 621853")

print("--- a service that lies")
/// Records what one side sends, and answers everything with ok.
final class Side { let trust = newTrust(); var sent: [(String, [String: Any])] = []; var a: Approval!; var hosts: [Device] = []
    init() { a = Approval(trust: trust) { [unowned self] t, f, d in sent.append((t, f)); d(.success(t == "vouch.start" ? ["vouch": vid] : [:])) }; a.onHost = { [unowned self] in hosts.append($0) } }
    func got(_ t: String) -> [[String: Any]] { sent.filter { $0.0 == t }.map(\.1) }
    func push(_ type: String, _ f: [String: Any] = [:]) { a.handle(["type": "vouch." + type, "vouch": vid].merging(f) { $1 }) } }
let vid = "vouch-0123456789abcdef", tok = String(repeating: "t", count: 43)
func b64(_ d: Device) -> String { base64url(d.spki) }

// Check 2, at the new viewer
let H = newTrust(), other = newTrust(), fakeT = newTrust()
var n = Side(); n.a.ask(H.me)
n.push("accepted", ["approver": fakeT.identity.id, "name": "T", "host_key": b64(other.me), "nonce": tok])
ok(n.got("vouch.reveal").isEmpty && n.a.asking == nil && n.got("vouch.cancel").count == 1, "2: another host's key: nothing is revealed. \(n.a.askStatus)")
for (what, f) in [("the new viewer itself as approver", ["approver": n.trust.identity.id]), ("the host as approver", ["approver": H.identity.id]), ("a short nonce", ["nonce": "abc"]), ("no approver", ["approver": "x"])] as [(String, [String: Any])] {
    n = Side(); let me = n.trust.identity.id; n.a.ask(H.me); var g: [String: Any] = ["approver": fakeT.identity.id, "name": "T", "host_key": b64(H.me), "nonce": tok]; g.merge(f) { $1 }; if what.hasPrefix("the new") { g["approver"] = me }
    n.push("accepted", g); ok(n.got("vouch.reveal").isEmpty && n.a.asking == nil, "2: \(what): nothing is revealed") }
n = Side(); n.a.ask(H.me); let good: [String: Any] = ["approver": fakeT.identity.id, "name": "T", "host_key": b64(H.me), "nonce": tok]
n.push("finished", ["error": NSNull()]); ok(n.a.asking == .waiting(host: "x") && n.trust.hosts.isEmpty, "6: finished before any code changes nothing")
n.push("accepted", good); guard case .code(let c1, _, _)? = n.a.asking else { print("FAIL no code"); exit(1) }
n.push("accepted", good.merging(["nonce": String(repeating: "u", count: 43)]) { $1 }); ok(n.got("vouch.reveal").count == 1 && n.a.asking == .code(c1, approver: "T", host: "x"), "2: a second accept: revealed once, same code")
let start = n.got("vouch.start")[0], reveal = n.got("vouch.reveal")[0]
ok(start["commit"] as? String == approvalCommit(n.trust.identity.id, reveal["nonce"] as! String) && start["nonce"] == nil, "the first message has only the commitment")
n.push("finished", ["error": NSNull()]); ok(n.trust.hosts.isEmpty && n.hosts.isEmpty, "6: the service says it worked: nothing is stored without the user")
n.a.confirm(false); ok(n.trust.hosts.isEmpty && n.a.asking == nil, "6: the user says no: \(n.a.askStatus)"); n.a.confirm(true); ok(n.trust.hosts.isEmpty, "6: a late yes does nothing")
n = Side(); n.a.ask(H.me); n.push("accepted", good); n.push("finished", ["error": NSNull()]); n.a.confirm(true); ok(n.trust.hosts.map(\.key) == [H.identity.publicKey] && n.hosts.count == 1, "6: the user says yes: the chosen host is stored")
let two = [Side(), Side()].map { s -> String in s.a.ask(H.me); s.a.cancelAsking(); s.a.ask(H.me); return s.got("vouch.start").map { $0["commit"] as! String }.joined() }; ok(Set(two).count == 2 && two[0].prefix(43) != two[0].suffix(43), "nonces are new each time")

// Checks 1, 3 and 4, at the approving viewer
let N = newTrust(), nn = String(repeating: "n", count: 43)
func approver() -> Side { let s = Side(); try! s.trust.add(host: Device(key: H.identity.publicKey, name: "Host")); return s }
func ask(_ s: Side, host: String = H.identity.id, device: String = N.identity.id, commit: String = approvalCommit(N.identity.id, nn)) { s.push("requested", ["device": device, "name": "New", "host": host, "commit": commit]) }
func revealTo(_ s: Side, key: Device = N.me, nonce: String = nn) { s.push("revealed", ["key": b64(key), "nonce": nonce]) }
func right(_ s: Side) -> String { approvalCode(new: N.identity.id, approver: s.trust.identity.id, host: H.identity.id, newNonce: nn, approverNonce: s.got("vouch.accept")[0]["nonce"] as! String) }
var t = approver(); ask(t, host: other.identity.id); ok(t.a.requests.isEmpty, "1: a host that is not in the list is not shown")
ask(t, device: t.trust.identity.id); ask(t, device: H.identity.id); ask(t, commit: "short"); ok(t.a.requests.isEmpty, "1: nonsense is not shown")
ask(t); ask(t); ok(t.a.requests.count == 1, "1: a request for a host in the list is shown once"); t.a.handle(["type": "vouch.requested", "vouch": "vouch-another-0123456789", "device": N.identity.id, "name": "New", "host": H.identity.id, "commit": approvalCommit(N.identity.id, nn)]); ok(t.a.requests.map(\.id) == ["vouch-another-0123456789"], "asking again replaces it"); t.a.ignore(t.a.requests[0]); ask(t); revealTo(t); ok(t.a.approving == nil && t.sent.isEmpty, "nothing happens before the user accepts")
t.a.accept(t.a.requests[0]); ok(t.got("vouch.accept")[0]["host_key"] as? String == b64(H.me), "1: the host's key comes from the own list")
revealTo(t, key: other.me); ok(t.a.approving == nil && t.got("vouch.cancel").count == 1, "3: a key that is not the device's: \(t.a.approveStatus)")
t = approver(); ask(t); t.a.accept(t.a.requests[0]); revealTo(t, nonce: tok); ok(t.a.approving == nil && t.got("vouch.cancel").count == 1, "3: a nonce that does not match the commitment ends it")
// The service swaps in a device of its own from the start. Its code cannot match the one on N's screen.
t = approver(); ask(t, device: other.identity.id, commit: approvalCommit(other.identity.id, nn)); t.a.accept(t.a.requests[0]); revealTo(t, key: other.me)
ok({ if case .typing = t.a.approving { return true }; return false }(), "a swapped device gets as far as the code"); t.a.enter(right(t)); ok(t.got("vouch.approve").isEmpty && t.a.approving == nil, "3: but the code from N's screen is wrong for it: \(t.a.approveStatus)")
t = approver(); ask(t); t.a.accept(t.a.requests[0]); revealTo(t); let r = right(t)
ok(!t.a.enter("12345") && !t.a.enter("") && t.a.approving != nil, "an unfinished code is not a try"); let wrong = String(format: "%06d", (Int(r)! + 1) % 1_000_000)
t.a.enter(wrong); t.a.enter(r); revealTo(t); ok(t.got("vouch.approve").isEmpty && t.got("vouch.cancel").count == 1 && t.a.approving == nil, "3: one wrong code ends it, the right one afterwards does nothing")
t = approver(); ask(t); t.a.accept(t.a.requests[0]); revealTo(t); try t.trust.removeHost(H.identity.publicKey); t.a.enter(right(t)); ok(t.got("vouch.approve").isEmpty, "a host removed meanwhile is not approved for")
t = approver(); ask(t); t.a.accept(t.a.requests[0]); revealTo(t); t.push("finished", ["error": NSNull()]); ok({ if case .typing = t.a.approving { return true }; return false }(), "finished before the code changes nothing")
let shown = right(t); t.a.enter(" \(shown.prefix(3)) \(shown.suffix(3))"); let jws = t.got("vouch.approve")[0]["statement"] as! String

// Checks 4 and 5, at the host
func seconds() -> UInt64 { UInt64(Date().timeIntervalSince1970) }
func host(_ trusted: Trust?) -> Side { let s = Side(); _ = trusted.map { try! s.trust.add(viewer: Device(key: $0.identity.publicKey, name: "T")) }; return s }
func deliver(_ s: Side, _ j: String) -> String { s.sent = []; s.push("deliver", ["statement": j]); return s.got("vouch.result")[0]["error"] as? String ?? "accepted" }
let st = try JSONDecoder().decode(Statement.self, from: fromBase64url(String(jws.split(separator: ".")[1]))!)
ok(st.v == 1 && st.iss == t.trust.identity.id && st.host == H.identity.id && st.device == N.identity.id && st.key == b64(N.me) && st.name == "New" && st.exp - st.iat == 600 && st.jti.count == 43, "4: the statement says exactly this")
func made(_ s: Side, _ by: Trust, _ f: (inout Statement) -> Void = { _ in }) -> String { let t0 = seconds(); var x = Statement(iss: by.identity.id, host: s.trust.identity.id, device: N.identity.id, key: b64(N.me), name: "New", jti: randomToken(), iat: t0, exp: t0 + 600); f(&x); return try! x.signed(by: by.identity) }
let T = newTrust(); var h = host(T)
ok(deliver(h, made(h, T) { $0.host = H.identity.id }) == "bad_statement", "5: for another host"); ok(deliver(h, made(h, other)) == "bad_statement", "5: from somebody not in the list")
ok(deliver(h, made(h, other) { $0.iss = T.identity.id }) == "bad_statement", "5: signed by somebody else than it says")
for (what, f) in [("ran out", { $0.iat -= 700; $0.exp -= 700 }), ("lives too long", { $0.exp += 1 }), ("from the future", { $0.iat += 400; $0.exp += 400 }), ("a key that is not the device's", { $0.key = b64(other.me) }), ("the host itself", { $0.device = h.trust.identity.id; $0.key = b64(h.trust.me) }), ("the approver itself", { $0.device = T.identity.id; $0.key = b64(T.me) }), ("another version", { $0.v = 2 }), ("a bad jti", { $0.jti = "" })] as [(String, (inout Statement) -> Void)] { ok(deliver(h, made(h, T, f)) == "bad_statement", "5: \(what)") }
func sealed(_ head: String, _ body: String) -> String { let x = base64url(Data(head.utf8)) + "." + body; return try! x + "." + base64url(T.identity.sign(x)) }
let body = String(made(h, T).split(separator: ".")[1])
for (what, j) in [("another type", sealed(#"{"alg":"ES256","typ":"rd-statement+jwt"}"#, body)), ("another algorithm", sealed(#"{"alg":"none","typ":"rd-vouch+jwt"}"#, body)), ("an unknown must-understand field", sealed(#"{"alg":"ES256","typ":"rd-vouch+jwt","crit":["x"]}"#, body)), ("no signature", "\(base64url(Data(#"{"alg":"ES256","typ":"rd-vouch+jwt"}"#.utf8))).\(body)."), ("a changed body", { var p = made(h, T).split(separator: ".").map(String.init); p[1] = body; return p.joined(separator: ".") }()), ("empty", ""), ("very long", String(repeating: "a", count: 9000))] { ok(deliver(h, j) == "bad_statement", "5: \(what)") }
ok(h.trust.viewers.count == 1, "none of these added anybody")
let once = made(h, T); ok(deliver(h, once) == "accepted" && h.trust.viewer(N.identity.publicKey)?.vouchedBy == [T.identity.id], "5: a right one adds the viewer, with who approved it")
try h.trust.removeViewer(N.identity.publicKey); ok(deliver(h, once) == "bad_statement" && h.trust.viewers.count == 1, "after removing the viewer, the same statement does not bring it back")
let mem = Mem(), again = try Trust(vault: mem); try again.add(viewer: Device(key: T.identity.publicKey, name: "T")); let s2 = { () -> String in let x = Side(); _ = x; let t0 = seconds(); return try! Statement(iss: T.identity.id, host: again.identity.id, device: N.identity.id, key: b64(N.me), name: "New", jti: randomToken(), iat: t0, exp: t0 + 600).signed(by: T.identity) }()
_ = try again.approve(s2, now: seconds()); try again.removeViewer(N.identity.publicKey); let restarted = try Trust(vault: mem); ok((try? restarted.approve(s2, now: seconds())) == nil, "nor after a restart of the app")
mem.full = true; let s3 = { () -> String in let t0 = seconds(); return try! Statement(iss: T.identity.id, host: again.identity.id, device: N.identity.id, key: b64(N.me), name: "New", jti: randomToken(), iat: t0, exp: t0 + 600).signed(by: T.identity) }(); ok((try? restarted.approve(s3, now: seconds())) == nil && restarted.viewers.count == 1, "nobody is added if it cannot be saved")
h = host(T); try h.trust.add(viewer: Device(key: N.identity.publicKey, name: "By code")); ok(deliver(h, made(h, T)) == "accepted" && h.trust.viewer(N.identity.publicKey)?.vouchedBy == nil, "a viewer paired with a code does not come to depend on the approver")

// Removing what a viewer approved: T approved A, A approved B, B approved C. D was paired with a code.
func chain() -> (Side, [Trust]) { let s = host(T), m = (0..<4).map { _ in newTrust() }; var by = T; for x in m[0..<3] { let t0 = seconds(); _ = try! s.trust.approve(Statement(iss: by.identity.id, host: s.trust.identity.id, device: x.identity.id, key: b64(x.me), name: "n", jti: randomToken(), iat: t0, exp: t0 + 600).signed(by: by.identity), now: t0); by = x }; try! s.trust.add(viewer: m[3].me); return (s, m) }
func left(_ s: Side, _ m: [Trust]) -> String { zip("ABCD", m).filter { s.trust.viewer($1.identity.publicKey) != nil }.map { String($0.0) }.joined() + (s.trust.viewer(T.identity.publicKey) != nil ? "T" : "") }
var (s, m) = chain(); ok(s.trust.revoke([T.identity.id]).count == 1 && left(s, m) == "ABCD", "removing only the approver")
ok(s.trust.revoke([T.identity.id], withApproved: [T.identity.id]).count == 3 && left(s, m) == "D", "asking for the rest later still works, directly and indirectly")
(s, m) = chain(); try s.trust.removeViewer(m[1].identity.publicKey); ok(s.trust.revoke([T.identity.id], withApproved: [T.identity.id]).count == 3 && left(s, m) == "D", "also when one in the middle was removed before")
(s, m) = chain(); ok(try s.trust.removeViewer(m[0].identity.publicKey, withApproved: true).count == 3 && left(s, m) == "DT", "removing one at the host with what it approved")
(s, m) = chain(); ok(s.trust.revoke([m[1].identity.id], withApproved: [T.identity.id]).count == 1 && left(s, m) == "ACDT", "what a device approved goes only if that device goes")

print("--- the backend's own service and relay")
let port = 18290, relayPort: UInt16 = 17644, origin = "http://127.0.0.1:\(port)"
let server = Process(), out = Pipe(); var log = ""
server.executableURL = URL(fileURLWithPath: "/usr/bin/env"); server.arguments = ["node", "--disable-warning=ExperimentalWarning", "test/dev-server.ts"]
server.currentDirectoryURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BACKEND"]!)
server.environment = ProcessInfo.processInfo.environment.merging(["PORT": "\(port)", "RELAY_PORT": "\(relayPort)"]) { $1 }
server.standardOutput = out; out.fileHandleForReading.readabilityHandler = { f in let x = String(decoding: f.availableData, as: UTF8.self); DispatchQueue.main.async { log += x } }
try server.run(); wait(10) { log.contains("relay 127.0.0.1") }
if !log.contains("relay 127.0.0.1") { print("FAIL the dev server did not start"); server.terminate(); exit(1) }

/// As the app connects the parts.
final class Mac { let trust = newTrust(), account: Account, door: RelayHost, approval: Approval; var host: Host?, code: PairingHost?, pairing: RelayPairing?, connector: Connector?, added: [Device] = [], viewer: String?, ended: [Data] = []
    init() { let account = Account(origin: origin, trust: trust); self.account = account; door = RelayHost(trust: trust); approval = Approval(trust: trust) { account.call($0, $1, done: $2) }
        door.host = { [unowned self] in host }; door.pairing = { [unowned self] in code }; approval.onHost = { [unowned self] in added.append($0) }
        account.onRevoked = { [unowned self] a, b in for k in trust.revoke(a, withApproved: b) { ended.append(k); host?.dismiss(k) } }
        account.onPush = { [unowned self] m in switch m["type"] as? String { case "session.offer": door.offer(m, account: account); case "session.rejected": connector?.rejected(m); pairing?.rejected(m); default: approval.handle(m) } }
        account.signIn(provider: "google") { u in URLSession(configuration: .ephemeral).dataTask(with: u).resume() }; wait(8) { self.account.state == .online || self.account.state == .signedOut } }
    var id: String { trust.identity.id }
    func share(_ p: UInt16) { var o = Host.Options(identity: trust.identity, trusted: { [trust] in trust.viewer($0)?.name }, port: p, loopbackOnly: true, advertise: false, dryRunInput: true)
        o.makeSource = { q, _ in TestSource(queue: q, width: 1280, height: 720) }; o.makePointer = { TestPointer() }; let x = Host(o); x.onViewer = { v in DispatchQueue.main.async { self.viewer = v } }; try! x.start(); host = x; wait(2) { x.listeningPort != 0 } }
    func show(_ p: UInt16) -> PairingHost { let x = PairingHost(trust: trust, sharingPort: 47100) { _ in DispatchQueue.main.async { self.code = nil } }; code = x; try! x.start(port: p, loopbackOnly: true); wait(2) { x.listeningPort != 0 }; return x }
    func sees(_ o: Mac) -> AccountDevice { wait(4) { self.account.devices.contains { $0.id == o.id && $0.online } }; return account.devices.first { $0.id == o.id }! }
    func pair(_ o: Mac, _ code: String) -> String { var out: String?; pairing = RelayPairing(with: sees(o), code: PairingCode.normalize(code)!, trust: trust, account: account) { r in switch r { case .success: out = "paired"; case .failure(let e): out = e.localizedDescription } }; pairing!.start(); wait(12) { out != nil }; return out ?? "no answer" }
    var route: Route?, frames = 0, why: String?
    func control(_ o: Mac) -> String { route = nil; frames = 0; why = nil; let c = Connector(to: trust.hosts.first { $0.id == o.id } ?? o.trust.me, direct: { nil }, trust: trust, account: account, alwaysRelay: false); connector = c
        c.prepare = { v in v.onPicture = { _, _ in DispatchQueue.main.async { self.frames += 1 } } }; c.onConnected = { self.route = $1 }; c.onEnd = { self.why = $0 }; c.start(); wait(8) { self.why != nil || self.frames > 20 }; return why ?? "\(route!.rawValue), over 20 frames: \(frames > 20)" }
    var typing: Bool { if case .typing = approval.approving { return true }; return false }
    var code6: String? { if case .code(let c, _, _) = approval.asking { return c }; return nil }
    var confirming: Bool { if case .confirm = approval.asking { return true }; return false }
}
let mh = Mac(), mt = Mac(), mn = Mac(), mx = Mac(); ok([mh, mt, mn, mx].allSatisfy { $0.account.state == .online }, "four Macs signed in"); mh.share(47181)

ok(mt.pair(mh, "ABCDE-FGHJK-LMNPQ-RSTUV").contains("not_pairing"), "pairing while no code is shown: refused"); ok(mh.trust.viewers.isEmpty && mh.viewer == nil, "and it did not reach sharing")
var p = mh.show(47182); var w = mt.pair(mh, "ABCDE-FGHJK-LMNPQ-RSTUV"); ok(w.contains("did not accept the pairing code") && mt.trust.hosts.isEmpty && mh.trust.viewers.isEmpty, "a wrong code: \(w)")
w = mt.pair(mh, p.code); ok(w == "paired" && mh.trust.viewers.map(\.id) == [mt.id] && mt.trust.hosts.map(\.id) == [mh.id], "the right code through the relay: \(w)"); ok(mt.trust.hosts.first?.address == nil, "no address is kept")
ok(mh.viewer == nil, "pairing never reached screen sharing"); let used = p.code; w = mn.pair(mh, used); ok(w != "paired" && mn.trust.hosts.isEmpty, "the code works once: \(w)")
w = mt.control(mh); ok(mt.route == .relay && mt.frames > 20, "then it connects: \(w)"); mt.connector!.cancel(); wait(2) { mh.viewer == nil }
// The code of another Mac than the chosen one, as if the service had swapped them.
let px = mx.show(47183); mh.code = px; mh.door.pairing = { px }; w = mn.pair(mh, px.code); ok(w.contains("another Mac") && mn.trust.hosts.isEmpty, "a code from another Mac than the chosen one: \(w)"); mh.code = nil; mh.door.pairing = { mh.code }; for v in mx.trust.viewers { try mx.trust.removeViewer(v.key) }

ok(mn.control(mh).contains("not_trusted"), "the new viewer has no access yet")
func approve(_ n: Mac, _ t: Mac) { n.approval.ask(Device(key: n.sees(mh).key, name: "Host")); wait(3) { !t.approval.requests.isEmpty }; wait(3) { t.approval.requests.contains { $0.device == n.id } }; if let r = t.approval.requests.first(where: { $0.device == n.id }) { t.approval.accept(r) }; wait(3) { n.code6 != nil && t.typing } }
approve(mn, mt); ok(mn.code6 != nil && mt.typing, "a request reaches the trusted viewer, the new one shows \(mn.code6 ?? "no code")"); ok(mx.approval.requests.isEmpty, "a Mac that is not paired with the host shows no request")
mt.approval.enter(mn.code6 == "000000" ? "000001" : "000000"); wait(3) { mn.approval.asking == nil }; ok(mn.approval.asking == nil && mh.trust.viewers.count == 1, "a wrong code ends it on both: \(mn.approval.askStatus)")
approve(mn, mt); mt.approval.enter(mn.code6 ?? ""); wait(3) { mn.confirming }; ok(mn.confirming && mt.approval.approveStatus.hasPrefix("Code accepted"), "the right code: \(mt.approval.approveStatus)")
ok(mh.trust.viewer(mn.trust.identity.publicKey)?.vouchedBy == [mt.id] && mn.trust.hosts.isEmpty, "the host stored it with who approved it, the new viewer still waits for its user")
mn.approval.confirm(true); w = mn.control(mh); ok(mn.route == .relay && mn.frames > 20, "after the user confirms, it connects: \(w)")
approve(mx, mn); mn.approval.enter(mx.code6 ?? ""); wait(3) { mx.confirming }; mx.approval.confirm(true); ok(mh.trust.viewer(mx.trust.identity.publicKey)?.vouchedBy == [mn.id, mt.id], "the approved viewer can approve another one")

approve(mn, mt); ok(mt.typing, "asked once more"); mn.approval.cancelAsking(); wait(3) { mt.approval.approving == nil }; ok(mt.approval.approving == nil && mt.approval.approveStatus.contains("cancelled"), "cancelled at the new viewer: \(mt.approval.approveStatus)")
mn.approval.life = 1; mn.approval.ask(mh.trust.me); wait(3) { mn.approval.asking == nil }; ok(mn.approval.askStatus.contains("in time"), "nobody answers: \(mn.approval.askStatus)")

// The approving viewer was stolen. A host that was offline learns of it when it comes back.
var over = false; mx.account.revoke(mt.id, withApproved: true) { e in ok(e == nil, "removing the first viewer with all it approved"); over = true }; wait(3) { over && mh.trust.viewers.isEmpty && mn.why != nil }
ok(mh.trust.viewers.isEmpty && Set(mh.ended) == Set([mt, mn, mx].map(\.trust.identity.publicKey)), "the host removed all three"); ok(mn.why?.contains("no longer trusts") == true, "and the running session ended: \(mn.why ?? "still running")")
mh.account.disconnect(); let t0 = seconds(); _ = try? mh.trust.add(viewer: Device(key: mt.trust.identity.publicKey, name: "T")); _ = try mh.trust.approve(Statement(iss: mt.id, host: mh.id, device: mn.id, key: b64(mn.trust.me), name: "N", jti: randomToken(), iat: t0, exp: t0 + 600).signed(by: mt.trust.identity), now: t0)
ok(mh.trust.viewers.count == 2, "(a host that had missed it)"); mh.account.connect(); wait(4) { mh.trust.viewers.isEmpty }; ok(mh.trust.viewers.isEmpty, "is told when it connects")
mx.approval.ask(mh.trust.me); wait(2) { mx.approval.asking == .waiting(host: "x") }; mn.account.disconnect(); mx.approval.cancelAsking(); wait(3) { mx.account.devices.first { $0.id == mn.id }?.online == false }
mx.approval.ask(mh.trust.me); wait(3) { mx.approval.asking == nil }; ok(mx.approval.askStatus.contains("None of your other Macs"), "no other Mac online: \(mx.approval.askStatus)")
server.terminate(); server.waitUntilExit(); mh.host!.stop()
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

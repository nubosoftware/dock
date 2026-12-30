// When an update may be installed. Keys are throwaway: nothing touches the keychain or the app's settings.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }

// The clock is a number, so that nothing waits.
final class Desk {
    var now = 1000.0, busy = false, closes = true, installs = 0, closed = 0, opened = 0, armed = 0, disarmed = 0
    let u: Updates
    init(automatic: Bool = true) {
        u = Updates(); u.present = true; u.automatic = automatic
        u.clock = { [unowned self] in now }; u.busy = { [unowned self] in busy }
        u.close = { [unowned self] in closed += 1; return closes }; u.reopen = { [unowned self] in opened += 1 }
        u.arm = { [unowned self] in armed += 1; return { self.disarmed += 1 } }
        u.start()
    }
    func ready(clicked: Bool = false) { u.ready("9.9", clicked: clicked) { [unowned self] in installs += 1 } }
    func after(_ s: Double) { now += s; u.tick() }
}

var d = Desk(); d.ready(); ok(d.installs == 0, "automatic: not at once")
d.after(599); ok(d.installs == 0, "automatic: not after 599 s"); d.after(1); ok(d.installs == 1 && d.closed == 1 && d.armed == 1, "automatic: after 600 s without a session")
d = Desk(); d.after(5000); d.ready(); ok(d.installs == 1, "automatic: at once if it was quiet for long")
d = Desk(); d.ready(); d.busy = true; d.after(5000); ok(d.installs == 0 && d.closed == 0, "never during a session")
d.busy = false; d.after(1); ok(d.installs == 0, "not right after the session"); d.after(598); ok(d.installs == 0, "nor 599 s after it"); d.after(2); ok(d.installs == 1, "but 600 s after it")
d = Desk(); d.after(5000); d.u.touch(); d.ready(); ok(d.installs == 0, "a session that ended before the update came counts too")

d = Desk(automatic: false); d.ready(); d.after(9999); ok(d.installs == 0, "switched off: never by itself")
d.u.installNow(); ok(d.installs == 1, "switched off: a click installs at once")
d = Desk(automatic: false); d.busy = true; d.ready(clicked: true); d.after(5000); ok(d.installs == 0, "a click during a session waits")
d.busy = false; d.after(59); ok(d.installs == 0, "and for a viewer that comes back"); d.after(2); ok(d.installs == 1, "then installs")
d = Desk(); d.u.automatic = true; d.ready(); d.u.automatic = false; d.after(9999); ok(d.installs == 0, "switched off while one waits: not installed")

d = Desk(); d.closes = false; d.after(5000); d.ready(); ok(d.installs == 0 && d.armed == 0 && d.closed == 1, "somebody connects just then: not installed")
d.closes = true; d.after(599); ok(d.installs == 0, "and that counts as a session"); d.after(1); ok(d.installs == 1, "installed later")

d = Desk(); d.after(5000); d.ready(); d.after(119); ok(d.opened == 0 && d.u.installing, "waits for the app to quit"); d.after(1)
ok(d.opened == 1 && d.disarmed == 1 && !d.u.installing, "still running after 120 s: shares again, and nothing opens the app later"); d.after(599); ok(d.installs == 1, "does not try again at once"); d.after(1); ok(d.installs == 2, "tries again later")
d = Desk(); d.after(5000); d.ready(); d.u.dropped(); ok(d.opened == 1 && d.disarmed == 1 && !d.u.installing, "the installer gave up: shares again"); d.after(9999); ok(d.installs == 1 && d.u.note == nil, "and forgets the update")
d = Desk(); ok(d.u.note == nil, "no note without an update"); d.u.available("9.9"); ok(d.u.note?.text.contains("9.9") == true && d.u.note?.button != nil, "an available version is shown")

// A real host and viewer.
let ht = try Trust(vault: Mem()), vt = try Trust(vault: Mem())
try ht.add(viewer: Device(key: vt.identity.publicKey, name: "One"))
func host() -> Host {
    var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: 47191, loopbackOnly: true, advertise: false, dryRunInput: true)
    o.makeSource = { q, _ in TestSource(queue: q, width: 640, height: 360) }; o.makePointer = { nil }
    let h = Host(o); try! h.start(); wait(2) { h.listeningPort != 0 }; return h
}
func connect() -> (up: () -> Bool, over: () -> Bool, c: Connector) {
    var up = false, over = false
    let c = Connector(to: Device(key: ht.identity.publicKey, name: "Host"), direct: { .hostPort(host: "127.0.0.1", port: 47191) }, trust: vt, account: nil, alwaysRelay: false)
    c.onConnected = { _, _ in up = true }; c.onEnd = { _ in up = false; over = true }; c.start()
    wait(5) { up || over }
    return ({ up }, { over }, c)
}
var h = host(), v = connect(); ok(v.up(), "connected")
ok(!h.isIdle && !h.closeIfIdle() && h.listeningPort != 0, "a host with a viewer does not close"); wait(1) { false }; ok(v.up(), "and the session goes on")
v.c.cancel(); wait(3) { h.isIdle }; ok(h.isIdle, "idle after the viewer left")
ok(h.closeIfIdle() && h.listeningPort == 0, "then it closes"); v = connect(); ok(!v.up(), "and nobody gets in")
h.stop(); h = host(); v = connect(); ok(v.up(), "a new host lets them in again"); v.c.cancel(); h.stop()

ok(KeychainVault.service(for: "com.nubosoftware.dock") == "com.nubosoftware.dock" && PasswordVault.service(for: "com.nubosoftware.dock") == "com.nubosoftware.dock.unlock", "the released app keeps its keychain items")
ok(KeychainVault.service(for: "com.example.other") == "com.example.other", "another app has its own")
ok(readOnlyPlace(URL(fileURLWithPath: "/System/Library")) && !readOnlyPlace(FileManager.default.temporaryDirectory), "a volume that cannot be written is noticed")
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

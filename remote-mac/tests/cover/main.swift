// Black screens over a real connection, with a stand-in for the screens: nothing on this Mac turns black, is blocked or gets locked.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
func pause(_ s: Double) { let e = Date().addingTimeInterval(s); while Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
final class Fake: ScreenCover {
    var onWayOut: () -> Void = {}, onFail: () -> Void = {}, works = true, black = false, hold = 0.0, log: [String] = []
    func cover(_ done: @escaping (Bool) -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + hold) { self.black = self.works; self.log.append("cover"); done(self.works) } }
    func uncover(lock: Bool, _ done: @escaping (Bool) -> Void) { DispatchQueue.main.async { self.black = false; self.log.append(lock ? "lock" : "show"); done(true) } }
}
let ht = try Trust(vault: Mem()), vt = try Trust(vault: Mem()); try ht.add(viewer: Device(key: vt.identity.publicKey, name: "One"))
let fake = Fake(); var sources: [FrameSource] = []
func host(_ port: UInt16, control: Bool = true) -> Host {
    var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, allowControl: control, dryRunInput: true)
    o.makeSource = { q, _ in let s = TestSource(queue: q, width: 640, height: 360); DispatchQueue.main.async { sources.append(s) }; return s }
    o.makePointer = { TestPointer() }; o.makeCover = { fake }; o.coverSeconds = 1.5
    let h = Host(o); try! h.start(); wait(2) { h.listeningPort != 0 }; return h
}
final class See { let v = Viewer(); var s = Viewer.CoverState(), up = false, why: String?
    init(_ port: UInt16) { v.onConnected = { DispatchQueue.main.async { self.up = true } }; v.onClosed = { w in DispatchQueue.main.async { self.why = w } }; v.watchCover { s in DispatchQueue.main.async { self.s = s } }
        v.connect(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!), identity: vt.identity, hostKey: ht.identity.publicKey); wait(5) { self.up || self.why != nil } } }
/// The capture fails: the session ends, and the viewer may come back.
func lose(_ v: See) { sources.last!.onStop?("test"); wait(3) { v.why != nil } }

var h = host(47221), a = See(47221)
wait(3) { a.s.can }; ok(a.s == .init(can: true), "the host says that it can do this")
a.v.setCover(true); wait(3) { a.s.on }; ok(a.s.on && fake.black, "black")
a.v.setCover(false); wait(3) { !a.s.on }; ok(!fake.black && fake.log == ["cover", "show"], "shown again, without locking"); fake.log = []
a.v.setCover(true); wait(3) { a.s.on }; lose(a); ok(a.v.mayReturn && fake.black, "still black after the connection was lost")
a = See(47221); wait(3) { a.s.on }; ok(a.s.on, "the viewer that comes back knows"); pause(2); ok(fake.black && fake.log == ["cover"], "and it stays black with it")
lose(a); wait(2) { !fake.black }; ok(fake.log == ["cover", "lock"], "locked when nobody came back"); fake.log = []
a = See(47221); wait(3) { a.s.can }; ok(!a.s.on, "not black in the next session")
a.v.setCover(true); wait(3) { a.s.on }; var t = Date(); a.v.close(); wait(2) { !fake.black }; ok(fake.log == ["cover", "lock"] && Date().timeIntervalSince(t) < 1, "locked at once when the viewer closes the window"); wait(2) { a.why != nil }; fake.log = []
a = See(47221); wait(3) { a.s.can }; a.v.close(); wait(2) { a.why != nil }; pause(0.2); ok(fake.log.isEmpty, "closing locks nothing when the screen was not black")
a = See(47221); wait(3) { a.s.can }; a.v.setCover(true); wait(3) { a.s.on }; fake.onWayOut(); wait(3) { a.why != nil }; wait(1) { !fake.black }
ok(!a.v.mayReturn && fake.log == ["cover", "lock"], "somebody there takes it back: locked, and \(a.why ?? "-")"); fake.log = []
a = See(47221); wait(3) { a.s.can }; a.v.setCover(true); wait(3) { a.s.on }; lose(a); fake.onWayOut(); wait(1) { !fake.black }; ok(fake.log == ["cover", "lock"], "also while the viewer is away"); fake.log = []
a = See(47221); wait(3) { a.s.can }; fake.works = false; a.v.setCover(true); wait(3) { a.s.failed }; ok(a.s.failed && !a.s.on, "the viewer learns that it did not work")
fake.works = true; a.v.setCover(true); wait(3) { a.s.on }; ok(a.s == .init(can: true, on: true), "and can try again"); fake.log = []
fake.onFail(); wait(3) { a.s.failed }; ok(a.s.failed && !a.s.on && fake.log == ["lock"], "a screen that does not stay black: locked, and the viewer knows"); fake.log = []
a.v.setCover(true); wait(3) { a.s.on }; h.disconnect(); wait(2) { !fake.black }; ok(fake.log == ["cover", "lock"], "locked when disconnected there"); fake.log = []
a = See(47221); wait(3) { a.s.can }; a.v.setCover(true); wait(3) { a.s.on }; t = Date(); h.stop(); wait(2) { !fake.black }; ok(fake.log == ["cover", "lock"] && Date().timeIntervalSince(t) < 1, "locked when sharing stops"); fake.log = []
// Asked for, and no longer wanted before the screens are black. The app drops its host as soon as sharing stops.
h = host(47223); a = See(47223); wait(3) { a.s.can }; fake.hold = 0.3
a.v.setCover(true); a.v.setCover(false); wait(3) { fake.log.count == 2 }; ok(fake.log == ["cover", "show"] && !fake.black, "turned off while they turn black: shown again"); fake.log = []
a.v.setCover(true); pause(0.1); t = Date(); a.v.close(); wait(2) { fake.log.count == 2 }; ok(fake.log == ["cover", "lock"] && !fake.black && Date().timeIntervalSince(t) < 1, "the viewer closes the window meanwhile: locked at once"); wait(2) { a.why != nil }; fake.log = []
a = See(47223); wait(3) { a.s.can }; a.v.setCover(true); pause(0.1); h.stop(); h = host(47224); wait(2) { fake.log.count == 2 }; ok(fake.log == ["cover", "lock"] && !fake.black, "sharing stops meanwhile: locked"); fake.log = []; fake.hold = 0; h.stop()
h = host(47222, control: false); a = See(47222); pause(0.5); ok(a.up && !a.s.can, "not offered to a viewer that may only look"); a.v.setCover(true); pause(0.3); ok(fake.log.isEmpty, "nor done"); h.stop()

print("--- whose input is blocked")
let c = Cover(); var outs = 0; c.onWayOut = { outs += 1 }
func key(_ code: CGKeyCode, _ f: CGEventFlags, device: Bool) -> CGEvent { let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!; e.flags = f; e.setIntegerValueField(.eventSourceUnixProcessID, value: device ? 0 : 1234); return e }
let chord: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
ok(c.blocks(.keyDown, key(0, [], device: true)), "this Mac's own keyboard"); ok(!c.blocks(.keyDown, key(0, [], device: false)), "not what programs send")
ok(!c.blocks(.keyDown, key(53, chord, device: false)) && outs == 0, "the viewer cannot press the way out"); ok(c.blocks(.keyDown, key(53, chord, device: true)) && outs == 1, "somebody here can")
ok(ScreenLock.available, "macOS still has the function that locks"); ok(!Cover.screens().contains { Cover.isBlack($0) }, "no screen is black now")
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

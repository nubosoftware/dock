// Virtual screens over a real connection, with a stand-in: the screens of this Mac are left alone.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
func pause(_ s: Double) { let e = Date().addingTimeInterval(s); while Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
let real = CGSize(width: 640, height: 360)
final class Fake: ExtraScreen { var onEnd: () -> Void = {}, works = true, size = real, log: [String] = [], capturing = 0, clash = false
    func show(width: Int, height: Int, retina: Bool, _ done: @escaping (Bool) -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in if capturing > 0 { clash = true }; log.append("\(width)x\(height)\(retina ? "@2" : "")"); size = works ? CGSize(width: width, height: height) : real; done(works) } }
    func hide(_ done: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in if capturing > 0 { clash = true }; log.append("none"); size = real; done() } } }
let fake = Fake()
/// Captures whatever the main screen is now, and fails if that changes underneath.
final class Capture: FrameSource { var onFrame: ((CVPixelBuffer, UInt64) -> Void)? { didSet { t.onFrame = onFrame } }; var onStop: ((String) -> Void)?; let t: TestSource
    init(_ q: DispatchQueue) { let s = fake.size; t = TestSource(queue: q, width: Int(s.width), height: Int(s.height)); fake.capturing += 1; all.append(self) }
    func start() { t.start() }; func stop() { t.stop(); if !stopped { stopped = true; fake.capturing -= 1 } }; var stopped = false }
var all: [Capture] = []
let ht = try Trust(vault: Mem()), vt = try Trust(vault: Mem()); try ht.add(viewer: Device(key: vt.identity.publicKey, name: "One"))
func host(_ port: UInt16, control: Bool = true, can: Bool = true) -> Host { var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, allowControl: control, dryRunInput: true)
    o.makeSource = { q, _ in Capture(q) }; o.makePointer = { TestPointer() }; o.makeScreen = can ? { fake } : nil; o.coverSeconds = 1.5; let h = Host(o); try! h.start(); wait(2) { h.listeningPort != 0 }; return h }
final class See { let v = Viewer(); var s = Viewer.ScreenState(), up = false, why: String?, size = CGSize.zero
    init(_ port: UInt16) { v.onPicture = { b, _ in let z = CGSize(width: CVPixelBufferGetWidth(b), height: CVPixelBufferGetHeight(b)); DispatchQueue.main.async { self.size = z } }; v.onConnected = { DispatchQueue.main.async { self.up = true } }; v.onClosed = { w in DispatchQueue.main.async { self.why = w } }; v.watchScreen { s in DispatchQueue.main.async { self.s = s } }
        v.connect(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!), identity: vt.identity, hostKey: ht.identity.publicKey); wait(5) { self.up || self.why != nil } }
    func sees(_ w: Int, _ h: Int) -> Bool { wait(3) { self.size == CGSize(width: w, height: h) }; return size == CGSize(width: w, height: h) } }
func lose(_ v: See) { all.last { !$0.stopped }!.onStop?("test"); wait(3) { v.why != nil } }

var h = host(47241), a = See(47241)
wait(3) { a.s.can }; ok(a.s == .init(can: true) && a.sees(640, 360), "the host can do this, and shows its own screen")
a.v.setScreen(CGSize(width: 1000, height: 700)); ok(a.sees(1000, 700) && a.s.on && fake.log == ["1000x700@2"], "the picture has the new size, in the same session")
for w in [1100, 1200, 1300] { a.v.setScreen(CGSize(width: w, height: 700), retina: false) }; ok(a.sees(1300, 700) && fake.log.count == 3 && fake.log.last == "1300x700", "sizes that come quickly: only the last one of those that wait")
a.v.setScreen(CGSize(width: 100, height: 9000)); ok(a.sees(640, 2400), "no smaller or larger than it can be")
a.v.setScreen(nil); ok(a.sees(640, 360) && !a.s.on && fake.log.last == "none", "off again"); ok(!fake.clash && a.why == nil, "nothing was captured while the screens changed"); fake.log = []
a.v.setScreen(CGSize(width: 1000, height: 700)); wait(3) { a.s.on }; lose(a); pause(0.3); ok(a.v.mayReturn && fake.log == ["1000x700@2"], "stays for a while after the connection was lost")
a = See(47241); wait(3) { a.s.on }; pause(1.7); ok(a.s.on && a.sees(1000, 700) && fake.log.count == 1, "the viewer that comes back finds it"); lose(a); wait(2) { fake.log.count == 2 }; ok(fake.log.last == "none", "gone when nobody came back"); fake.log = []
a = See(47241); wait(3) { a.s.can }; a.v.setScreen(CGSize(width: 1000, height: 700)); wait(3) { a.s.on }; let t = Date(); a.v.close(); wait(2) { fake.log.count == 2 }; ok(fake.log.last == "none" && Date().timeIntervalSince(t) < 1, "gone at once when the viewer closes the window"); wait(2) { a.why != nil }; fake.log = []
a = See(47241); wait(3) { a.s.can }; fake.works = false; a.v.setScreen(CGSize(width: 1000, height: 700)); wait(3) { a.s.failed }; ok(a.s.failed && !a.s.on && a.sees(640, 360) && a.why == nil, "it did not work: the viewer knows, and still sees the real screen"); fake.works = true
a.v.setScreen(CGSize(width: 1000, height: 700)); wait(3) { a.s.on }; ok(a.s == .init(can: true, on: true), "and can try again"); fake.log = []
h.stop(); wait(2) { !fake.log.isEmpty }; ok(fake.log == ["none"], "gone when sharing stops"); fake.log = []
h = host(47247); a = See(47247); wait(3) { a.s.can }; a.v.setScreen(CGSize(width: 1000, height: 700)); pause(0.05); let t2 = Date(); a.v.close(); wait(2) { fake.log.count == 2 }; ok(fake.log == ["1000x700@2", "none"] && Date().timeIntervalSince(t2) < 1, "gone at once when the viewer closes the window while it is made"); wait(2) { a.why != nil }; fake.log = []; h.stop()
// The app drops its host as soon as sharing stops.
h = host(47245); a = See(47245); wait(3) { a.s.can }; a.v.setScreen(CGSize(width: 1000, height: 700)); pause(0.05); h.stop(); h = host(47246); wait(2) { fake.log.count == 2 }; ok(fake.log == ["1000x700@2", "none"], "gone when sharing stops while it is made"); fake.log = []; h.stop()
h = host(47242, control: false); a = See(47242); pause(0.4); a.v.setScreen(real); pause(0.3); ok(a.up && !a.s.can && fake.log.isEmpty, "not for a viewer that may only look"); h.stop()
h = host(47243, can: false); a = See(47243); pause(0.4); ok(a.up && !a.s.can, "not offered where macOS cannot do it"); h.stop()
ok(VirtualScreen.available, "this macOS can do it")

print("--- what a connection does by itself")
typealias C = Viewer.CoverState; typealias L = Viewer.LockState; typealias S = Viewer.ScreenState
var u = StartUp(black: true); ok(!u.covers(C()) && !u.mayFit, "nothing before the host says what it can do")
ok(u.covers(C(can: true)), "black comes first"); u.lock = L(can: true, locked: true); u.screen = S(can: true); ok(!u.covers(C(can: true)) && !u.mayFit, "asked for once, and the virtual screen waits for it")
_ = u.covers(C(can: true, on: true)); ok(!u.mayFit, "and for unlocking"); u.lock.locked = false; ok(u.mayFit, "then it comes")
u = StartUp(black: true); _ = u.covers(C(can: true)); _ = u.covers(C(can: true, failed: true)); u.screen = S(can: true); ok(u.mayFit, "also when the screens did not turn black"); ok(!u.covers(C(can: true)), "which is not tried again")
u = StartUp(black: false); u.lock = L(can: false, locked: true); u.screen = S(can: true); ok(!u.covers(C(can: true)) && u.mayFit, "without a black screen, and where this Mac cannot unlock")

print("--- the window")
func window() -> NSWindow { let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false); w.isReleasedWhenClosed = false; return w }
let id = "test-\(UUID().uuidString)"
var w1 = window(); ok(!RemoteFrame.restore(w1, id), "nothing is remembered for a new Mac")
h = host(47244); let v = Viewer(), view = RemoteView(viewer: v); var first: [CGSize] = []
view.onFirstPicture = { first.append($0) }; w1.contentView = view
v.connect(to: .hostPort(host: "127.0.0.1", port: 47244), identity: vt.identity, hostKey: ht.identity.publicKey); wait(5) { !first.isEmpty }; pause(0.3)
ok(first == [CGSize(width: 640, height: 360)], "the first picture tells its size, once"); RemoteFrame.shape(w1, first.first ?? .zero); ok(w1.contentView!.bounds.size == CGSize(width: 1280, height: 720), "a new window gets its shape")
ok(w1.contentAspectRatio == .zero, "and may have any other shape later"); v.close(); h.stop()
w1.setFrame(NSRect(x: 60, y: 90, width: 700, height: 640), display: false); let kept = w1.frame; RemoteFrame.keep(w1, id)
var w2 = window(); ok(RemoteFrame.restore(w2, id) && w2.frame == kept, "place and size come back"); w2 = window(); ok(!RemoteFrame.restore(w2, id + "x"), "for that Mac only")
NSWindow.removeFrame(usingName: "remote \(id)")
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

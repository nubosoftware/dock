// Unlocking, with a stand-in for the lock screen: nothing is typed on this Mac, and its keychain and lock are left alone.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
func pause(_ s: Double) { let e = Date().addingTimeInterval(s); while Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }

print("--- typing")
/// A lock screen: a field, a right password, and what reached it and what came after it opened.
final class Screen { var locked = true, field = true, text = "", right = "", leaked = 0, returns = 0, openAfter = Int.max, keys = 0, events: [CGEvent] = []
    func take(_ e: CGEvent) { guard e.type == .keyDown else { return }; events.append(e)
        let code = e.getIntegerValueField(.keyboardEventKeycode); if !locked { leaked += 1; return }
        if code == 51 { text = "" } else if code == 36 { returns += 1; if text == right { locked = false }; text = "" } else { var n = 0, u = [UniChar](repeating: 0, count: 8); e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &u); text += String(utf16CodeUnits: u, count: n); keys += 1; if keys == openAfter { locked = false } } } }
func unlock(_ s: Screen, _ p: String) -> UnlockResult { let u = Unlocker(locked: { s.locked }, field: { s.field }, post: { s.take($0) }, patience: (0.3, 0.3)); var r: UnlockResult?; u.unlock(p) { x in DispatchQueue.main.async { r = x } }; wait(3) { r != nil }; return r! }
let hard = "Aé1 ש€\"\\😀z"
var s = Screen(); s.right = hard; s.text = "old"; ok(unlock(s, hard) == .open && !s.locked && s.leaked == 0, "opens, with any characters and something typed there before")
s = Screen(); s.right = "right"; ok(unlock(s, "wrong") == .wrong && s.returns == 1, "a wrong one is tried once")
s = Screen(); s.field = false; ok(unlock(s, "secret") == .untyped && s.text == "" && s.returns == 0, "nothing is typed without a password field")
s = Screen(); s.locked = false; ok(unlock(s, "secret") == .open && s.events.isEmpty, "nor when it is not locked")
s = Screen(); s.openAfter = 3; ok(unlock(s, "secret") == .open && s.keys == 3 && s.leaked == 0, "stops when somebody unlocks it meanwhile")
// What AppKit's own password field makes of these events.
let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40), styleMask: .titled, backing: .buffered, defer: false), f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24)); w.contentView!.addSubview(f); w.makeFirstResponder(f)
s = Screen(); s.right = "-"; _ = unlock(s, hard); for e in s.events where e.getIntegerValueField(.keyboardEventKeycode) == 0 { if let n = NSEvent(cgEvent: e) { f.currentEditor()?.keyDown(with: n) } }
ok(f.stringValue == hard, "a password field of macOS gets the same characters")

print("--- between two sides")
final class Fake: ScreenOpener { var isLocked = true, right = "pass wörd", got: [String] = [], result: UnlockResult?, hold = 0.0
    func unlock(_ p: String, _ done: @escaping (UnlockResult) -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + hold) { self.got.append(p); if let r = self.result { return done(r) }; if p == self.right { self.isLocked = false }; done(p == self.right ? .open : .wrong) } } }
let ht = try Trust(vault: Mem()), vt = try Trust(vault: Mem()); try ht.add(viewer: Device(key: vt.identity.publicKey, name: "One")); let fake = Fake(); var inputs = 0
func host(_ port: UInt16, control: Bool = true) -> Host { var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, allowControl: control, dryRunInput: true)
    o.makeSource = { q, _ in TestSource(queue: q, width: 640, height: 360) }; o.makePointer = { TestPointer() }; o.opener = fake; o.onInput = { _ in DispatchQueue.main.async { inputs += 1 } }; let h = Host(o); try! h.start(); wait(2) { h.listeningPort != 0 }; return h }
var saved: String?, asked: [String] = [], said: [String] = [], offered = false
func flow() -> UnlockFlow { let f = UnlockFlow(); f.load = { saved }; f.save = { saved = $0; return true }; f.forget = { saved = nil }; f.ask = { asked.append($0) }; f.say = { said.append($0) }; f.offer = { offered = $0 }; return f }
final class See { let v = Viewer(), f: UnlockFlow; var up = false, over = false, s = Viewer.LockState()
    init(_ port: UInt16, _ f: UnlockFlow) { self.f = f; f.send = { [v] in v.unlock($0) }; v.onConnected = { DispatchQueue.main.async { self.up = true } }; v.onClosed = { _ in DispatchQueue.main.async { self.over = true; f.lost() } }; v.watchLock { s in DispatchQueue.main.async { self.s = s; f.heard(s) } }
        v.connect(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!), identity: vt.identity, hostKey: ht.identity.publicKey); wait(5) { self.up } }
    func close() { v.close(); wait(2) { over } } }
var h = host(47231), fl = flow(), a = See(47231, fl)
wait(3) { offered }; pause(0.2); ok(offered && fake.got.isEmpty && asked.isEmpty, "locked: offered, and nothing is sent or asked by itself")
fl.click(); ok(asked == [""], "a click asks"); fl.entered("nope", keep: true); wait(3) { asked.count == 2 }; ok(fake.got == ["nope"] && asked.last == "That password did not unlock it." && saved == nil, "wrong: asked again, not saved")
fl.entered("pass wörd", keep: true); wait(3) { !offered }; ok(!fake.isLocked && saved == "pass wörd" && !offered, "right: unlocked, and saved only now"); a.close()
fake.isLocked = true; fake.got = []; asked = []; fl = flow(); a = See(47231, fl); wait(3) { !fake.isLocked }; ok(fake.got == ["pass wörd"] && asked.isEmpty, "the next connection unlocks by itself"); wait(3) { !offered }
fake.isLocked = true; wait(3) { offered }; pause(0.2); ok(fake.got.count == 1, "locked during the session: left alone"); a.close()
a = See(47231, fl); wait(3) { offered }; pause(0.2); ok(fake.got.count == 1, "a connection that came back by itself unlocks nothing"); fl.click(); wait(3) { !fake.isLocked }; ok(fake.got.count == 2 && asked.isEmpty, "a click does, with the saved one"); a.close()
fake.isLocked = true; fake.right = "changed"; fake.got = []; fl = flow(); a = See(47231, fl); wait(3) { !asked.isEmpty }; pause(0.3); ok(fake.got == ["pass wörd"] && saved == nil && asked == ["The saved password no longer works."], "changed there: tried once, forgotten, asked"); a.close()
saved = "changed"; fake.result = .untyped; fake.got = []; asked = []; fl = flow(); a = See(47231, fl); wait(3) { !said.isEmpty }; ok(saved == "changed" && asked.isEmpty && said.count == 1, "could not be typed: the saved one stays"); a.close(); fake.result = nil
saved = nil; fake.hold = 0.5; inputs = 0; fl = flow(); a = See(47231, fl); wait(3) { offered }; fl.entered("changed", keep: false); pause(0.2); for k in [IN_KEY_DOWN, IN_KEY_UP] { a.v.send(rd_Input(kind: UInt32(k), x: 0, y: 0, code: 8, mods: 0, clicks: 0, dx: 0, dy: 0)) }; wait(3) { !fake.isLocked }; pause(0.3)
ok(inputs == 0 && saved == nil, "keys pressed meanwhile are dropped, and a password not to keep is not kept"); fake.got = []; a.v.unlock("late"); pause(0.3); ok(fake.got.isEmpty, "nothing is typed when it is open")
fake.isLocked = true; fake.hold = 0; a.v.unlock("a\rb"); wait(3) { a.s.untyped }; ok(fake.got.isEmpty && a.s.untyped, "control characters are refused"); a.close(); h.stop()
print("--- after a black screen"); h = host(47231); fake.got = []; fake.isLocked = true; fake.right = "p"; saved = "p"
fl = flow(); fl.waitsForCover = true; a = See(47231, fl); wait(3) { offered }; pause(0.2); ok(offered && fake.got.isEmpty, "waits for the black screen"); fl.covered(true); wait(3) { !fake.isLocked }; ok(fake.got == ["p"], "and then unlocks"); a.close()
fake.isLocked = true; fake.got = []; fl = flow(); fl.waitsForCover = true; a = See(47231, fl); wait(3) { offered }; fl.covered(false); pause(0.2); ok(fake.got.isEmpty, "not black: nothing is unlocked by itself"); fl.click(); wait(3) { !fake.isLocked }; ok(fake.got == ["p"], "but by a click"); a.close(); h.stop(); fake.got = []
h = host(47232, control: false); fl = flow(); saved = "changed"; offered = false; a = See(47232, fl); pause(0.4); a.v.unlock("changed"); pause(0.2); ok(!offered && fake.got.isEmpty, "not for a viewer that may only look"); h.stop()
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

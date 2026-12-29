// Copy and paste over a real connection. Uses clipboards of its own: the user's is never read or changed.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
func pause(_ s: Double) { let e = Date().addingTimeInterval(s); while Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
let hb = NSPasteboard(name: .init("com.nubosoftware.dock.test.host.\(getpid())")), vb = NSPasteboard(name: .init("com.nubosoftware.dock.test.viewer.\(getpid())"))
func put(_ b: NSPasteboard, _ items: [(NSPasteboard.PasteboardType, Data)]) { b.clearContents(); for (t, d) in items { b.setData(d, forType: t) } }
func text(_ b: NSPasteboard, _ s: String) { put(b, [(.string, Data(s.utf8))]) }
func has(_ b: NSPasteboard) -> String { b.string(forType: .string) ?? "nothing" }
let ht = try Trust(vault: Mem()), vt = try Trust(vault: Mem()); try ht.add(viewer: Device(key: vt.identity.publicKey, name: "One"))
var pasted: [String] = [], skips: [String] = []
func host(_ port: UInt16, control: Bool = true, clip: Bool = true) -> Host {
    var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: port, loopbackOnly: true, advertise: false, allowControl: control, dryRunInput: true)
    o.clipboard = clip ? hb : nil
    o.makeSource = { q, _ in TestSource(queue: q, width: 640, height: 360) }; o.makePointer = { TestPointer() }
    // What a paste at this moment would give.
    o.onInput = { e in if e.kind == IN_KEY_DOWN && e.code == 9 { let s = hb.string(forType: .string) ?? "nothing"; DispatchQueue.main.async { pasted.append(String(s.prefix(12))) } } }
    let h = Host(o); h.onClipSkip = { s in DispatchQueue.main.async { skips.append(s) } }; try! h.start(); wait(2) { h.listeningPort != 0 }; return h
}
final class Try { var up = false, frames = 0, viewer: Viewer!; let c: Connector
    init(_ p: UInt16, seen: Int = -1, clip: Bool = true) {
        c = Connector(to: Device(key: ht.identity.publicKey, name: "Host"), direct: { .hostPort(host: "127.0.0.1", port: .init(rawValue: p)!) }, trust: vt, account: nil, alwaysRelay: false)
        c.prepare = { [unowned self] v in viewer = v; v.board = clip ? vb : nil; v.clipSeen = seen; v.onClipSkip = { s in DispatchQueue.main.async { skips.append(s) } }; v.onPicture = { [weak self] _, _ in DispatchQueue.main.async { self?.frames += 1 } } }
        c.onConnected = { [unowned self] _, _ in up = true }; c.start(); wait(5) { self.up && self.frames > 5 }
    }
    func end() { c.cancel(); pause(0.3) }
    func key(_ code: UInt32, _ mods: NSEvent.ModifierFlags) { for k in [IN_KEY_DOWN, IN_KEY_UP] { viewer.send(rd_Input(kind: UInt32(k), x: 0, y: 0, code: code, mods: UInt32(mods.rawValue), clicks: 0, dx: 0, dy: 0)) } }
}

text(hb, "copied before"); text(vb, "from viewer")
let h = host(47171); var a = Try(47171)
ok(a.up, "connected"); pause(0.8)
ok(has(vb) == "from viewer", "the host keeps what was copied before the session"); ok(has(hb) == "copied before", "nothing leaves the viewer while its window has no focus")
a.viewer.focus(true); wait(2) { has(hb) == "from viewer" }; ok(has(hb) == "from viewer", "viewer to host, once the window has the focus")
text(hb, "héllo שלום 👋"); wait(2) { has(vb).hasPrefix("héllo") }; ok(has(vb) == "héllo שלום 👋", "host to viewer")
let counts = (hb.changeCount, vb.changeCount); pause(1.2); ok(counts == (hb.changeCount, vb.changeCount), "a copy does not go back and forth")

let rtf = Data(#"{\rtf1\ansi {\b bold}}"#.utf8), html = Data("<b>bold</b>".utf8)
put(vb, [(.string, Data("bold".utf8)), (.rtf, rtf), (.html, html)]); wait(2) { has(hb) == "bold" }
ok(hb.data(forType: .rtf) == rtf && hb.data(forType: .html) == html, "formatted text keeps its format")
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 700, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
arc4random_buf(rep.bitmapData!, rep.bytesPerRow * 700)
put(hb, [(.tiff, rep.tiffRepresentation!)]); let f0 = a.frames; var t0 = Date(); wait(4) { vb.data(forType: .png) != nil }
let got = vb.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }, took = Date().timeIntervalSince(t0)
ok(got?.pixelsWide == 1000 && got?.pixelsHigh == 700, String(format: "a picture of %.1f MB arrives in %.2f s, with %d video frames meanwhile", Double(vb.data(forType: .png)?.count ?? 0) / 1e6, took, a.frames - f0))

// Paste right after copying: the copy has to be there first, also a large one.
for (i, n) in [10, 6_000_000, 10].enumerated() {
    let s = "copy \(i) " + String(repeating: "x", count: n); text(vb, s); pasted = []
    a.key(9, .command); wait(5) { !pasted.isEmpty }; ok(pasted.first?.hasPrefix("copy \(i)") == true, "paste at once after copying \(s.utf8.count) bytes gives the new copy: \(pasted)")
}
pasted = []; a.key(9, .command); wait(1) { !pasted.isEmpty }; ok(pasted.count == 1, "paste again without a new copy")

func stays(_ what: String, _ f: () -> Void) { text(vb, "mark"); wait(2) { has(hb) == "mark" }; f(); pause(0.8); ok(has(hb) == "mark", what) }
stays("passwords stay") { put(vb, [(.string, Data("secret".utf8)), (.init("org.nspasteboard.ConcealedType"), Data())]) }
stays("a file that is not there stays") { put(vb, [(.string, Data("a.txt".utf8)), (.fileURL, Data("file:///nowhere/a.txt".utf8))]) }
ok(skips.contains { $0.contains("cannot be read") }, "and it says so: \(skips.last ?? "")")
skips = []; stays("over 8 MB stays") { text(vb, String(repeating: "y", count: 8_400_000)) }; ok(skips.contains { $0.contains("8 MB") }, "and it says so")
text(vb, "still works"); wait(2) { has(hb) == "still works" }; ok(has(hb) == "still works", "the next copy works")
a.viewer.focus(false); pause(0.1); text(vb, "private"); pause(0.8); ok(has(hb) == "still works", "nothing is sent after the window lost the focus")

let seen = a.viewer.lastClipSeen(); text(vb, "old"); a.viewer.focus(true); wait(2) { has(hb) == "old" }; let after = a.viewer.lastClipSeen(); a.end()
text(hb, "newer on host"); a = Try(47171, seen: after); a.viewer.focus(true); pause(0.8); ok(after > seen && has(hb) == "newer on host", "coming back does not send an old copy again"); a.end(); h.stop()

func off(_ port: UInt16, _ what: String, control: Bool = true, hostOn: Bool = true, viewerOn: Bool = true) {
    let h = host(port, control: control, clip: hostOn); text(hb, "H"); text(vb, "V"); let b = Try(port, clip: viewerOn); b.viewer.focus(true); pause(0.5); text(hb, "H2"); text(vb, "V2"); pause(0.8)
    ok(b.up && has(hb) == "H2" && has(vb) == "V2", what); b.end(); h.stop()
}
off(47172, "view only: nothing goes either way", control: false); off(47173, "off on the host", hostOn: false); off(47174, "off on the viewer", viewerOn: false)
hb.releaseGlobally(); vb.releaseGlobally()
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

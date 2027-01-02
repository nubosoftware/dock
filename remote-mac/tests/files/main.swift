// Copying files over a real connection. Uses clipboards and folders of its own. The pasting is done by another process, as in life.
import AppKit
import Network
setvbuf(stdout, nil, _IOLBF, 0)
let fm = FileManager.default
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "paste" { // what Finder does: ask the clipboard for files, then copy them
    let b = NSPasteboard(name: .init(CommandLine.arguments[2])), u = b.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    for x in u { try fm.copyItem(at: x, to: URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent(x.lastPathComponent)) }; print(u.count); exit(0)
}
extension Data {
    func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(self[startIndex + at + $1]) << (8 * $1) } }
    func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) | UInt64(u32(at + 4)) << 32 }
    mutating func put(_ n: UInt32) { Swift.withUnsafeBytes(of: n.littleEndian) { append(contentsOf: $0) } }
    mutating func put(_ n: UInt64) { Swift.withUnsafeBytes(of: n.littleEndian) { append(contentsOf: $0) } }
}
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
func pause(_ s: Double) { let e = Date().addingTimeInterval(s); while Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
let base = fm.temporaryDirectory.appendingPathComponent("blood-files-\(getpid())"); try fm.createDirectory(at: base, withIntermediateDirectories: true)
FileFetch.folder = base.appendingPathComponent("received")
func dir(_ n: String) -> URL { let u = base.appendingPathComponent(n); try! fm.createDirectory(at: u, withIntermediateDirectories: true); return u }
func random(_ n: Int) -> Data { var d = Data(count: n); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }; return d }
func make(_ u: URL, _ d: Data) -> URL { try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! d.write(to: u); return u }
/// Every path below a folder, with kind, size and contents.
func tree(_ u: URL) -> [String: String] { var out: [String: String] = [:]; for case let p as String in fm.enumerator(atPath: u.path)! { let f = u.appendingPathComponent(p), a = try! fm.attributesOfItem(atPath: f.path), t = a[.type] as! FileAttributeType
    out[p.precomposedStringWithCanonicalMapping] = t == .typeSymbolicLink ? "-> " + (try! fm.destinationOfSymbolicLink(atPath: f.path)) : t == .typeDirectory ? "folder" : "\(try! Data(contentsOf: f).hashValue) \((a[.posixPermissions] as! Int) & 0o100) \(Int((a[.modificationDate] as! Date).timeIntervalSince1970))" }; return out }
let hb = NSPasteboard(name: .init("com.nubosoftware.dock.test.fh.\(getpid())")), vb = NSPasteboard(name: .init("com.nubosoftware.dock.test.fv.\(getpid())")), db = NSPasteboard(name: .init("com.nubosoftware.dock.test.fd.\(getpid())"))
func copy(_ b: NSPasteboard, _ u: [URL]) { b.clearContents(); b.writeObjects(u as [NSURL]) }
final class Paste { let p = Process(), o = Pipe(), to: URL, t0 = Date(); var took = 0.0, over = false; init(_ b: NSPasteboard, _ n: String) { to = dir(n); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["paste", b.name.rawValue, to.path]; p.standardOutput = o; p.terminationHandler = { _ in DispatchQueue.main.async { self.over = true; self.took = Date().timeIntervalSince(self.t0) } }; try! p.run() }
    func done(_ t: Double = 10) -> Int { wait(t) { over }; if !over { p.terminate(); return -9 }; return Int(String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1 } }
/// The files that this app promises on a clipboard.
func offered(_ b: NSPasteboard) -> [String] { (b.pasteboardItems ?? []).compactMap { $0.string(forType: FileFetch.mark) } }
/// Like a click: also works while the app is inside a paste, when the lines below have to wait.
func when(_ f: @escaping () -> Bool, _ act: @escaping () -> Void) { Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { t in if f() { t.invalidate(); act() } } }
func received() -> Int { ((try? fm.contentsOfDirectory(atPath: FileFetch.folder.path)) ?? []).count }

print("--- lists that lie")
func entry(_ k: UInt32, _ p: String, _ size: UInt64 = 0, link: String = "") -> Data { var d = Data(); d.put(k); d.put(UInt32(p.utf8.count)); d.put(UInt32(link.utf8.count)); d.put(UInt32(0)); d.put(size); d.put(UInt64(1)); return d + Data(p.utf8) + Data(link.utf8) }
ok(FileList(entry(2, "a") + entry(1, "a/b", 5))?.total == 5, "a right list")
for (what, d) in [("nothing", Data()), ("..", entry(1, "../x")), ("an absolute path", entry(1, "/tmp/x")), ("a folder that is not listed", entry(1, "a/b")), ("a file inside a link", entry(3, "a", link: "/tmp") + entry(1, "a/b")), ("the same path twice", entry(1, "a") + entry(1, "a")), ("cut off", entry(1, "abc").dropLast()), ("bytes at the end", entry(1, "a") + Data([1]))] { ok(FileList(d) == nil, "refused: \(what)") }
// Swift joins these with the slash into one character, but macOS still sees a slash.
for (what, a, b) in [("before", "a\u{600}", "b"), ("after", "a", "\u{301}b")] {
    ok(FileList(entry(3, a, link: "/tmp") + entry(3, a + "/" + b, link: "x")) == nil, "refused: a link inside a link, with a character joined to the slash \(what) it")
    ok(FileList(entry(2, a) + entry(1, a + "/" + b, 5))?.tops == [a], "a right list with a character joined to the slash \(what) it")
}
ok(FileList(entry(1, "\u{FEFF}a"))?.items[0].path.utf8.elementsEqual("\u{FEFF}a".utf8) == true, "a name is used as it was checked, with a byte order mark")
func large(_ n: Int) -> Data { (0..<n).reduce(into: Data()) { $0 += entry(1, "f\($1)", 1 << 50) } }
ok(FileList(large(8191))?.total == 8191 << 50, "the largest sum"); ok(FileList(large(8192)) == nil, "refused: sizes that add up to more"); ok(FileList(large(16_384)) == nil, "refused: sizes that add up to more than 64 bits")
/// A receiver whose other side is this test.
func fetch(_ d: Data, _ answer: @escaping (FileFetch, Data) -> Void) -> FileFetch { var f: FileFetch!; f = FileFetch(id: 1, list: FileList(d)!, ask: { b in DispatchQueue.main.async { answer(f, b) } }, onFail: { _ in }); f.start(); wait(3) { f.over }; pause(0.1); return f }
func reply(_ b: Data, _ status: UInt32 = 0, _ d: Data? = nil, offset: UInt64? = nil) -> Data { var x = Data(); x.put(b.u32(0)); x.put(status); x.put(offset ?? b.u64(8)); return x + (d ?? Data(count: Int(b.u32(4)))) }
ok(fetch(entry(1, "a", 100_000)) { $0.part(reply($1)) }.state == .done, "right answers")
for (what, r) in [("too few bytes", { reply($0, 0, Data(count: 5)) }), ("too many bytes", { reply($0, 0, Data(count: 65_536 + 1)) }), ("another place", { reply($0, offset: 7) }), ("an error", { reply($0, 1, Data()) })] as [(String, (Data) -> Data)] { let n = received(), f = fetch(entry(1, "a", 100_000)) { $0.part(r($1)) }; ok({ if case .failed = f.state { return true }; return false }() && received() == n, "ends and leaves nothing: \(what)") }
ok({ if case .failed = fetch(entry(1, "a") + entry(1, "A"), { _, _ in }).state { return true }; return (try? base.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == true }(), "two names that are the same on this disk")
ok({ if case .failed(let w) = fetch(entry(1, "a", 900_000_000_000_000), { _, _ in }).state { return w.contains("free space") }; return false }(), "more than fits on the disk")
// Links are not made through a folder that has become a link meanwhile.
let outside = dir("outside"), swapped = fetch(entry(2, "a") + entry(1, "b", 1) + entry(3, "a/c", link: "x")) { f, b in let a = f.place.appendingPathComponent("a"); try! fm.removeItem(at: a); try! fm.createSymbolicLink(at: a, withDestinationURL: outside); f.part(reply(b)) }
ok({ if case .failed = swapped.state { return true }; return false }() && tree(outside).isEmpty, "no link is made outside the folder")
ok({ let f = fetch(entry(2, "a") + entry(2, "a/b") + entry(3, "a/b/c", link: "../d") + entry(3, "e", link: "a")) { _, _ in }; return f.state == .done && tree(f.place) == ["a": "folder", "a/b": "folder", "a/b/c": "-> ../d", "e": "-> a"] }(), "links in folders and beside them")
// The sender gives out only what was listed.
let q = DispatchQueue(label: "src"); var got: [Data] = []; let secret = make(dir("src").appendingPathComponent("listed"), random(1000)); let src = FileSource(queue: q) { _, b in DispatchQueue.main.async { got.append(b) } }
let one = try FileList.make([secret]); q.sync { src.offer(7, one.list, one.places) }
func ask(_ id: UInt32, _ i: UInt32, _ n: UInt32, _ o: UInt64) -> UInt32? { got = []; var b = Data(); b.put(i); b.put(n); b.put(o); q.async { src.asked(rd_Header(kind: 13, flags: 0, len: 16, id: id, time_us: 0), b) }; wait(2) { !got.isEmpty }; return got.first?.u32(4) }
ok(ask(7, 0, 1000, 0) == 0 && got[0].count == 1016, "a listed file is given"); ok([ask(8, 0, 10, 0), ask(7, 1, 10, 0), ask(7, 0, 1001, 0), ask(7, 0, 10, 1000), ask(7, 0, 0, 0), ask(7, 0, 10, .max), ask(7, 0, .max, 0)].allSatisfy { $0 == 1 }, "another list, another entry and places outside the file are refused")
try fm.removeItem(at: secret); try fm.createSymbolicLink(at: secret, withDestinationURL: URL(fileURLWithPath: "/etc/hosts")); q.sync { src.offer(9, one.list, one.places) }; ok(ask(9, 0, 10, 0) == 1, "a file replaced by a link is refused")

print("--- lists without end")
do {
    let q = DispatchQueue(label: "flood"), board = NSPasteboard(name: .init("com.nubosoftware.dock.test.ff.\(getpid())")); var acks = 0, pieces = 0, next: UInt32 = 0
    let c = Clipboard(queue: q, board: board) { kind, _, _, _ in if kind == Int(MSG_CLIP_ACK) { acks += 1 } }
    /// A list from the other Mac, which waits for no answer. On `q`.
    func comes(_ list: Data, dragged: Bool) {
        var d = Data(), at = 0
        if dragged { d.put(UInt32(7)); d.put(UInt32(0)) }
        d.put(UInt32(5)); d.put(UInt32(list.count)); d += list; next += 1
        while at < d.count { let n = min(32_768, d.count - at); c.receive(rd_Header(kind: UInt32(MSG_CLIP), flags: (at == 0 ? 1 : 0) | (at + n == d.count ? 2 : 0), len: UInt32(n), id: next, time_us: 0), d.subdata(in: at..<at + n)); at += n; pieces += 1 }
    }
    final class Seen { weak var f: FileFetch?; init(_ f: FileFetch) { self.f = f } }
    var drags: [Seen] = []; c.onDrag = { drags.append(Seen($0)) }
    let small = entry(1, "a", 30_000_000)
    q.sync { for _ in 0..<50 { comes(small, dragged: true) } }; pause(0.1)
    ok(drags.count == 50 && drags.filter { $0.f != nil }.count == 1 && drags.last?.f?.state == .promised, "of 50 lists of dragged files only the newest is kept: \(drags.filter { $0.f != nil }.count)")
    let mine = drags.last?.f; mine?.take(); q.sync { for _ in 0..<50 { comes(small, dragged: true) } }; pause(0.1)
    ok(mine?.state == .promised && drags.filter { $0.f != nil }.count == 2, "one that the user took to this Mac goes on")
    // This thread is busy all the time, as in a long paste.
    let long = (0..<10_000).reduce(into: entry(2, "folder")) { $0 += entry(1, "folder/a name that is not very short \($1)", 30_000_000) }
    func used() -> Int { mstats().bytes_used }
    let before = used(); q.sync { comes(long, dragged: false) }; let one = used() - before; q.sync { for _ in 0..<40 { comes(long, dragged: false) } }; let all = used() - before
    ok(one > 1_000_000 && all < 3 * one, "of 41 copied lists only the newest is kept while the main thread is busy: \(all / 1000) kB, \(one / 1000) kB for one")
    wait(3) { q.sync { acks == pieces } && offered(board) == ["folder"] }; ok(q.sync { acks == pieces } && offered(board) == ["folder"], "every piece is answered, and the newest is on the clipboard")
    q.sync { c.stopFiles("") }; pause(0.1); board.releaseGlobally()
}

print("--- between two sides")
let ht = try Trust(vault: Mem()), vt = try Trust(vault: Mem()); try ht.add(viewer: Device(key: vt.identity.publicKey, name: "One"))
var skips: [String] = [], keyTypes: [Bool] = [], progress: [String] = [], stops = 0
var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: 47201, loopbackOnly: true, advertise: false, dryRunInput: true)
o.clipboard = hb; o.dragBoard = db; o.onDrop = { f, s in DispatchQueue.main.async { dropped.append((f, s)) } }; o.makeSource = { q, _ in TestSource(queue: q, width: 1920, height: 1080) }; o.makePointer = { TestPointer() }
o.onInput = { e in if e.kind == IN_KEY_DOWN { let has = hb.types?.contains(.fileURL) == true; DispatchQueue.main.async { keyTypes.append(has) } } }
let h = Host(o); h.onClipSkip = { s in DispatchQueue.main.async { skips.append(s) } }; h.onFiles = { s in DispatchQueue.main.async { if let s { progress.append(s) } } }; try h.start(); wait(2) { h.listeningPort != 0 }
vb.clearContents(); hb.clearContents()
var viewer: Viewer!, frames = 0, up = false
let c = Connector(to: Device(key: ht.identity.publicKey, name: "Host"), direct: { .hostPort(host: "127.0.0.1", port: 47201) }, trust: vt, account: nil, alwaysRelay: false)
c.prepare = { v in viewer = v; v.board = vb; v.onClipSkip = { s in DispatchQueue.main.async { skips.append(s) } }; v.onFiles = { s in DispatchQueue.main.async { if let s { progress.append(s) } } }; v.onPicture = { _, _ in DispatchQueue.main.async { frames += 1 } } }
c.onConnected = { v, _ in up = true; v.focus(true) }; c.start(); wait(5) { up && frames > 10 }; ok(up, "connected")

let a = dir("a"), folder = a.appendingPathComponent("Project ünï שלום")
var set = [make(a.appendingPathComponent("note.txt"), Data("hello".utf8)), make(a.appendingPathComponent("empty"), Data()), make(a.appendingPathComponent("big.bin"), random(3_000_001)), folder]
_ = make(folder.appendingPathComponent("0 large.bin"), random(700_000)); _ = make(folder.appendingPathComponent("1 empty"), Data()); _ = make(folder.appendingPathComponent("sub/deep/run.sh"), Data("#!/bin/sh\n".utf8)); try fm.setAttributes([.posixPermissions: 0o755, .modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: folder.appendingPathComponent("sub/deep/run.sh").path)
try fm.createDirectory(at: folder.appendingPathComponent("nothing in here"), withIntermediateDirectories: true); try fm.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "sub/deep")
let many = dir("a/many"); for i in 0..<300 { _ = make(many.appendingPathComponent("f\(i)"), random(i * 7)) }; set.append(many)
copy(vb, set); viewer.send(rd_Input(kind: UInt32(IN_KEY_DOWN), x: 0, y: 0, code: 9, mods: UInt32(NSEvent.ModifierFlags.command.rawValue), clicks: 0, dx: 0, dy: 0)); wait(3) { !keyTypes.isEmpty }; ok(keyTypes == [true], "paste right after copying finds the files")
var p = Paste(hb, "to host"); ok(p.done() == 5, "five things pasted at the host"); ok(tree(p.to) == tree(a), "names, contents, dates, run permission, links and empty folders are the same: \(tree(a).count) entries")
let script = p.to.appendingPathComponent("Project ünï שלום/sub/deep/run.sh"); ok((try script.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?[kLSQuarantineAgentNameKey as String] as? String) == "Nubo Dock", "marked as coming from another computer")
let before = (hb.changeCount, vb.changeCount); pause(0.8); ok(before == (hb.changeCount, vb.changeCount), "the copy does not go back")
p = Paste(hb, "to host again"); ok(p.done() == 5 && tree(p.to) == tree(a), "pasting a second time")
copy(hb, [set[2], folder]); wait(3) { vb.types?.contains(.fileURL) == true && vb.pasteboardItems?.count == 2 }; p = Paste(vb, "to viewer"); ok(p.done() == 2 && tree(p.to)["big.bin"] == tree(a)["big.bin"] && tree(p.to).count == tree(folder).count + 2, "from the host to the viewer")
let twin = [make(dir("x").appendingPathComponent("same.txt"), Data("1".utf8)), make(dir("y").appendingPathComponent("same.txt"), Data("2".utf8))]; copy(vb, twin); wait(3) { offered(hb) == ["same.txt", "same 2.txt"] }; p = Paste(hb, "twins"); ok(p.done() == 2 && Set(tree(p.to).keys) == ["same.txt", "same 2.txt"], "two files with the same name")

print("--- dragging")
var dropped: [([URL], rd_Spot)] = [], taken: [FileFetch] = []; viewer.onDrag = { f in DispatchQueue.main.async { taken.append(f) } }
wait(4) { viewer.takesFiles().0 }; ok(viewer.takesFiles().0, "the host says that it takes dropped files")
copy(vb, [set[0]]); wait(3) { offered(hb) == ["note.txt"] }; viewer.drop([set[2], folder], x: 1000, y: 65535); wait(5) { !dropped.isEmpty }
if let (files, spot) = dropped.first { let to = dir("dropped"); for f in files { try fm.copyItem(at: f, to: to.appendingPathComponent(f.lastPathComponent)) }
    ok(files.count == 2 && spot.x == 1000 && spot.y == 65535 && tree(to)["big.bin"] == tree(a)["big.bin"] && tree(to).count == tree(folder).count + 2, "dropped files arrive, with the place") } else { ok(false, "dropped files arrive, with the place") }
p = Paste(hb, "after a drop"); ok(p.done() == 1 && tree(p.to)["note.txt"] == tree(a)["note.txt"], "what was copied before the drop can still be pasted")
func mouse(_ k: Int) { viewer.send(rd_Input(kind: UInt32(k), x: 5, y: 5, code: 0, mods: 0, clicks: 1, dx: 0, dy: 0)) }
/// Something is dragged on the host with the viewer's pointer.
func drags(_ put: () -> Void) { mouse(Int(IN_BUTTON_DOWN)); pause(0.2); put(); mouse(Int(IN_MOVE)) }
pause(2.2); let same = (hb.changeCount, vb.changeCount); drags { copy(db, [set[2], many]) }; wait(3) { !taken.isEmpty }; ok(taken.first?.list.tops == ["big.bin", "many"] && taken.first?.state == .promised, "the viewer hears which files are dragged, and gets none of them yet")
if let f = taken.first { viewer.takeOver(f); viewer.releaseAll(x: 5, y: 5); var fine = false; DispatchQueue.global().async { let r = f.finish(); DispatchQueue.main.async { fine = r } }; wait(5) { fine }
    ok(fine && fm.contentsEqual(atPath: set[2].path, andPath: f.places[0].path) && tree(f.places[1]) == tree(many), "taken over: the files arrive") }
taken = []; drags { db.clearContents(); db.setString("words", forType: .string) }; pause(0.5); mouse(Int(IN_BUTTON_UP)); ok(taken.isEmpty, "dragged text is not sent")
copy(db, [set[0]]); mouse(Int(IN_MOVE)); pause(0.5); ok(taken.isEmpty, "nothing is sent while no button is down"); ok(same == (hb.changeCount, vb.changeCount), "dragging leaves both clipboards alone")

// A large one waits for the paste, and the pictures go on meanwhile.
let large = make(base.appendingPathComponent("large.bin"), random(300_000_000)); func pace(_ s: Double, _ f: () -> Bool) -> (Double, Double) { let n = frames, l = viewer.takeLatencies().count, t = Date(); wait(s, f); let x = viewer.takeLatencies().dropFirst(l).sorted(); return (Double(frames - n) / Date().timeIntervalSince(t), x.isEmpty ? 0 : Double(x[x.count * 95 / 100]) / 1000) }
let quiet = pace(1.0) { false }; let n0 = received(); copy(vb, [large]); wait(3) { offered(hb) == ["large.bin"] }; pause(0.6); ok(received() == n0, "a large file is not sent before anybody pastes"); progress = []
p = Paste(hb, "large"); let load = pace(20) { p.over }; ok(p.done() == 1 && fm.contentsEqual(atPath: large.path, andPath: p.to.appendingPathComponent("large.bin").path), String(format: "300 MB pasted in %.1f s", p.took))
print(String(format: "     video: %.0f fps, p95 %.1f ms alone; %.0f fps, p95 %.1f ms while copying", quiet.0, quiet.1, load.0, load.1)); ok(progress.contains { $0.hasPrefix("Receiving large.bin") } && progress.contains { $0.hasPrefix("Sending large.bin") }, "both sides show how far it is: \(progress.dropFirst(progress.count / 2).first ?? "-")")

// What goes wrong
let change = make(base.appendingPathComponent("change.bin"), random(30_000_000)); copy(vb, [change]); wait(3) { hb.pasteboardItems?.count == 1 && hb.pasteboardItems![0].string(forType: FileFetch.mark) == "change.bin" }; try random(30_000_001).write(to: change); skips = []
p = Paste(hb, "changed"); ok(p.done() == 0 && skips.contains { $0.contains("changed") }, "a file that changed after copying: \(skips.first ?? "-")")
// 20 GB that take no space until they are copied.
let huge = make(base.appendingPathComponent("huge.bin"), Data()); let hf = try FileHandle(forWritingTo: huge); try hf.truncate(atOffset: 20_000_000_000); try hf.close()
skips = []; progress = []; copy(vb, [huge]); wait(3) { offered(hb) == ["huge.bin"] }; when({ progress.contains { $0.hasPrefix("Receiving huge") } }) { h.stopFiles() }; p = Paste(hb, "stopped"); ok(p.done() == 0 && skips.contains { $0.contains("stopped") }, String(format: "stopped by the user after %.1f s: %@", p.took, skips.first ?? "-"))
vb.clearContents(); vb.setString("text again", forType: .string); wait(3) { hb.string(forType: .string) == "text again" }; ok(hb.string(forType: .string) == "text again", "text works afterwards")
copy(vb, [huge]); wait(3) { offered(hb) == ["huge.bin"] }; skips = []; progress = []; let left = received(); when({ progress.contains { $0.hasPrefix("Receiving huge") } }) { ok(received() == left + 1, "(it was copying)"); c.cancel() }; p = Paste(hb, "cut off"); ok(p.done() == 0 && p.took < 4, String(format: "the session ends while copying: the other program is let go after %.1f s", p.took)); pause(0.3); ok(received() == left && hb.pasteboardItems?.isEmpty != false, "nothing half-copied stays on the disk or the clipboard: \(skips.first ?? "-")")
h.stop(); hb.releaseGlobally(); vb.releaseGlobally(); db.releaseGlobally(); try? fm.removeItem(at: base)
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)

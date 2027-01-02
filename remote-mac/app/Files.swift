// Copied files. The one side sends only a list. The other promises them on its clipboard and asks for their contents piece
// by piece: at once if they are small, otherwise when somebody pastes.
import AppKit

struct FileList {
    struct Item {
        var kind: UInt32, path: String, link: String, run: Bool, size: UInt64, changed: UInt64
        /// How many bytes of the path are the folder that it is in, or 0. In bytes, as macOS and the core see it: Swift can join a
        /// slash and the character beside it into one that is not equal to "/".
        var parent: Int
    }
    static let most = 20_000 // The same in core/files.blood.
    private(set) var items: [Item] = []
    private(set) var total: UInt64 = 0
    /// What the user copied: entries that are in no folder of this list.
    var topItems: [Item] { items.filter { $0.parent == 0 } }
    var tops: [String] { topItems.map(\.path) }
    var title: String { let t = tops; return t.count == 1 ? cleanName(t[0]) : "\(t.count) items" }

    /// Reads a list from the other Mac. Nil unless all of it is right, which the core checks: no path leads out of its folder or
    /// through a link.
    init?(_ d: Data) {
        let count = d.withUnsafeBytes { rd_file_list($0.bindMemory(to: UInt8.self).baseAddress, d.count, &total) }
        var at: UInt64 = 0, e = rd_FileEntry(), seen = Set<String>()
        while items.count < count {
            guard d.withUnsafeBytes({ rd_file_entry($0.bindMemory(to: UInt8.self).baseAddress, d.count, at, &e) }) == 1 else { return nil }
            let s = d.startIndex + Int(e.start), m = s + Int(e.path_len), n = m + Int(e.link_len)
            // Not `String(data:encoding:)`, which drops a byte order mark, so that the path would not be the one that the core checked.
            // The core compares bytes. For macOS two spellings of one name are the same file, and for Swift they are equal too.
            guard let path = String(validating: d[s..<m], as: UTF8.self), let link = String(validating: d[m..<n], as: UTF8.self), seen.insert(path).inserted else { return nil }
            items.append(Item(kind: e.kind, path: path, link: link, run: e.mode & 1 != 0, size: e.size, changed: e.changed, parent: Int(e.parent_len)))
            at = UInt64(n - d.startIndex)
        }
        if items.isEmpty { return nil }
    }

    /// Lists files and folders on this Mac, with everything in them. The addresses are in the same order as the items.
    static func make(_ urls: [URL]) throws -> (data: Data, list: FileList, places: [String]) {
        var out = Data(), places: [String] = [], names = Set<String>()
        let unfit = "These files cannot be copied to the other Mac."
        func add(_ place: String, _ path: String) throws {
            var s = stat()
            guard lstat(place, &s) == 0 else { throw Failure("\(cleanName((place as NSString).lastPathComponent)) cannot be read, so nothing was copied to the other Mac.") }
            let type = s.st_mode & S_IFMT, kind: UInt32 = type == S_IFREG ? 1 : type == S_IFDIR ? 2 : type == S_IFLNK ? 3 : 0
            // Such as a socket.
            if kind == 0 { return }
            guard places.count < most else { throw Failure("Too many files to copy to the other Mac at once: the most is \(most).") }
            let link = kind == 3 ? Data(try FileManager.default.destinationOfSymbolicLink(atPath: place).utf8) : Data(), p = Data(path.utf8)
            var e = rd_FileEntry(), head = Data(count: 32)
            e.kind = kind; e.path_len = UInt32(p.count); e.link_len = UInt32(link.count); e.mode = kind == 1 && s.st_mode & 0o100 != 0 ? 1 : 0
            e.size = kind == 1 ? UInt64(s.st_size) : 0; e.changed = UInt64(max(0, s.st_mtimespec.tv_sec))
            guard head.withUnsafeMutableBytes({ rd_put_file_entry(&e, $0.bindMemory(to: UInt8.self).baseAddress, 32) }) == 1 else { throw Failure(unfit) }
            out.append(head)
            out.append(p); out.append(link)
            places.append(place)
            if kind == 2 {
                guard let inside = try? FileManager.default.contentsOfDirectory(atPath: place) else { throw Failure("The folder \(cleanName((place as NSString).lastPathComponent)) cannot be read, so nothing was copied to the other Mac.") }
                for n in inside.sorted() { try add(place + "/" + n, path + "/" + n) }
            }
        }
        for u in urls {
            let place = u.standardizedFileURL.path, whole = u.lastPathComponent as NSString
            // Two from different folders can have the same name.
            var name = whole as String, n = 2
            while !names.insert(name.lowercased()).inserted { name = whole.deletingPathExtension + " \(n)" + (whole.pathExtension.isEmpty ? "" : "." + whole.pathExtension); n += 1 }
            try add(place, name)
        }
        guard out.count + 8 <= 8_388_608, let list = FileList(out) else { throw Failure(unfit) }
        return (out, list, places)
    }
}

/// Answers the other Mac's requests for files that were copied here. Only for files in a list that was sent. Call on `queue`.
final class FileSource {
    private struct Offer { let id: UInt32, list: FileList, places: [String]; var sent: UInt64 = 0, last: UInt64 = 0 }
    private let queue: DispatchQueue, send: (UInt32, Data) -> Void
    /// The disk can be slow, and macOS can stop here to ask the user.
    private let disk = DispatchQueue(label: "com.nubosoftware.dock.files.read", qos: .userInitiated)
    private var offers: [Offer] = [], waiting = 0
    private var open: (id: UInt32, index: Int, file: Int32)?

    init(queue: DispatchQueue, send: @escaping (UInt32, Data) -> Void) { self.queue = queue; self.send = send }
    deinit { if let open { close(open.file) } }

    /// Older ones stay for a while, because a paste of them may be running.
    func offer(_ id: UInt32, _ list: FileList, _ places: [String]) { offers.append(Offer(id: id, list: list, places: places)); if offers.count > 4 { offers.removeFirst() } }
    func withdraw() { offers = [] }
    /// The other side has everything that was offered. What it asked for last may need a moment to get there.
    var taken: Bool { offers.allSatisfy { $0.sent >= $0.list.total && nowUs() - $0.last > 2_000_000 } }

    var progress: String? {
        guard let o = offers.last(where: { $0.last > 0 && $0.sent < $0.list.total && nowUs() - $0.last < 3_000_000 }) else { return nil }
        return "Sending \(o.list.title): \(percent(o.sent, o.list.total))"
    }

    func asked(_ h: rd_Header, _ body: Data) {
        let index = body.u32(0), size = body.u32(4), offset = body.u64(8)
        func answer(_ status: UInt32, _ d: Data = Data()) { var b = Data(); b.put(index); b.put(status); b.put(offset); b.append(d); send(h.id, b) }
        guard waiting < 64, let n = offers.firstIndex(where: { $0.id == h.id }), index < offers[n].places.count, offers[n].list.items[Int(index)].kind == 1,
              size > 0, size <= 65_536, offset <= offers[n].list.items[Int(index)].size, UInt64(size) <= offers[n].list.items[Int(index)].size - offset else { return answer(1) }
        let item = offers[n].list.items[Int(index)], place = offers[n].places[Int(index)]
        offers[n].sent += UInt64(size); offers[n].last = nowUs()
        waiting += 1
        disk.async { [weak self] in
            let d = self?.read(h.id, Int(index), item, place, Int(size), offset)
            self?.queue.async { self?.waiting -= 1; if let d { answer(0, d) } else { answer(1) } }
        }
    }

    /// Nil if the file is not the one that was listed any more.
    private func read(_ id: UInt32, _ index: Int, _ item: FileList.Item, _ place: String, _ size: Int, _ offset: UInt64) -> Data? {
        if open?.id != id || open?.index != index {
            if let open { close(open.file) }
            open = nil
            let f = Darwin.open(place, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if f < 0 { return nil }
            open = (id, index, f)
        }
        guard let f = open?.file else { return nil }
        var d = Data(count: size), got = 0
        while got < size {
            let n = d.withUnsafeMutableBytes { pread(f, $0.baseAddress! + got, size - got, off_t(offset) + off_t(got)) }
            if n <= 0 { return nil }
            got += n
        }
        var s = stat()
        guard fstat(f, &s) == 0, s.st_mode & S_IFMT == S_IFREG, UInt64(s.st_size) == item.size, UInt64(max(0, s.st_mtimespec.tv_sec)) == item.changed else { return nil }
        return d
    }
}

func percent(_ a: UInt64, _ all: UInt64) -> String { "\(all == 0 ? 100 : Int(Double(a) / Double(all) * 100))% of \(ByteCountFormatter.string(fromByteCount: Int64(all), countStyle: .file))" }
extension Data {
    func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(self[startIndex + at + $1]) << (8 * $1) } }
    func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) | UInt64(u32(at + 4)) << 32 }
    mutating func put(_ n: UInt32) { Swift.withUnsafeBytes(of: n.littleEndian) { append(contentsOf: $0) } }
    mutating func put(_ n: UInt64) { Swift.withUnsafeBytes(of: n.littleEndian) { append(contentsOf: $0) } }
}

/// Files that were copied on the other Mac, on their way to a folder of this app's own. Safe to use from any thread.
final class FileFetch: NSObject, NSPasteboardItemDataProvider {
    /// Marks this app's own promises, so that they are never sent back.
    static let mark = NSPasteboard.PasteboardType("com.nubosoftware.dock.files")
    static var folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.nubosoftware.dock/Received", isDirectory: true)
    /// Up to this size they come before anybody pastes.
    static let early: UInt64 = 25_000_000

    enum State: Equatable { case promised, running, done, failed(String) }
    let id: UInt32, list: FileList, place: URL
    private let ask: (Data) -> Void, onFail: (String) -> Void
    /// When everything is there. Set before `start`.
    var onDone: () -> Void = {}
    /// The copied files and folders themselves, once they are there.
    var places: [URL] { list.tops.map { place.appendingPathComponent($0) } }
    private let work = DispatchQueue(label: "com.nubosoftware.dock.files", qos: .userInitiated)
    private let lock = NSLock()
    private var _state = State.promised, _got: UInt64 = 0, _wanted = false, _heard = nowUs()
    // On `work`.
    private var flow = rd_Flow(), index = 0, offset: UInt64 = 0, file: Int32 = -1
    private var expected: [(index: Int, size: Int, offset: UInt64, at: UInt64)] = []

    /// `ask` sends a request, from any thread.
    init(id: UInt32, list: FileList, ask: @escaping (Data) -> Void, onFail: @escaping (String) -> Void) {
        self.id = id; self.list = list; self.ask = ask; self.onFail = onFail
        place = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        rd_flow_start(&flow)
    }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    var state: State { locked { _state } }
    /// Somebody pasted.
    var wanted: Bool { locked { _wanted } }
    var over: Bool { switch state { case .done, .failed: return true; default: return false } }
    var progress: String? { let (s, g) = locked { (_state, _got) }; return s == .running ? "Receiving \(list.title): \(percent(g, list.total))" : nil }

    func start() {
        guard locked({ if _state == .promised { _state = .running; _heard = nowUs(); return true }; return false }) else { return }
        work.async { [self] in
            Self.tidy(keep: place)
            do {
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let free = try place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                guard Double(list.total) < Double(free) - 500_000_000 else { return fail("There is not enough free space on this Mac for \(list.title).") }
            } catch { return fail("The files cannot be saved here: \(error.localizedDescription)") }
            next()
        }
    }

    /// Somebody pasted or dropped them.
    func want() { locked { _wanted = true }; start() }
    /// Waits until they are there. Not on the main thread.
    func finish() -> Bool { want(); while !over { usleep(20_000) }; return state == .done }

    /// The connection ended, or the user gave up.
    func fail(_ why: String) {
        guard locked({ if _state == .done { return false }; if case .failed = _state { return false }; _state = .failed(why); return true }) else { return }
        work.async { [self] in
            if file >= 0 { close(file); file = -1 }
            // Only this app's own unfinished copy.
            try? FileManager.default.removeItem(at: place)
        }
        onFail(why)
    }

    /// Nothing came for two minutes, though the connection is alive.
    func check() { if locked({ _state == .running && nowUs() - _heard > 120_000_000 }) { fail("The other Mac stopped sending \(list.title).") } }

    private func path(_ i: Int) -> String { place.path + "/" + list.items[i].path }

    /// Makes what needs no contents, and asks for pieces while the network keeps up.
    private func next() {
        guard state == .running else { return }
        while index < list.items.count {
            let item = list.items[index]
            if item.kind == 1 && item.size > 0 {
                guard rd_flow_ask(&flow) == 1 else { return }
                let size = Int(min(65_536, item.size - offset))
                var b = Data(); b.put(UInt32(index)); b.put(UInt32(size)); b.put(offset)
                expected.append((index, size, offset, nowUs()))
                offset += UInt64(size)
                if offset == item.size { index += 1; offset = 0 }
                ask(b)
                continue
            }
            if item.kind == 2 { guard mkdir(path(index), 0o755) == 0 else { return failed() } }
            // Not in `file`, which an earlier one may still need.
            if item.kind == 1 { let f = make(index); guard f >= 0, finish(index, f) else { return failed() } }
            index += 1
        }
        if expected.isEmpty { end() }
    }

    private func make(_ i: Int) -> Int32 { open(path(i), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, list.items[i].run ? 0o755 : 0o644) }
    private func finish(_ i: Int, _ f: Int32) -> Bool {
        let t = timeval(tv_sec: Int(clamping: list.items[i].changed), tv_usec: 0)
        let ok = futimes(f, [t, t]) == 0
        close(f)
        return ok
    }
    private func failed() { fail("\(list.title) cannot be saved here: \(String(cString: strerror(errno))).") }

    func part(_ body: Data) {
        work.async { [self] in
            guard state == .running, !expected.isEmpty else { return }
            let e = expected.removeFirst()
            guard Int(body.u32(0)) == e.index, body.u64(8) == e.offset else { return fail("The other Mac sent something invalid.") }
            guard body.u32(4) == 0, body.count == 16 + e.size else { return fail("\(list.title) was not copied: a file changed or cannot be read on the other Mac.") }
            if e.offset == 0 { file = make(e.index); guard file >= 0 else { return failed() } }
            var done = 0
            while done < e.size {
                let n = body.withUnsafeBytes { write(file, $0.baseAddress! + 16 + done, e.size - done) }
                if n <= 0 { return failed() }
                done += n
            }
            if e.offset + UInt64(e.size) == list.items[e.index].size { let f = file; file = -1; guard finish(e.index, f) else { return failed() } }
            locked { _got += UInt64(e.size); _heard = nowUs() }
            rd_flow_answer(&flow, nowUs() - e.at)
            next()
        }
    }

    /// Makes a link, but not through another one, wherever the list says it goes.
    private func link(_ i: Int) -> Bool {
        let item = list.items[i], top = open(place.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else { return false }
        defer { close(top) }
        if item.parent == 0 { return symlinkat(item.link, top, item.path) == 0 }
        let folder = openat(top, String(decoding: item.path.utf8.prefix(item.parent), as: UTF8.self), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        return symlinkat(item.link, folder, String(decoding: item.path.utf8.dropFirst(item.parent + 1), as: UTF8.self)) == 0
    }

    private func end() {
        // Links come last, so that nothing is ever written through one.
        for (i, item) in list.items.enumerated() where item.kind == 3 { guard link(i) else { return failed() } }
        // As for files from AirDrop: macOS checks programs among them before they run.
        var v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Nubo Dock", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        for (i, item) in list.items.enumerated() where item.kind != 3 {
            var u = URL(fileURLWithPath: path(i))
            do { try u.setResourceValues(v) } catch { return fail("\(list.title) cannot be saved here: \(error.localizedDescription)") }
        }
        if locked({ if _state == .running { _state = .done; return true }; return false }) { onDone() }
    }

    /// Removes what earlier copies left, unless it may still be in use.
    private static func tidy(keep: URL) {
        let f = FileManager.default
        for u in (try? f.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] where u.lastPathComponent != keep.lastPathComponent && UUID(uuidString: u.lastPathComponent) != nil {
            if let t = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, t < Date().addingTimeInterval(-3600) { try? f.removeItem(at: u) }
        }
    }

    // On the clipboard. On the main thread.

    /// The promises must live as long as they are on the clipboard, which can be longer than the session.
    private static var shown: (fetch: FileFetch, board: NSPasteboard, change: Int)?

    /// Returns the clipboard's new change count.
    func promise(on board: NSPasteboard) -> Int {
        board.prepareForNewContents(with: .currentHostOnly)
        board.writeObjects(list.tops.map { t in
            let i = NSPasteboardItem()
            i.setString(t, forType: Self.mark)
            i.setDataProvider(self, forTypes: [.fileURL])
            return i
        })
        Self.shown = (self, board, board.changeCount)
        return board.changeCount
    }

    /// A promise that can no longer be kept must not stay on the clipboard.
    func withdraw() { if let s = Self.shown, s.fetch === self, state != .done { if s.board.changeCount == s.change { s.board.clearContents() }; Self.shown = nil } }

    /// When the app quits, macOS would otherwise ask for everything that was promised.
    static func quit() { shown?.fetch.fail(""); shown?.fetch.withdraw() }

    /// Somebody pastes. That program waits until this returns, while this app goes on.
    func pasteboard(_ p: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .fileURL, let name = item.string(forType: Self.mark), list.tops.contains(name) else { return }
        want()
        while !over {
            if Thread.isMainThread { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } else { usleep(20_000) }
        }
        if state == .done { item.setString(place.appendingPathComponent(name).absoluteString, forType: .fileURL) }
    }
}

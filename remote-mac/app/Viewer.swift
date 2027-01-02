// Shows another Mac: receive, hardware decode, display, and send input.
import AppKit
import AVFoundation
import Network
import VideoToolbox

final class Viewer {
    let queue = DispatchQueue(label: "com.nubosoftware.dock.viewer", qos: .userInteractive)
    var onPicture: (CVPixelBuffer, UInt64) -> Void = { _, _ in }
    var onPointer: (rd_Pointer, UInt64) -> Void = { _, _ in }
    var onShape: (CGImage, rd_Shape) -> Void = { _, _ in }
    var onConnected: () -> Void = {}
    var onClosed: (String) -> Void = { _ in }
    private var peer: Peer?
    private var format: CMFormatDescription?
    private var decoder: VTDecompressionSession?
    private var held = rd_Held()
    private var askedForKey = false
    private(set) var latencies: [UInt32] = []

    private var heard = false
    /// Set before connecting. Nil when copy and paste is off.
    var board: NSPasteboard?
    var onClipSkip: (String) -> Void = { _ in }
    var onFiles: (String?) -> Void = { _ in }
    func stopFiles() { queue.async { self.clipboard?.stopFiles("Copying the files was stopped.") } }
    /// The last change of the clipboard that the viewer before this one looked at, so that coming back does not send an old copy.
    var clipSeen = -1
    /// Input that waits until a copy is sent, so that a paste does not come first.
    private var heldBack: [() -> Void]?, holds = 0
    private var clipboard: Clipboard?, clipTimer: DispatchSourceTimer?, focused = false, controls = false
    /// The host's version can take dropped files.
    private var hostDrags = false
    /// Files are being dragged on the host.
    var onDrag: (FileFetch) -> Void = { _ in }
    /// Black screens on the host.
    struct CoverState: Equatable { var can = false, on = false, failed = false }
    private var coverState = CoverState(), onCover: (CoverState) -> Void = { _ in }
    /// Calls `f` now and after each change, on this viewer's queue.
    func watchCover(_ f: @escaping (CoverState) -> Void) { queue.async { self.onCover = f; f(self.coverState) } }
    func setCover(_ on: Bool) { act { v in if v.coverState.can { v.asked = true; v.usedCover = true; v.peer?.send(kind: MSG_COVER, flags: UInt32(on ? COVER_ON : COVER_OFF)) } } }
    /// The host's virtual screen.
    struct ScreenState: Equatable { var can = false, on = false, failed = false }
    private var screenState = ScreenState(), onScreen: (ScreenState) -> Void = { _ in }
    func watchScreen(_ f: @escaping (ScreenState) -> Void) { queue.async { self.onScreen = f; f(self.screenState) } }
    /// In points, or nil for none.
    func setScreen(_ size: CGSize?, retina: Bool = true) {
        let id = size.map { UInt32(max(640, min(3840, $0.width))) << 16 | UInt32(max(400, min(2400, $0.height))) } ?? 0
        act { v in if v.screenState.can { v.asked = true; v.usedScreen = true; v.peer?.send(kind: MSG_SCREEN, flags: retina ? 1 : 0, id: id) } }
    }
    /// The host's lock screen. `wrong`: the last password did not unlock it. `untyped`: it could not be typed.
    struct LockState: Equatable { var can = false, locked = false, wrong = false, untyped = false }
    private var lockState = LockState(), onLock: (LockState) -> Void = { _ in }
    func watchLock(_ f: @escaping (LockState) -> Void) { queue.async { self.onLock = f; f(self.lockState) } }
    func unlock(_ password: String) { act { v in if v.lockState.can { v.unlocking = true; v.peer?.send(kind: MSG_UNLOCK, body: Data(password.utf8)) } } }
    /// When a key, a button or the wheel was used last.
    private var acted: UInt64 = 0
    /// The host was asked for black screens or a virtual one, or to unlock, and has not told how that went. And it has told what
    /// it can do, and sent a picture.
    private var asked = false, unlocking = false, pinged = false, pictured = false
    /// They were asked for in this session. The host may still be making them when it ends.
    private var usedCover = false, usedScreen = false

    // Moving to another connection

    /// What the user does while the session moves waits here for the viewer that has it afterwards. That one then is `next`,
    /// because AppKit sends the rest of a drag to the view where it began.
    private var parked: [(Viewer) -> Void]?
    private weak var next: Viewer?
    /// Everything the user does goes through here.
    private func act(_ f: @escaping (Viewer) -> Void) {
        queue.async { [self] in if let next { next.act(f) } else if parked != nil { parked?.append(f) } else { f(self) } }
    }
    private func goOn() {
        let all = parked ?? []
        parked = nil
        all.forEach { $0(self) }
    }
    /// Gives true if nothing that is on its way in this connection would get lost. What the user does from then on waits for
    /// `moves` or `stays`. Calls `f` on this viewer's queue.
    func park(_ f: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let free = held.keys_lo == 0 && held.keys_hi == 0 && held.buttons == 0 && heldBack == nil && nowUs() - acted > 1_000_000
            let yes = peer != nil && parked == nil && pinged && pictured && free && !asked && !unlocking && clipboard?.quiet != false
            if yes { parked = [] }
            f(yes)
        }
    }
    func stays() { queue.async { self.goOn() } }
    /// Before anything else is done in `v`.
    func moves(to v: Viewer) {
        let all = queue.sync { () -> [(Viewer) -> Void] in defer { parked = nil; next = v }; return parked ?? [] }
        // Until the first ping it does not know what the host can do.
        v.queue.async { v.parked = all; if v.pinged { v.goOn() } }
    }
    private var alive = rd_Alive(), beat: DispatchSourceTimer?
    /// False when the host ended the session on purpose.
    private(set) var mayReturn = true
    /// The UDP path the session runs over, or nil. Frames come on its `video` channel only after the fingerprint check.
    private weak var path: RTCPath?
    /// The host's fingerprint message matched, so frames on `video` are taken. `told`: `onConnected` was called.
    private var udpVideo = false, told = false
    /// On a UDP session, frames from both channels go through `order`, and wait in `frames` until it says what happens to them.
    private var order = rd_Order(), frames: [UInt32: (h: rd_Header, body: Data)] = [:], orderTimer: DispatchSourceTimer?
    private var taken = 0
    /// Why a UDP session ends when the fingerprints do not match.
    static let checkFailed = "The direct UDP path failed the security check."

    /// Connects only if the other side proves `hostKey`. With `path`, the connection runs over that UDP path; call it
    /// then on the path's queue.
    func connect(to endpoint: NWEndpoint, identity: Identity, hostKey: Data, path: RTCPath? = nil) {
        self.path = path
        path?.onVideo = { [weak self] d in self?.queue.async { self?.video(d) } }
        queue.async { [self] in
            if path != nil { startOrder() }
            let p = Peer(NWConnection(to: endpoint, using: trustedParameters(identity) { $0 == hostKey }), isHost: false, queue: queue, refused: "That is not the Mac you chose, or it does not allow this one to control it.")
            peer = p
            // In TLS 1.3 this side is ready before the host has decided. The host's first message shows that it agreed.
            p.onMessage = { [weak self] h, b in
                guard let self else { return }
                rd_alive_heard(&self.alive, nowUs())
                if Int(h.kind) == Int(MSG_BYE) { return self.goodbye(b) }
                if !self.heard { self.heard = true; self.heardFirst() }
                self.handle(h, b)
            }
            p.onClose = { [weak self] why in
                guard let self else { return }
                self.beat?.cancel(); self.beat = nil
                self.clipTimer?.cancel(); self.clipTimer = nil
                self.orderTimer?.cancel(); self.orderTimer = nil; self.udpVideo = false; self.frames = [:]
                if let c = self.clipboard { self.clipSeen = max(self.clipSeen, c.seen) }
                self.clipboard?.stopFiles("The connection ended before the files were copied.")
                self.clipboard = nil; self.heldBack = nil
                if let d = self.decoder { VTDecompressionSessionInvalidate(d) }
                self.decoder = nil
                self.peer = nil
                self.onClosed(self.heard || why != "The other Mac disconnected." ? why : "The other Mac refused. It may not allow this one to control it any more.")
            }
            p.start()
            rd_alive_start(&alive, nowUs())
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in
                guard let self, let peer = self.peer else { return }
                if rd_alive_dead(&self.alive, nowUs()) == 1 { return peer.close("The other Mac stopped answering.") }
                peer.send(kind: MSG_PING, flags: self.board != nil ? 1 : 0)
            }
            t.resume()
            beat = t
            startClipboard(p)
        }
    }

    private func startClipboard(_ p: Peer) {
        guard let board else { return }
        let c = Clipboard(queue: queue, board: board, seen: clipSeen) { [weak p] kind, flags, id, body in p?.send(kind: kind, flags: flags, id: id, body: body) }
        c.onSkip = { [weak self] in self?.onClipSkip($0) }
        c.onProgress = { [weak self] in self?.onFiles($0) }
        c.onIdle = { [weak self] in self?.letGo() }
        c.onDrag = { [weak self] in self?.onDrag($0) }
        clipboard = c
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.25, repeating: .milliseconds(250), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.checkClipboard(); self?.clipboard?.tick() }
        t.resume()
        clipTimer = t
    }

    /// Only while the user works in the remote window, and only if the host lets this Mac control it.
    private func checkClipboard() {
        guard heard, focused, controls, parked == nil, let clipboard else { return }
        clipboard.check()
        clipSeen = clipboard.seen
    }
    /// For the viewer after this one.
    func lastClipSeen() -> Int { queue.sync { max(clipSeen, clipboard?.seen ?? -1) } }

    /// Whether files can be dropped there now. The text says why not, if the user can change it.
    func takesFiles() -> (Bool, String?) {
        queue.sync {
            guard heard, controls, clipboard != nil else { return (false, nil) }
            return hostDrags ? (true, nil) : (false, "Update Nubo Dock on the other Mac to drop files there.")
        }
    }
    func drop(_ files: [URL], x: UInt32, y: UInt32) { act { $0.clipboard?.offer({ files }, at: rd_Spot(x: x, y: y)) } }
    /// This Mac goes on with a drag that began on the host.
    func takeOver(_ f: FileFetch) { queue.async { self.inOrder { self.peer?.send(kind: MSG_DRAG, id: f.id) } } }

    private func inOrder(_ f: @escaping () -> Void) { if heldBack != nil { heldBack?.append(f) } else { f() } }
    private func letGo() {
        let all = heldBack ?? []
        heldBack = nil
        all.forEach { $0() }
    }
    /// Before a shortcut, such as paste. Not for long, because the user is waiting.
    private func holdForClipboard() {
        checkClipboard()
        guard clipboard?.busy == true, heldBack == nil else { return }
        heldBack = []
        holds += 1
        let mine = holds
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in if let self, self.holds == mine { self.letGo() } }
    }
    func focus(_ on: Bool) { queue.async { self.focused = on; self.checkClipboard() } }

    private func goodbye(_ body: Data) {
        let reason = UInt32(body.first ?? 0)
        mayReturn = rd_may_return(reason) == 1
        heard = true
        switch Int(reason) {
        case Int(BYE_STOPPED): peer?.close("Sharing was turned off on the other Mac.")
        case Int(BYE_REPLACED): peer?.close("Another Mac connected and took over.")
        case Int(BYE_REMOVED): peer?.close("The other Mac no longer allows this one.")
        case Int(BYE_DISCONNECTED): peer?.close("Someone at the other Mac ended the session.")
        case Int(BYE_CAPTURE): peer?.close("The other Mac cannot show its screen now.")
        default: peer?.close("The other Mac ended the session.")
        }
    }

    /// `then` is called when whatever carries the connection may end too. `leaves`: the user does not go on over another connection.
    func close(leaves: Bool = true, then: @escaping () -> Void = {}) {
        queue.async { [self] in
            let black = coverState.on || usedCover, virtual = screenState.on || usedScreen
            guard let peer, leaves, black || virtual else { self.peer?.close(""); return then() }
            // The host need not wait for this Mac to come back.
            if black { peer.send(kind: MSG_COVER, flags: UInt32(COVER_LEAVE)) }
            if virtual { peer.send(kind: MSG_SCREEN) }
            queue.asyncAfter(deadline: .now() + 0.3) { [self] in self.peer?.close(""); then() }
        }
    }

    func send(_ e: rd_Input) { act { $0.play(e) } }
    private func play(_ e: rd_Input) {
        if e.kind != IN_MOVE { acted = nowUs() }
        if e.kind == IN_KEY_DOWN && e.mods & UInt32(NSEvent.ModifierFlags.command.rawValue) != 0 { holdForClipboard() }
        inOrder { [self] in
            var c = e
            rd_held_apply(&held, &c)
            peer?.send(input: c)
        }
    }

    /// Called when the window loses focus, because the key-up would go to another window.
    func releaseAll(x: UInt32, y: UInt32) {
        act { v in
            v.inOrder {
                var e = rd_Input()
                while rd_held_release(&v.held, &e) == 1 { e.x = x; e.y = y; v.peer?.send(input: e) }
            }
        }
    }

    private func handle(_ h: rd_Header, _ body: Data) {
        switch Int(h.kind) {
        case Int(MSG_CONFIG): configure(body)
        case Int(MSG_FRAME): if orderTimer != nil { take(h, body, onVideo: false) } else { decode(h, body) }
        case Int(MSG_FINGERPRINT): checkFingerprints(body)
        case Int(MSG_POINTER):
            var p = rd_Pointer()
            if body.withUnsafeBytes({ rd_parse_pointer($0.bindMemory(to: UInt8.self).baseAddress, body.count, &p) }) == 1 {
                controls = p.state & 2 != 0
                onPointer(p, h.time_us)
            }
        case Int(MSG_CLIP): clipboard?.receive(h, body)
        case Int(MSG_CLIP_ACK): clipboard?.acknowledged(h.id)
        case Int(MSG_FILE_GET): clipboard?.asked(h, body)
        case Int(MSG_FILE_PART): clipboard?.part(h, body)
        case Int(MSG_PING):
            var p = rd_PingState()
            rd_ping_state(h.flags, &p)
            hostDrags = p.drags != 0
            // A failure is told once, right after it was asked for.
            let s = CoverState(can: p.covers != 0, on: p.covered != 0, failed: p.cover_failed != 0)
            if s != coverState { asked = false; coverState = s; onCover(s) }
            let l = LockState(can: p.unlocks != 0, locked: p.locked != 0, wrong: p.wrong != 0, untyped: p.untyped != 0)
            if l != lockState { if !l.locked || l.wrong || l.untyped { unlocking = false }; lockState = l; onLock(l) }
            let v = ScreenState(can: p.screens != 0, on: p.screen_on != 0, failed: p.screen_failed != 0)
            if v != screenState { asked = false; screenState = v; onScreen(v) }
            if !pinged { pinged = true; goOn() }
        case Int(MSG_SHAPE): if let (image, s) = readShape(body) { onShape(image, s) }
        default: break
        }
    }

    private func askForKey() {
        if askedForKey { return }
        askedForKey = true
        peer?.send(kind: MSG_KEY_REQUEST)
    }

    private func configure(_ body: Data) {
        var sets: [[UInt8]] = []
        let b = [UInt8](body)
        var i = 0
        while i + 2 <= b.count {
            let n = Int(b[i]) << 8 | Int(b[i + 1])
            i += 2
            guard n > 0, i + n <= b.count else { return askForKey() }
            sets.append(Array(b[i..<i + n]))
            i += n
        }
        let flat = sets.flatMap { $0 }, sizes = sets.map(\.count)
        var f: CMFormatDescription?
        flat.withUnsafeBufferPointer { base in
            guard let start = base.baseAddress else { return }
            var at = 0
            let pointers = sizes.map { n -> UnsafePointer<UInt8> in defer { at += n }; return start + at }
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sizes.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &f)
        }
        guard let f else { return askForKey() }
        if let format, CMFormatDescriptionEqual(format, otherFormatDescription: f), decoder != nil { return }
        format = f
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &decoder)
        if let decoder { VTSessionSetProperty(decoder, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
    }

    private func decode(_ h: rd_Header, _ body: Data) {
        // The host counts every frame, so acknowledge also those that cannot be shown.
        func ack() { acknowledge(h) }
        if h.flags & 1 != 0 { askedForKey = false }
        guard let decoder, let format, !askedForKey else { askForKey(); return ack() }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        let n = body.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              body.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }) == noErr else { askForKey(); return ack() }
        var size = n
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { askForKey(); return ack() }
        let r = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [._1xRealTimePlayback], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            if status == noErr, let image { self.onPicture(image, h.time_us) }
            let done = nowUs()
            self.queue.async {
                if status == noErr { self.pictured = true }
                if status != noErr { self.askForKey() } else if done > h.time_us { self.latencies.append(UInt32(clamping: done - h.time_us)) }
                if self.latencies.count > 20_000 { self.latencies.removeFirst(10_000) }
                ack()
            }
        }
        if r != noErr { askForKey(); ack() }
    }

    // Video over UDP

    /// Only for tests: how many of the next messages on `video` to drop, as if lost.
    static var testDropsVideo = 0
    /// Only for tests: the viewer reports a wrong fingerprint for the host.
    static var testForgesFingerprint = false
    /// Only for tests: frames taken from `video`.
    func videoTaken() -> Int { queue.sync { taken } }

    /// Over TCP or the relay, the host's first message shows that it agreed. Over UDP, a matching fingerprint
    /// message does, so that a failed check still leaves the relay. A host that sends none, as an older version
    /// would not, connects after a second with all video on `control`.
    private func heardFirst() {
        guard path != nil else { return connected() }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in if let self, self.peer != nil { self.connected() } }
    }
    private func connected() { if !told { told = true; onConnected() } }

    /// The host's own fingerprint must be the one DTLS checked here, and the one it saw must be this side's.
    private func checkFingerprints(_ body: Data) {
        guard let path, !udpVideo else { return }
        guard let f = path.fingerprints, body.count == 64, body.prefix(32) == f.remote, body.suffix(32) == f.local else {
            peer?.close(Self.checkFailed)
            return
        }
        peer?.send(kind: MSG_FINGERPRINT, body: f.local + (Self.testForgesFingerprint ? Data(count: 32) : f.remote))
        udpVideo = true
        connected()
    }

    private func startOrder() {
        rd_order_start(&order)
        frames = [:]
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            rd_order_tick(&self.order, nowUs())
            self.doSteps()
        }
        t.resume()
        orderTimer = t
    }

    /// One message on `video` is one frame, with its header.
    private func video(_ d: Data) {
        guard udpVideo, peer != nil, d.count > 24 else { return }
        var h = rd_Header()
        guard d.prefix(24).withUnsafeBytes({ rd_parse_header($0.bindMemory(to: UInt8.self).baseAddress, 24, 0, &h) }) == 1,
              Int(h.kind) == Int(MSG_FRAME), Int(h.len) == d.count - 24 else { return }
        if Self.testDropsVideo > 0 { Self.testDropsVideo -= 1; return }
        taken += 1
        take(h, Data(d.dropFirst(24)), onVideo: true)
    }

    /// A frame on a UDP session. The core decides when it is decoded, or that it is not.
    private func take(_ h: rd_Header, _ body: Data, onVideo: Bool) {
        // The same frame again.
        guard rd_order_frame(&order, h.id, h.flags & 1, onVideo ? 1 : 0, nowUs()) == 1 else { return acknowledge(h) }
        frames[h.id] = (h, body)
        doSteps()
    }

    private func doSteps() {
        var s = rd_Step()
        while rd_order_next(&order, nowUs(), &s) == 1 {
            switch s.what {
            case UInt32(ORDER_DECODE): if let f = frames.removeValue(forKey: s.id) { decode(f.h, f.body) } else { askForKey() }
            case UInt32(ORDER_DROP): if let f = frames.removeValue(forKey: s.id) { acknowledge(f.h) }
            case UInt32(ORDER_ACK): if let f = frames[s.id] { acknowledge(f.h) }
            default: peer?.send(kind: MSG_KEY_REQUEST)
            }
        }
    }

    private func acknowledge(_ h: rd_Header) { peer?.send(kind: MSG_ACK, id: h.id, time: h.time_us) }

    func takeLatencies() -> [UInt32] { queue.sync { latencies } }
}

/// The remote screen. Shortcuts such as Command-C and Command-Q go to the other Mac while it has focus.
final class RemoteView: NSView {
    let viewer: Viewer
    private let video = AVSampleBufferDisplayLayer()
    private var picture = CGSize(width: 16, height: 10)
    private var last: CVPixelBuffer?
    private var shownInWindow = false
    private let note = NSTextField(labelWithString: "Connected. Waiting for the picture…")
    private var scroll = CGPoint.zero
    private var place: (UInt32, UInt32) = (0, 0)
    /// The host's pointer, drawn here only when this Mac's own pointer does not stand for it.
    private let drawn = CALayer()
    private var shape = rd_Shape(), hostPointer = rd_Pointer()
    private var remoteCursor = NSCursor.arrow
    private static let noCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)
    private var controls: Bool { hostPointer.state & 2 != 0 }
    /// Once, with the picture's size in pixels.
    var onFirstPicture: (CGSize) -> Void = { _ in }
    var onResize: () -> Void = {}
    /// False after the connection was lost. A new connection gets a new view.
    private(set) var live = true

    init(viewer: Viewer) {
        self.viewer = viewer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        video.videoGravity = .resizeAspect
        layer?.addSublayer(video)
        drawn.isHidden = true
        layer?.addSublayer(drawn)
        note.textColor = .lightGray
        note.translatesAutoresizingMaskIntoConstraints = false
        addSubview(note)
        NSLayoutConstraint.activate([note.centerXAnchor.constraint(equalTo: centerXAnchor), note.centerYAnchor.constraint(equalTo: centerYAnchor)])
        viewer.onPointer = { [weak self] p, _ in DispatchQueue.main.async { self?.hostMoved(p) } }
        viewer.onShape = { [weak self] image, s in DispatchQueue.main.async { self?.shapeChanged(image, s) } }
        viewer.onPicture = { [weak self] image, _ in self?.show(image) }
        viewer.onDrag = { [weak self] f in DispatchQueue.main.async { if let self, self.pressed { self.dragged = f } else { f.fail("") } } }
        registerForDraggedTypes([.fileURL])
    }

    // Dragging files

    /// The left button is down, and what is being dragged on the host with it.
    private var pressed = false, dragged: FileFetch?
    private func forgetDrag() { pressed = false; dragged?.fail(""); dragged = nil }

    /// Files that leave the window go on as a drag on this Mac.
    private func leaves(_ e: NSEvent) -> Bool {
        guard pressed, let f = dragged, !f.over, let window, !window.frame.contains(window.convertPoint(toScreen: e.locationInWindow)) else { return false }
        pressed = false; dragged = nil
        viewer.takeOver(f)
        // This view gets no button-up any more.
        releaseAll()
        DragOut(f).begin(from: self, e)
        return true
    }

    private func spot(_ p: NSPoint) -> (UInt32, UInt32)? {
        let r = videoRect
        guard r.width > 1, r.height > 1, r.contains(p) else { return nil }
        return (UInt32(max(0, min(1, (p.x - r.minX) / r.width)) * 65535), UInt32(max(0, min(1, (r.maxY - p.y) / r.height)) * 65535))
    }
    private var takes = false
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation {
        let (ok, why) = s.draggingSource is DragOut ? (false, nil) : viewer.takesFiles()
        takes = ok
        if let why { viewer.onClipSkip(why) }
        return draggingUpdated(s)
    }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation {
        takes && s.draggingSourceOperationMask.contains(.copy) && spot(convert(s.draggingLocation, from: nil)) != nil ? .copy : []
    }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        guard takes, let (x, y) = spot(convert(s.draggingLocation, from: nil)), let files = Clipboard.dragged(s.draggingPasteboard) else { return false }
        viewer.drop(files, x: x, y: y)
        return true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The session moved here from `old`, which the user was looking at. Its picture stays until the first one comes, because
    /// that may take a moment. Call it once this view is in the window.
    func goesOn(from old: RemoteView) {
        place = old.place
        guard last == nil, let p = old.last else { return }
        picture = old.picture
        remoteCursor = old.remoteCursor
        note.isHidden = true
        // Not kept as the last one: a picture that came just now is then shown again over it.
        enqueue(p)
    }

    /// Runs on the decoder's thread.
    private func show(_ image: CVPixelBuffer) {
        guard enqueue(image) else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        DispatchQueue.main.async {
            self.last = image
            self.note.isHidden = true
            self.showLastInWindow()
            if self.picture != size { self.picture = size; self.placePointer(); self.updateCursor() }
        }
    }

    /// The layer's renderer takes frames from any thread.
    @discardableResult private func enqueue(_ image: CVPixelBuffer) -> Bool {
        var f: CMFormatDescription?, s: CMSampleBuffer?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &f)
        guard let f else { return false }
        var t = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: f, sampleTiming: &t, sampleBufferOut: &s)
        guard let s else { return false }
        if let a = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true) as? [NSMutableDictionary] { a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true }
        let r = video.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        r.enqueue(s)
        return true
    }

    /// The first picture can come before the window, and a still screen sends no second one.
    private func showLastInWindow() {
        guard window != nil, let last, !shownInWindow else { return }
        shownInWindow = true
        onFirstPicture(CGSize(width: CVPixelBufferGetWidth(last), height: CVPixelBufferGetHeight(last)))
        show(last)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); showLastInWindow() }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.frame = bounds
        CATransaction.commit()
        placePointer()
        onResize()
    }

    private var videoRect: CGRect { AVMakeRect(aspectRatio: picture, insideRect: bounds) }

    private func hostMoved(_ p: rd_Pointer) {
        hostPointer = p
        drawn.isHidden = p.state & 1 == 0
        placePointer()
        updateCursor()
    }

    private func shapeChanged(_ image: CGImage, _ s: rd_Shape) {
        shape = s
        let k = Double(s.scale), size = NSSize(width: Double(s.width) / k, height: Double(s.height) / k)
        remoteCursor = NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: NSPoint(x: Double(s.hot_x) / k, y: Double(s.hot_y) / k))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        drawn.contents = image
        CATransaction.commit()
        placePointer()
        updateCursor()
    }

    private func placePointer() {
        guard shape.scale > 0 else { return }
        let r = videoRect, k = Double(shape.scale), w = Double(shape.width) / k, h = Double(shape.height) / k
        let x = r.minX + Double(hostPointer.x) / 65535 * r.width, y = r.maxY - Double(hostPointer.y) / 65535 * r.height
        CATransaction.begin(); CATransaction.setDisableActions(true)
        drawn.frame = CGRect(x: x - Double(shape.hot_x) / k, y: y + Double(shape.hot_y) / k - h, width: w, height: h)
        CATransaction.commit()
    }

    /// Only one pointer shows over the video: this Mac's own with the remote shape, or the drawn one.
    private var cursor: NSCursor { !controls ? .arrow : drawn.isHidden ? remoteCursor : Self.noCursor }
    override func resetCursorRects() { addCursorRect(videoRect, cursor: cursor) }
    private func updateCursor() {
        guard let window else { return }
        window.invalidateCursorRects(for: self)
        // Those do not take effect during a drag.
        if NSEvent.pressedMouseButtons != 0, window.isKeyWindow, videoRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { cursor.set() }
    }
    /// This Mac's pointer takes over from the drawn one.
    private func tookOver() {
        guard controls, !drawn.isHidden else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        drawn.isHidden = true
        CATransaction.commit()
        updateCursor()
    }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func send(_ kind: Int, _ e: NSEvent, code: Int = 0, clicks: Int = 0, dx: Int32 = 0, dy: Int32 = 0) {
        if e.type != .keyDown && e.type != .keyUp && e.type != .flagsChanged {
            tookOver()
            let r = videoRect, p = convert(e.locationInWindow, from: nil)
            guard r.width > 1, r.height > 1 else { return }
            place = (UInt32(max(0, min(1, (p.x - r.minX) / r.width)) * 65535), UInt32(max(0, min(1, (r.maxY - p.y) / r.height)) * 65535))
        }
        viewer.send(rd_Input(kind: UInt32(kind), x: place.0, y: place.1, code: UInt32(code), mods: UInt32(truncatingIfNeeded: e.modifierFlags.rawValue) & 0x00ff_0000, clicks: UInt32(max(0, min(3, clicks))), dx: dx, dy: dy))
    }
    /// Keeps the last picture, dimmed, while the connection is made again.
    func lost() {
        live = false
        forgetDrag()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.opacity = 0.35
        drawn.isHidden = true
        CATransaction.commit()
        note.stringValue = "Connection lost. Reconnecting…"
        note.isHidden = false
    }
    func releaseAll() { viewer.releaseAll(x: place.0, y: place.1) }

    override func mouseMoved(with e: NSEvent) { send(IN_MOVE, e) }
    override func mouseDragged(with e: NSEvent) { if !leaves(e) { send(IN_MOVE, e) } }
    override func rightMouseDragged(with e: NSEvent) { send(IN_MOVE, e) }
    override func otherMouseDragged(with e: NSEvent) { send(IN_MOVE, e) }
    override func mouseDown(with e: NSEvent) { forgetDrag(); pressed = true; send(IN_BUTTON_DOWN, e, code: 0, clicks: e.clickCount) }
    override func mouseUp(with e: NSEvent) { forgetDrag(); send(IN_BUTTON_UP, e, code: 0, clicks: e.clickCount) }
    override func rightMouseDown(with e: NSEvent) { send(IN_BUTTON_DOWN, e, code: 1, clicks: e.clickCount) }
    override func rightMouseUp(with e: NSEvent) { send(IN_BUTTON_UP, e, code: 1, clicks: e.clickCount) }
    override func otherMouseDown(with e: NSEvent) { send(IN_BUTTON_DOWN, e, code: 2, clicks: e.clickCount) }
    override func otherMouseUp(with e: NSEvent) { send(IN_BUTTON_UP, e, code: 2, clicks: e.clickCount) }
    override func scrollWheel(with e: NSEvent) {
        let k = e.hasPreciseScrollingDeltas ? 1.0 : 10.0
        scroll.x += e.scrollingDeltaX * k; scroll.y += e.scrollingDeltaY * k
        let dx = max(-4096, min(4096, scroll.x.rounded(.towardZero))), dy = max(-4096, min(4096, scroll.y.rounded(.towardZero)))
        if dx == 0 && dy == 0 { return }
        scroll.x -= dx; scroll.y -= dy
        send(IN_SCROLL, e, dx: Int32(dx), dy: Int32(dy))
    }
    override func keyDown(with e: NSEvent) { send(IN_KEY_DOWN, e, code: Int(e.keyCode)) }
    override func keyUp(with e: NSEvent) { send(IN_KEY_UP, e, code: Int(e.keyCode)) }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, e.type == .keyDown, e.modifierFlags.contains(.command) else { return false }
        // AppKit sends no key-up while Command is down.
        send(IN_KEY_DOWN, e, code: Int(e.keyCode))
        send(IN_KEY_UP, e, code: Int(e.keyCode))
        return true
    }
    override func flagsChanged(with e: NSEvent) {
        guard !KeyGrab.sent(e), let down = KeyGrab.modifierDown(Int(e.keyCode), UInt64(e.modifierFlags.rawValue)) else { return }
        send(down ? IN_KEY_DOWN : IN_KEY_UP, e, code: Int(e.keyCode))
    }

    /// Sends the shortcuts that macOS would keep for itself. `changed` is told when the user takes them back, and gives them again.
    func grab(changed: @escaping (Bool) -> Void) -> KeyGrab {
        KeyGrab(ready: { [weak self] in self.map { $0.live && $0.controls && $0.window?.isKeyWindow == true } ?? false }, send: { [weak self] kind, code, mods in
            guard let self else { return }
            self.viewer.send(rd_Input(kind: UInt32(kind), x: self.place.0, y: self.place.1, code: UInt32(code), mods: mods, clicks: 0, dx: 0, dy: 0))
        }, changed: { [weak self] on in if !on { self?.releaseAll() }; changed(on) })
    }
}

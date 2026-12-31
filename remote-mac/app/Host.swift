// Shares this Mac: capture, hardware encode, send, and play back input.
import AppKit
import Network
import os
import ScreenCaptureKit
import VideoToolbox

protocol FrameSource: AnyObject {
    var onFrame: ((CVPixelBuffer, UInt64) -> Void)? { get set }
    var onStop: ((String) -> Void)? { get set }
    func start()
    func stop()
}

/// The main display, through ScreenCaptureKit. It delivers nothing while the screen does not change.
final class ScreenSource: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CVPixelBuffer, UInt64) -> Void)?
    var onStop: ((String) -> Void)?
    private let queue: DispatchQueue
    private var stream: SCStream?
    private var stopped = false, tries = 0
    private let showsPointer: Bool
    init(queue: DispatchQueue, showsPointer: Bool) { self.queue = queue; self.showsPointer = showsPointer }

    func start() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self else { return }
            self.queue.async {
                if self.stopped { return }
                let id = CGMainDisplayID()
                guard let display = content?.displays.first(where: { $0.displayID == id }) else {
                    // A new screen is not in the list at once.
                    self.tries += 1
                    if error == nil && self.tries < 20 { return self.queue.asyncAfter(deadline: .now() + 0.1) { if !self.stopped { self.start() } } }
                    self.onStop?("Cannot capture the screen: \(error?.localizedDescription ?? "no display")")
                    return
                }
                let mode = CGDisplayCopyDisplayMode(id)
                var w = mode?.pixelWidth ?? display.width, h = mode?.pixelHeight ?? display.height
                let scale = min(1, 3840.0 / Double(max(w, h)))
                w = Int(Double(w) * scale) & ~1; h = Int(Double(h) * scale) & ~1
                let c = SCStreamConfiguration()
                c.width = w; c.height = h
                c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                c.queueDepth = 6
                c.showsCursor = self.showsPointer
                let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: c, delegate: self)
                do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue) } catch {
                    self.onStop?("Cannot capture the screen: \(error.localizedDescription)")
                    return
                }
                self.stream = s
                s.startCapture { e in
                    guard let e else { return }
                    self.queue.async { self.onStop?("Cannot capture the screen: \(e.localizedDescription)") }
                }
            }
        }
    }

    func stop() { stopped = true; stream?.stopCapture { _ in }; stream = nil }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = b.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, raw == SCFrameStatus.complete.rawValue else { return }
        let t = CMTimeConvertScale(b.presentationTimeStamp, timescale: 1_000_000, method: .default).value
        onFrame?(pixels, UInt64(max(0, t)))
    }

    func stream(_ s: SCStream, didStopWithError e: Error) {
        queue.async { [weak self] in self?.onStop?("Screen sharing stopped: \(e.localizedDescription)") }
    }
}

/// Moving test picture, so that the whole path can be measured without capturing anybody's screen.
final class TestSource: FrameSource {
    /// Only for tests: random pictures, whose frames are too big for the `video` channel.
    static var testNoise = false
    var onFrame: ((CVPixelBuffer, UInt64) -> Void)?
    var onStop: ((String) -> Void)?
    private let queue: DispatchQueue, width: Int, height: Int
    private var timer: DispatchSourceTimer?, pool: CVPixelBufferPool?, n = 0
    private static let pageRows = 4000
    /// Dense made-up text: random strokes in 8x16 cells, with gaps between words. It scrolls 4 rows a frame.
    private lazy var page: [UInt8] = {
        var out = [UInt8](repeating: 235, count: Self.pageRows * width), seed: UInt64 = 1
        func next() -> UInt64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed }
        for cy in 0..<Self.pageRows / 16 { for cx in 0..<width / 8 where next() % 6 != 0 {
            for y in 2..<13 { let bits = next(); for x in 1..<7 where bits >> UInt64(x * 5) & 3 == 0 { out[(cy * 16 + y) * width + cx * 8 + x] = 30 } }
        } }
        return out
    }()
    init(queue: DispatchQueue, width: Int, height: Int) { self.queue = queue; self.width = width; self.height = height }

    func start() {
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary, &pool)
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .microseconds(16_667), leeway: .microseconds(200))
        t.setEventHandler { [weak self] in self?.draw() }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }

    private func draw() {
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == 0, let b = out else { return }
        CVPixelBufferLockBaseAddress(b, [])
        let luma = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        if Self.testNoise { for y in 0..<height { arc4random_buf(luma + y * row, width) } } else {
            for y in 0..<height { page.withUnsafeBytes { _ = memcpy(luma + y * row, $0.baseAddress! + ((y + n * 4) % Self.pageRows) * width, width) } }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(b, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * CVPixelBufferGetHeightOfPlane(b, 1))
        CVPixelBufferUnlockBaseAddress(b, [])
        n += 1
        onFrame?(b, nowUs())
    }
}

/// Encoding a large picture can block the caller for longer than a frame lasts. So the session is only used on a queue of its
/// own, and the host's queue stays free for input and acknowledgements. Call everything here from the host's queue.
final class Encoder {
    private let queue = DispatchQueue(label: "com.nubosoftware.dock.encoder", qos: .userInteractive)
    /// Only used on `queue`.
    private var session: VTCompressionSession?
    private var ready = false
    private(set) var width = 0, height = 0
    private(set) var name = "none"
    /// The standard encoder is kept for comparison.
    var lowLatency = true

    /// Rebuilds the session when the picture size changes. True when it is ready.
    func prepare(width w: Int, height h: Int, bitrate: UInt32) -> Bool {
        if ready && w == width && h == height { return true }
        stop()
        ready = queue.sync { create(w, h, bitrate) }
        if ready { width = w; height = h }
        return ready
    }

    private func create(_ w: Int, _ h: Int, _ bitrate: UInt32) -> Bool {
        let low = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        for spec in lowLatency ? [low, nil] : [nil] {
            if VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr { break }
        }
        guard let s = session else { return false }
        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, 60)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 36_000)
        // Each frame then says how far it is from the picture, see `lumaError`.
        set(kVTCompressionPropertyKey_CalculateMeanSquaredError, true)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        VTCompressionSessionPrepareToEncodeFrames(s)
        var id: CFTypeRef?
        _ = withUnsafeMutablePointer(to: &id) { VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_EncoderID, allocator: nil, valueOut: $0) }
        name = (id as? String) ?? "unknown"
        return true
    }

    func setBitrate(_ b: UInt32) {
        queue.async { [self] in
            if let session { VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: b as CFNumber) }
        }
    }

    func encode(_ p: CVPixelBuffer, time: UInt64, key: Bool, done: @escaping (CMSampleBuffer?) -> Void) {
        queue.async { [self] in
            guard let session else { return done(nil) }
            let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let r = VTCompressionSessionEncodeFrame(session, imageBuffer: p, presentationTimeStamp: CMTime(value: Int64(time), timescale: 1_000_000), duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, flags, sample in
                done(status == noErr && !flags.contains(.frameDropped) ? sample : nil)
            }
            if r != noErr { done(nil) }
        }
    }

    func stop() {
        ready = false
        queue.async { [self] in
            guard let session else { return }
            // The pacer waits for an answer to each picture, also those still inside.
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    /// Mean squared error of the brightness. Nil when the encoder does not say.
    static func lumaError(_ s: CMSampleBuffer) -> Double? {
        let first = (CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]])?.first
        let metrics = first?[kVTSampleAttachmentKey_QualityMetrics] as? [CFString: Any]
        return (metrics?[kVTSampleAttachmentQualityMetricsKey_LumaMeanSquaredError] as? NSNumber)?.doubleValue
    }
}

/// Plays the viewer's input on this Mac.
final class InputPlayer {
    private var held = rd_Held()
    private let source = CGEventSource(stateID: .hidSystemState)
    private(set) var last = CGPoint.zero
    /// Bit 0 is the left one.
    var buttons: UInt64 { held.buttons }
    let dryRun: Bool
    private(set) var count = 0
    init(dryRun: Bool) { self.dryRun = dryRun }

    static func place(_ x: UInt32, _ y: UInt32) -> CGPoint {
        let b = CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: b.minX + Double(x) / 65535 * (b.width - 1), y: b.minY + Double(y) / 65535 * (b.height - 1))
    }

    func play(_ input: rd_Input) {
        var e = input
        let before = held.buttons
        rd_held_apply(&held, &e)
        count += 1
        if dryRun { return }
        if e.kind != IN_KEY_DOWN && e.kind != IN_KEY_UP { last = Self.place(e.x, e.y) }
        let button = CGMouseButton(rawValue: e.code) ?? .left
        let event: CGEvent?
        switch Int(e.kind) {
        case Int(IN_MOVE):
            let (t, m): (CGEventType, CGMouseButton) = before & 1 != 0 ? (.leftMouseDragged, .left) : before & 2 != 0 ? (.rightMouseDragged, .right) : before & 4 != 0 ? (.otherMouseDragged, .center) : (.mouseMoved, .left)
            event = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: last, mouseButton: m)
        case Int(IN_BUTTON_DOWN), Int(IN_BUTTON_UP):
            let down = e.kind == IN_BUTTON_DOWN
            let t: CGEventType = e.code == 0 ? (down ? .leftMouseDown : .leftMouseUp) : e.code == 1 ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp)
            event = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: last, mouseButton: button)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, e.clicks)))
        case Int(IN_KEY_DOWN), Int(IN_KEY_UP):
            event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(e.code), keyDown: e.kind == IN_KEY_DOWN)
        case Int(IN_SCROLL):
            event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: e.dy, wheel2: e.dx, wheel3: 0)
        default: event = nil
        }
        event?.flags = CGEventFlags(rawValue: UInt64(e.mods))
        event?.post(tap: .cghidEventTap)
    }

    /// Lets go of everything the viewer was holding.
    func releaseAll() {
        var e = rd_Input()
        var copy = held
        while rd_held_release(&copy, &e) == 1 {
            // Stay where the pointer is.
            let b = CGDisplayBounds(CGMainDisplayID())
            e.x = UInt32(max(0, min(65535, (last.x - b.minX) / max(1, b.width - 1) * 65535)))
            e.y = UInt32(max(0, min(65535, (last.y - b.minY) / max(1, b.height - 1) * 65535)))
            play(e)
        }
    }
}

final class Host {
    struct Options {
        var identity: Identity
        /// The name of a trusted Mac, or nil for any other key.
        var trusted: (Data) -> String?
        var port: UInt16 = 0
        var loopbackOnly = false
        var advertise = true
        var allowControl = true
        var dryRunInput = false
        /// Nil when copy and paste is off. It also stays off when the viewer may only look.
        var clipboard: NSPasteboard?
        /// Where macOS puts what is being dragged.
        var dragBoard = NSPasteboard(name: .drag)
        /// For tests.
        var onInput: ((rd_Input) -> Void)?
        /// For tests, instead of a real drop when input is not played.
        var onDrop: (([URL], rd_Spot) -> Void)?
        var bitrate: UInt32 = 30_000_000
        var lowLatency = true
        /// The second value says whether the video must contain the pointer.
        var makeSource: (DispatchQueue, Bool) -> FrameSource = { ScreenSource(queue: $0, showsPointer: $1) }
        var makePointer: () -> PointerSource? = { SystemPointer() }
        var makeCover: () -> ScreenCover = { Cover() }
        /// Nil when this macOS cannot do it.
        var makeScreen: (() -> ExtraScreen)? = VirtualScreen.available ? { VirtualScreen() } : nil
        var opener: ScreenOpener = Unlocker()
        /// How long the screens stay black after the connection was lost, so that the viewer can come back.
        var coverSeconds = 30.0
    }
    let queue = DispatchQueue(label: "com.nubosoftware.dock.host", qos: .userInteractive)
    var onStatus: (String) -> Void = { _ in }
    private let options: Options
    private var door: Door?
    private(set) var port: UInt16 = 0
    var onOpen: (UInt16) -> Void = { _ in }
    /// Who is connected, or nil.
    var onViewer: (String?) -> Void = { _ in }
    private var clipboard: Clipboard?, clipTimer: DispatchSourceTimer?
    /// Something was copied here that cannot be sent.
    var onClipSkip: (String) -> Void = { _ in }
    var onFiles: (String?) -> Void = { _ in }
    func stopFiles() { queue.async { self.clipboard?.stopFiles("Copying the files was stopped.") } }
    private var alive = rd_Alive(), beat: DispatchSourceTimer?
    private var peer: Peer?, peerKey: Data?
    private let hand = HostDrag()
    /// Dropped files that wait for their turn. While the host moves the pointer itself, the viewer's input waits in `waitingInput`.
    private var drops: [([URL], rd_Spot)] = [], waitingInput: [rd_Input]?, handBusy = false
    /// The viewer's version can take part in dragging files.
    private var viewerDrags = false
    /// The drag clipboard when the button went down, how often to look at it yet, and the list that was sent for this drag.
    private var dragSeen = 0, dragLooks = 0, dragList: UInt32?, press = 0
    /// Local ports that lead to the relay or to a UDP path, and which.
    private var relayPorts: [UInt16: Lane] = [:]
    private struct Lane { let route: Route; weak var path: RTCPath? }
    /// The UDP path of this session, from the start. Video goes on its `video` channel only once the viewer's
    /// fingerprint message proved that the DTLS peer is the TLS peer: then `videoChannel` is set.
    private weak var udpPath: RTCPath?, videoChannel: RTCPath?
    private var lossTimer: DispatchSourceTimer?
    /// Why this side ended the session, shown with "Ready" afterwards.
    private var endNote: String?
    private var cover: ScreenCover?, covered = false, coverFailed = false, coverWait: DispatchWorkItem?
    /// The virtual screen. Changes wait for each other: `extraNext` is the newest size asked for meanwhile.
    private var extra: ExtraScreen?, extraOn = false, extraFailed = false, extraBusy = false, extraNext: (size: UInt32, retina: Bool)?, extraWait: DispatchWorkItem?
    /// While the password is typed, nothing else is. `unlocked` is how the last try ended.
    private var unlocking = false, unlocked = UnlockResult.open
    /// The session ends on purpose, so nobody comes back to black screens.
    private var leaving = false
    private var udpFrames = 0, controlFrames = 0, keyRequests = 0
    private var source: FrameSource?
    private var pointer: PointerSource?
    private var pointerTimer: DispatchSourceTimer?
    private var tracker = rd_Tracker()
    private var lastShape = Data(), pointerTicks = 0, pointerBusy = 0
    private var encoder = Encoder()
    private var pacer = rd_Pacer()
    /// When each frame that is not acknowledged yet was sent.
    private var sentAt: [UInt32: UInt64] = [:]
    private let input: InputPlayer
    private var waiting: (CVPixelBuffer, UInt64)?
    /// The newest picture, to send again when the screen is still and one got lost.
    private var latest: CVPixelBuffer?
    private var lastTime: UInt64 = 0
    /// How often the newest picture was sent again to make it sharper, and since when.
    private var repeats = 0, softSince: UInt64?
    private var loggedUs: UInt64 = 0
    private var needKey = true
    /// Encodes of an old viewer must not count for a new one.
    private var generation = 0
    private(set) var latencies: [UInt32] = []
    private(set) var frames = 0, skipped = 0

    init(_ o: Options) { options = o; input = InputPlayer(dryRun: o.dryRunInput); encoder.lowLatency = o.lowLatency }

    func start() throws {
        let trusted = options.trusted
        let d = Door(queue: queue, port: options.port, loopbackOnly: options.loopbackOnly, service: options.advertise ? .init(type: serviceType, txtRecord: NWTXTRecord(["id": options.identity.id])) : nil, refused: "") { [identity = options.identity] in
            trustedParameters(identity) { trusted($0) != nil }
        }
        d.onOpen = { [weak self] port in self?.port = port; self?.onOpen(port); self?.onStatus("Ready. Nobody is connected.") }
        d.onFail = { [weak self] in self?.onStatus("Cannot share: \($0)") }
        d.onPeer = { [weak self] p in
            // Checked again, because the Mac may have been removed during the handshake.
            guard let self, let key = provenKey(p.connection), let name = trusted(key) else { return p.close("") }
            // The same Mac coming back needs no goodbye.
            self.peer?.close("", bye: self.peerKey == key ? nil : Int(BYE_REPLACED))
            self.begin(p, key: key, name: name)
        }
        door = d
        try d.open()
    }

    func stop() {
        queue.sync {
            door?.close(); door = nil
            peer?.close("", bye: Int(BYE_STOPPED))
            if covered { uncover(lock: true) }
            if extraOn { setScreen(0, false) }
        }
    }

    /// Nobody is connected, and nobody may come back to black screens or a virtual one.
    private var idle: Bool { peer == nil && !covered && !extraOn && !extraBusy && !unlocking }
    var isIdle: Bool { queue.sync { idle } }
    /// Before the app restarts: in one step, so that nobody connects in between.
    func closeIfIdle() -> Bool {
        queue.sync {
            guard idle else { return false }
            door?.close(); door = nil
            return true
        }
    }

    /// 0 while it is not listening.
    var listeningPort: UInt16 { queue.sync { door == nil ? 0 : port } }
    /// A connection from this local port comes through the relay, or through a UDP path, which is `path`.
    func relayOpens(_ from: UInt16, as route: Route = .relay, path: RTCPath? = nil) { queue.sync { relayPorts[from] = Lane(route: route, path: path) } }
    func relayEnded(_ from: UInt16) { queue.async { self.relayPorts[from] = nil } }

    /// Ends the session of a Mac that is no longer trusted.
    func dismiss(_ key: Data) { queue.async { if self.peerKey == key { self.leaving = true; self.peer?.close("", bye: Int(BYE_REMOVED)) } } }
    /// Asked for on this Mac.
    func disconnect() { queue.async { self.leaving = true; self.peer?.close("", bye: Int(BYE_DISCONNECTED)) } }

    private func begin(_ p: Peer, key: Data, name: String) {
        generation += 1
        peer = p; peerKey = key
        leaving = false; coverFailed = false; unlocked = .open
        coverWait?.cancel(); coverWait = nil
        extraWait?.cancel(); extraWait = nil; extraFailed = false
        needKey = true
        udpPath = nil; videoChannel = nil; lossTimer?.cancel(); lossTimer = nil; endNote = nil
        viewerDrags = false; dragLooks = 0; dragList = nil
        waiting = nil; latest = nil; repeats = 0; softSince = nil; loggedUs = 0
        rd_pacer_start(options.bitrate, &pacer); sentAt = [:]
        p.onMessage = { [weak self] h, body in self?.handle(h, body) }
        p.onClose = { [weak self, weak p] _ in if let self, let p, self.peer === p { self.end() } }
        onViewer(name)
        startBeat()
        startClipboard(p)
        pointer = options.makePointer()
        startPointer()
        startSource()
        var route = Route.direct
        if case .hostPort(_, let from) = p.connection.endpoint, let lane = relayPorts[from.rawValue] {
            route = lane.route
            if route == .udp { udpPath = lane.path }
        }
        sendFingerprints()
        ping()
        onStatus("\(name) is connected (\(route.rawValue))\(options.allowControl ? " and can control this Mac" : " and can see this screen").")
    }

    /// Not while the screens change: the capture would fail and end the session.
    private func startSource() {
        guard peer != nil, source == nil, !extraBusy else { return }
        let s = options.makeSource(queue, pointer == nil)
        s.onFrame = { [weak self] b, t in self?.offer(b, t) }
        // It may come on any queue, and late, when another source has taken its place.
        s.onStop = { [weak self, weak s] why in self?.queue.async {
            guard let self, let s, self.source === s else { return }
            self.onStatus(why)
            self.peer?.close(why, bye: Int(BYE_CAPTURE))
        } }
        source = s
        s.start()
    }
    private func pauseSource() {
        source?.onFrame = nil; source?.onStop = nil
        source?.stop(); source = nil
        waiting = nil; latest = nil
    }

    private func end() {
        generation += 1
        peer = nil; peerKey = nil
        udpPath = nil; videoChannel = nil; lossTimer?.cancel(); lossTimer = nil
        beat?.cancel(); beat = nil
        clipTimer?.cancel(); clipTimer = nil
        clipboard?.stopFiles("The connection ended before the files were copied."); clipboard = nil
        onViewer(nil)
        source?.stop(); source = nil
        pointerTimer?.cancel(); pointerTimer = nil; pointer = nil
        encoder.stop()
        waiting = nil; latest = nil
        drops = []; dragLooks = 0; dragList = nil; press += 1
        if waitingInput != nil { waitingInput = [] }
        input.releaseAll()
        if door != nil { onStatus("Ready. Nobody is connected." + (endNote.map { " " + $0 } ?? "")) }
        endNote = nil
        if covered { if leaving || door == nil { uncover(lock: true) } else { waitCovered() } }
        if extraOn { if leaving || door == nil { setScreen(0, false) } else { waitScreen() } }
        leaving = false
    }

    // The virtual screen

    private func setScreen(_ size: UInt32, _ retina: Bool) {
        guard options.allowControl, let make = options.makeScreen else { return }
        if extraBusy { extraNext = (size, retina); return }
        let w = Int(size >> 16), h = Int(size & 0xffff)
        extraFailed = false
        if size == 0 && !extraOn { return ping() }
        guard size == 0 || (640...3840).contains(w) && (400...2400).contains(h) else { extraFailed = true; return ping() }
        let e = extra ?? make()
        extra = e
        e.onEnd = { [weak self] in self?.queue.async { if let self, self.extraOn { self.extraOn = false; self.ping() } } }
        extraBusy = true
        pauseSource()
        let done = { [weak self] (on: Bool) in self?.queue.async {
            guard let self else { return }
            self.extraBusy = false; self.extraOn = on; self.extraFailed = !on && size != 0
            if let n = self.extraNext { self.extraNext = nil; self.setScreen(n.size, n.retina); if self.extraBusy { return } }
            self.startSource()
            self.ping()
            if self.extraOn && self.peer == nil { self.waitScreen() }
        } }
        if size == 0 { e.hide { done(false) } } else { e.show(width: w, height: h, retina: retina) { ok in done(ok) } }
    }

    /// As with black screens: the viewer may come back.
    private func waitScreen() {
        let w = DispatchWorkItem { [weak self] in if let self, self.extraOn { self.setScreen(0, false) } }
        extraWait?.cancel(); extraWait = w
        queue.asyncAfter(deadline: .now() + (door == nil ? 0 : options.coverSeconds), execute: w)
    }

    // Black screens

    private func setCover(_ flags: UInt32) {
        guard options.allowControl else { return }
        switch Int(flags) {
        case Int(COVER_ON):
            coverFailed = false
            if covered { return ping() }
            let c = cover ?? options.makeCover()
            cover = c
            // Somebody at this Mac wants it back.
            c.onWayOut = { [weak self] in self?.queue.async { self?.takeBack() } }
            c.onFail = { [weak self] in self?.queue.async { if let self, self.covered { self.coverFailed = true; self.uncover(lock: true) } } }
            c.cover { [weak self] ok in self?.queue.async {
                guard let self else { return }
                self.covered = ok; self.coverFailed = !ok
                self.ping()
                if ok && self.peer == nil { self.waitCovered() }
            } }
        case Int(COVER_OFF): coverFailed = false; if covered { uncover(lock: false) } else { ping() }
        case Int(COVER_LEAVE): if covered { uncover(lock: true) }
        default: break
        }
    }

    private func uncover(lock: Bool) {
        covered = false
        coverWait?.cancel(); coverWait = nil
        cover?.uncover(lock: lock) { [weak self] ok in if !ok { self?.onStatus("This Mac could not be locked after its screen was black.") } }
        ping()
    }

    private func waitCovered() {
        let w = DispatchWorkItem { [weak self] in if let self, self.covered { self.uncover(lock: true) } }
        coverWait?.cancel(); coverWait = w
        queue.asyncAfter(deadline: .now() + options.coverSeconds, execute: w)
    }

    private func takeBack() {
        guard covered else { return }
        leaving = true
        if let peer { peer.close("", bye: Int(BYE_DISCONNECTED)) } else { uncover(lock: true) }
    }

    /// Types the password into this Mac's lock screen.
    private func unlock(_ body: Data) {
        guard options.allowControl, !unlocking else { return }
        unlocked = .open
        guard options.opener.isLocked else { return ping() }
        guard let password = String(data: body, encoding: .utf8), !password.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { unlocked = .untyped; return ping() }
        unlocking = true
        input.releaseAll()
        ping()
        options.opener.unlock(password) { [weak self] r in self?.queue.async {
            guard let self else { return }
            self.unlocking = false; self.unlocked = r
            self.ping()
        } }
    }

    /// Before the app quits, because the screens come back with it.
    func lockIfCovered() { if queue.sync(execute: { covered }) { _ = ScreenLock.lock() } }

    private func ping() {
        var f = clipboard != nil ? PING_DRAGS : 0
        if options.allowControl { f |= PING_COVERS }
        if covered { f |= PING_COVERED }
        if coverFailed { f |= PING_COVER_FAILED }
        if options.allowControl && options.makeScreen != nil { f |= PING_SCREENS | (extraOn ? PING_VIRTUAL : 0) | (extraFailed ? PING_VIRTUAL_FAILED : 0) }
        if options.allowControl {
            f |= PING_UNLOCKS
            if options.opener.isLocked { f |= PING_LOCKED | (unlocked == .wrong ? PING_WRONG : unlocked == .untyped ? PING_UNTYPED : 0) }
        }
        peer?.send(kind: MSG_PING, flags: UInt32(f))
    }

    private func startClipboard(_ p: Peer) {
        guard let board = options.clipboard, options.allowControl else { return }
        let c = Clipboard(queue: queue, board: board) { [weak p] kind, flags, id, body in p?.send(kind: kind, flags: flags, id: id, body: body) }
        c.onSkip = { [weak self] in self?.onClipSkip($0) }
        c.onProgress = { [weak self] in self?.onFiles($0) }
        c.onDrop = { [weak self] files, spot in self?.drops.append((files, spot)); self?.nextDrop() }
        // What was copied here before the session stays here.
        clipboard = c
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(50))
        t.setEventHandler { [weak self, weak c] in c?.check(); c?.tick(); self?.nextDrop() }
        t.resume()
        clipTimer = t
    }

    // Dragging files

    private func play(_ e: rd_Input) {
        // Not kept for later either: it may be the password, typed by hand, and the lock screen may be gone by then.
        if unlocking { return }
        if waitingInput != nil { waitingInput?.append(e); return }
        input.play(e)
        options.onInput?(e)
        if e.kind != IN_KEY_DOWN && e.kind != IN_KEY_UP { rd_tracker_viewer_moved(&tracker, e.x, e.y, nowUs()) }
        guard viewerDrags, clipboard != nil else { return }
        if e.kind == IN_BUTTON_DOWN && e.code == 0 { dragSeen = options.dragBoard.changeCount; dragLooks = 20; dragList = nil; press += 1 }
        if e.kind == IN_BUTTON_UP && e.code == 0 { dragLooks = 0; dragList = nil; press += 1 }
        if e.kind == IN_MOVE && dragLooks > 0 { lookForDrag() }
    }

    private func playWaiting() {
        let all = waitingInput ?? []
        waitingInput = nil; handBusy = false
        all.forEach(play)
        nextDrop()
    }

    /// The viewer began to drag something here. If it is files, the viewer gets their list, in case they are taken out of its window.
    private func lookForDrag() {
        guard options.dragBoard.changeCount != dragSeen else { return }
        // Programs may fill it a moment after it changed.
        dragLooks -= 1
        guard options.dragBoard.types?.contains(.fileURL) == true else { return }
        dragLooks = 0
        let mine = press
        clipboard?.offer({ [board = options.dragBoard] in Clipboard.dragged(board) }, at: nil) { [weak self] id in if let self, self.press == mine { self.dragList = id } }
    }

    /// The viewer's Mac goes on with this drag.
    private func handOver(_ id: UInt32) {
        guard id == dragList, input.buttons & 1 != 0, !handBusy else { return }
        dragList = nil; dragLooks = 0
        if input.dryRun { return input.releaseAll() }
        handBusy = true; waitingInput = []
        hand.refuse(at: input.last, letGo: { [weak self] in self?.queue.sync { self?.input.releaseAll() } }, done: { [weak self] in self?.queue.async { self?.playWaiting() } })
    }

    /// Not while somebody holds a button.
    private func nextDrop() {
        guard !handBusy, input.buttons == 0, !drops.isEmpty, input.dryRun || !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return }
        let (files, spot) = drops.removeFirst()
        if input.dryRun { options.onDrop?(files, spot); return }
        handBusy = true; waitingInput = []
        hand.drop(files, at: InputPlayer.place(spot.x, spot.y)) { [weak self] ok in
            self?.queue.async {
                if !ok { self?.onClipSkip("The program at that place did not take the dropped files.") }
                self?.playWaiting()
            }
        }
    }

    private func startBeat() {
        rd_alive_start(&alive, nowUs())
        beat?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            guard let self, let peer = self.peer else { return }
            if rd_alive_dead(&self.alive, nowUs()) == 1 { return peer.close("") }
            self.ping()
        }
        t.resume()
        beat = t
    }

    private func startPointer() {
        guard pointer != nil else { return }
        rd_tracker_start(&tracker)
        lastShape = Data(); pointerTicks = 0; pointerBusy = 0
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .microseconds(16_667), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.sendPointer() }
        t.resume()
        pointerTimer = t
    }

    /// The place 60 times a second and the shape 20 times, each only when it changed.
    private func sendPointer() {
        // Wait while the connection has not taken the last one, so that a stalled link does not collect many.
        guard let pointer, let peer, pointerBusy == 0 else { return }
        let g = generation
        func send(_ kind: Int, _ body: Data) {
            pointerBusy += 1
            peer.send(kind: kind, time: nowUs(), body: body) { [weak self] in if let self, self.generation == g { self.pointerBusy -= 1 } }
        }
        pointerTicks += 1
        if pointerTicks % 3 == 1, let s = pointer.shape(), s != lastShape {
            lastShape = s
            send(MSG_SHAPE, s)
        }
        let p = pointer.place()
        if rd_tracker_observe(&tracker, p.x, p.y, p.visible ? 1 : 0, nowUs()) == 1 {
            var m = rd_Pointer(x: p.x, y: p.y, state: (p.visible ? 1 : 0) | (options.allowControl ? 2 : 0))
            var body = Data(count: 12)
            guard body.withUnsafeMutableBytes({ rd_put_pointer(&m, $0.bindMemory(to: UInt8.self).baseAddress, 12) }) == 1 else { return }
            send(MSG_POINTER, body)
        }
    }

    private func handle(_ h: rd_Header, _ body: Data) {
        rd_alive_heard(&alive, nowUs())
        switch Int(h.kind) {
        case Int(MSG_ACK):
            let old = pacer.bitrate, now = nowUs()
            guard let sent = sentAt[h.id], h.time_us <= now, rd_pacer_ack(&pacer, h.id, sent, now) == 1 else { return }
            sentAt = sentAt.filter { $0.key > h.id }
            latencies.append(UInt32(clamping: now - h.time_us))
            if latencies.count > 20_000 { latencies.removeFirst(10_000) }
            if pacer.bitrate != old { encoder.setBitrate(pacer.bitrate); logRate(now) }
            pump()
        case Int(MSG_EVENT):
            guard options.allowControl else { return }
            var e = rd_Input()
            if body.withUnsafeBytes({ rd_parse_input($0.bindMemory(to: UInt8.self).baseAddress, body.count, &e) }) == 1 {
                play(e)
            }
        case Int(MSG_PING): viewerDrags = h.flags & 1 != 0
        case Int(MSG_DRAG): handOver(h.id)
        case Int(MSG_COVER): setCover(h.flags)
        case Int(MSG_UNLOCK): unlock(body)
        case Int(MSG_SCREEN): setScreen(h.id, h.flags & 1 != 0)
        case Int(MSG_CLIP): clipboard?.receive(h, body)
        case Int(MSG_CLIP_ACK): clipboard?.acknowledged(h.id)
        case Int(MSG_FILE_GET): clipboard?.asked(h, body)
        case Int(MSG_FILE_PART): clipboard?.part(h, body)
        case Int(MSG_FINGERPRINT): checkFingerprints(body)
        case Int(MSG_KEY_REQUEST):
            keyRequests += 1
            needKey = true
            sendAgain()
        default: break
        }
    }

    /// Keeps only the newest picture. An older one that could not be sent yet is replaced.
    private func offer(_ b: CVPixelBuffer, _ t: UInt64) {
        countLost()
        if waiting != nil { skipped += 1 }
        waiting = (b, t)
        latest = b
        repeats = 0; softSince = nil
        pump()
    }

    /// A still screen gives no new picture, so a lost one would never be replaced.
    private func sendAgain() {
        if waiting == nil, let latest { waiting = (latest, nowUs()) }
        pump()
    }
    /// After a pause, so that an encoder that keeps failing does not keep the processor busy.
    private func sendAgainSoon() {
        let g = generation
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in if let self, self.generation == g { self.sendAgain() } }
    }

    private func pump() {
        guard let (b, captured) = waiting, peer != nil else { return }
        let old = (encoder.width, encoder.height)
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        guard rd_pacer_begin(&pacer) == 1 else { return }
        waiting = nil
        guard encoder.prepare(width: w, height: h, bitrate: pacer.bitrate) else {
            _ = rd_pacer_finish(&pacer, 1)
            onStatus("The video encoder could not start")
            peer?.close("")
            return
        }
        if old != (w, h) { needKey = true }
        // The encoder needs rising times, and a picture sent again has a newer time than its capture.
        let t = max(captured, lastTime + 1)
        lastTime = t
        let key = needKey, g = generation
        needKey = false
        encoder.encode(b, time: t, key: key) { [weak self] sample in
            guard let self else { return }
            self.queue.async { if self.generation == g { self.encoded(sample, time: t, wasKey: key) } }
        }
    }

    private func encoded(_ sample: CMSampleBuffer?, time: UInt64, wasKey: Bool) {
        guard let sample, let block = sample.dataBuffer, let peer else {
            _ = rd_pacer_finish(&pacer, 1)
            if wasKey { needKey = true }
            return sendAgainSoon()
        }
        let notSync = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        if !notSync, let f = sample.formatDescription { peer.send(kind: MSG_CONFIG, body: Self.parameterSets(f)) }
        var data = Data(count: block.dataLength)
        let copied = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: block.dataLength, destination: $0.baseAddress!) }
        let id = rd_pacer_finish(&pacer, copied == noErr ? 0 : 1)
        guard id != 0 else { needKey = true; return sendAgainSoon() }
        frames += 1
        sentAt[id] = nowUs()
        // Keyframes, with their CONFIG, and big frames stay reliable and in order on `control`.
        if let v = videoChannel, notSync, data.count <= Self.videoMax {
            var h = rd_Header(kind: UInt32(MSG_FRAME), flags: 0, len: UInt32(data.count), id: id, time_us: time)
            var m = Data(count: 24)
            _ = m.withUnsafeMutableBytes { rd_put_header(&h, $0.bindMemory(to: UInt8.self).baseAddress, 24) }
            m.append(data)
            // A refused frame is never acknowledged: the pacer counts it as lost, and the viewer asks for a keyframe.
            if v.sendVideo(m) { udpFrames += 1 } else { skipped += 1 }
        } else {
            controlFrames += 1
            rd_pacer_reliable(&pacer, id)
            peer.send(kind: MSG_FRAME, flags: notSync ? 0 : 1, id: id, time: time, body: data)
        }
        sharpen(Encoder.lumaError(sample))
        pump()
    }

    // Sharp text on a still screen

    /// A page of text looks sharp below this (45 dB).
    private static let sharpError = 2.0
    /// About three seconds, for a picture that never gets there.
    private static let maxRepeats = 90
    private static let log = Logger(subsystem: "com.nubosoftware.dock", category: "video")

    /// At a low bit rate the first picture after a large change, such as another tab, is soft. Each frame after it adds
    /// detail, but a still screen gives none, so the same picture is sent again until it is sharp. The pacer counts these
    /// like any other frame, and a new picture takes their place.
    private func sharpen(_ error: Double?) {
        guard let error, error > Self.sharpError, repeats < Self.maxRepeats else {
            if let since = softSince {
                Self.log.notice("still picture: error \(error ?? -1, format: .fixed(precision: 1)) after \((nowUs() - since) / 1000) ms, sent again \(self.repeats) times, \(self.pacer.bitrate / 1000) kbit/s")
                softSince = nil
            }
            return
        }
        if softSince == nil { softSince = nowUs() }
        let g = generation, shown = latest
        queue.asyncAfter(deadline: .now() + .milliseconds(33)) { [weak self] in
            guard let self, self.generation == g, self.waiting == nil, self.latest === shown else { return }
            self.repeats += 1
            self.sendAgain()
        }
    }

    /// To find out why a picture is soft or slow, see README. At most once a second.
    private func logRate(_ now: UInt64) {
        guard now - loggedUs >= 1_000_000 else { return }
        loggedUs = now
        Self.log.notice("bit rate \(self.pacer.bitrate / 1000) kbit/s, acknowledged after \(self.pacer.smooth_us / 1000) ms, best \(self.pacer.best_us / 1000) ms")
    }

    /// The decoder's setup data: each HEVC parameter set after its length in two bytes.
    private static func parameterSets(_ f: CMFormatDescription) -> Data {
        var out = Data(), count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?, n = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard let p, n < 65536 else { continue }
            out.append(contentsOf: [UInt8(n >> 8), UInt8(n & 255)])
            out.append(p, count: n)
        }
        return out
    }

    // Video over UDP

    private static let videoMax = 65_536
    /// Only for tests: the host reports a wrong fingerprint for the viewer, or none at all, as an older version would.
    static var testForgesFingerprint = false, testSendsNoFingerprint = false

    /// Over TLS: this side's DTLS fingerprint, then the viewer's as this side sees it.
    private func sendFingerprints() {
        guard let f = udpPath?.fingerprints, !Self.testSendsNoFingerprint else { return }
        peer?.send(kind: MSG_FINGERPRINT, body: f.local + (Self.testForgesFingerprint ? Data(count: 32) : f.remote))
    }

    /// The viewer's view must match this side's: its own is the one DTLS checked here, and it saw this side's.
    private func checkFingerprints(_ body: Data) {
        guard let path = udpPath, videoChannel == nil else { return }
        guard let f = path.fingerprints, body.count == 64, body.prefix(32) == f.remote, body.suffix(32) == f.local else {
            let why = Viewer.checkFailed
            onStatus(why)
            endNote = why
            peer?.close(why)
            return
        }
        videoChannel = path
        // Frames lost on `video` are never acknowledged. Also while the screen is still, so that the pacer's clock moves.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.countLost() }
        t.resume()
        lossTimer = t
    }

    private func countLost() {
        guard videoChannel != nil else { return }
        let old = pacer.bitrate, now = nowUs()
        guard rd_pacer_lost(&pacer, now) > 0 else { return }
        if pacer.bitrate != old { encoder.setBitrate(pacer.bitrate); logRate(now) }
        pump()
    }

    func videoCounts() -> (udp: Int, control: Int, keyRequests: Int) { queue.sync { (udpFrames, controlFrames, keyRequests) } }

    func snapshot() -> (frames: Int, skipped: Int, bitrate: UInt32, inputs: Int, bytes: Int, encoder: String, latencies: [UInt32]) {
        queue.sync { (frames, skipped, pacer.bitrate, input.count, peer?.bytesSent ?? 0, encoder.name, latencies) }
    }
}

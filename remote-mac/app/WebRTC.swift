// A direct path between two Macs over UDP: one WebRTC connection (libdatachannel's C API) with two data channels,
// negotiated in advance with fixed IDs:
// - `control` (ID 0): reliable and in order. Its bytes are copied to and from a TCP connection on 127.0.0.1, as
//   RelayBridge does with the relay, so that the usual Peer (TLS 1.3 and the device-key check) runs inside it.
// - `video` (ID 1): unordered, with no retransmission (maxRetransmits 0). One message is one frame.
//
// Signaling is trickle. What `onSignal` gives and `signal` takes, as `session.signal`'s `data`, is one of:
//   {"type": "offer" | "answer", "sdp": String}    a description. The viewer sends the offer, the host the answer.
//   {"candidate": String, "mid": String}           one ICE candidate, "a=candidate:..." as libdatachannel writes it.
// Anything else, or anything libdatachannel refuses, ends the path with onFailed("bad signal"). Once both channels
// are open, signals are ignored.
//
// Only IPv4: the socket is bound to 0.0.0.0, and IPv6 candidates from the other side are dropped. libjuice gives up the
// whole ICE agent on any receive error, such as EHOSTUNREACH from an IPv6 candidate on a Mac without an IPv6 route.
import Foundation
import Network
import os

/// Create it, set its callbacks and call its methods on `queue`; all callbacks run there. Negotiation starts on the next
/// turn of `queue`. `sendVideo` and `fingerprints` may be used from any thread.
final class RTCPath {
    enum Role { case viewer, host }
    /// A description or a candidate for the other side.
    var onSignal: (([String: Any]) -> Void)?
    /// Both channels are open. Called at most once.
    var onOpen: (() -> Void)?
    /// The connection failed or was lost, the other side closed it, a signal was bad, or the bridged TCP connection
    /// ended. Called at most once, never after `close()`. The path is closed by then.
    var onFailed: ((String) -> Void)?
    var onVideo: ((Data) -> Void)?

    private let role: Role, queue: DispatchQueue
    private let pc: Int32
    /// What libdatachannel's callbacks find through their user pointer. It outlives the path a little, see `end`.
    private let token: Unmanaged<Token>
    /// Guards `over`, `control` and `video` against `sendVideo` and `fingerprints` on other threads. Changed only on `queue`.
    private let lock = NSLock()
    private var over = false, control: Int32 = -1, video: Int32 = -1
    /// From the remote description that was accepted, under `lock`.
    private var remoteFingerprint: Data?
    private var haveRemote = false, early: [(String, String)] = [], open = Set<Int32>(), opened = false
    // The control bridge
    private var local: NWConnection?, listener: NWListener?, localReady = false, inbox: [Data] = [], inboxBytes = 0
    private var reading = false, waitingLow = false, localDone = false, opening: ((UInt16) -> Void)?

    private static let videoLimit = 256 * 1024, controlHigh = 1024 * 1024, controlLow = 256 * 1024, inboxLimit = 16 * 1024 * 1024
    /// libdatachannel's errors go to the system log (Console, category webrtc), not to standard output.
    private static let log = Logger(subsystem: "com.nubosoftware.dock", category: "webrtc")
    private static let logger: Void = rtcInitLogger(RTC_LOG_ERROR) { _, m in if let m { RTCPath.log.error("\(String(cString: m), privacy: .public)") } }

    private final class Token {
        let queue: DispatchQueue
        weak var path: RTCPath?
        init(_ q: DispatchQueue) { queue = q }
    }

    init(role: Role, stun: [String], queue: DispatchQueue) {
        _ = Self.logger
        self.role = role; self.queue = queue
        let t = Token(queue)
        token = Unmanaged.passRetained(t)
        let servers = stun.map { strdup("stun:" + $0) }, bind = strdup("0.0.0.0")
        defer { servers.forEach { free($0) }; free(bind) }
        var list = servers.map { UnsafePointer<CChar>($0) }
        var cfg = rtcConfiguration()
        cfg.bindAddress = UnsafePointer(bind)
        cfg.disableAutoNegotiation = false
        pc = list.withUnsafeMutableBufferPointer { b in
            cfg.iceServers = b.baseAddress; cfg.iceServersCount = Int32(b.count)
            return rtcCreatePeerConnection(&cfg)
        }
        t.path = self
        guard pc >= 0 else { queue.async { self.fail("webrtc") }; return }
        let me = token.toOpaque()
        rtcSetUserPointer(pc, me)
        rtcSetLocalDescriptionCallback(pc) { _, sdp, type, ptr in
            guard let sdp, let type else { return }
            let s = String(cString: sdp), t = String(cString: type)
            RTCPath.hop(ptr) { $0.localDescription(s, t) }
        }
        rtcSetLocalCandidateCallback(pc) { _, cand, mid, ptr in
            guard let cand, let mid else { return }
            let c = String(cString: cand), m = String(cString: mid)
            RTCPath.hop(ptr) { $0.localCandidate(c, m) }
        }
        rtcSetStateChangeCallback(pc) { _, state, ptr in RTCPath.hop(ptr) { $0.changed(state) } }
        // The host makes its channels after the offer: before it, they would make it offer too.
        if role == .viewer { queue.async { if !self.over && !self.makeChannels() { self.fail("webrtc") } } }
    }

    deinit { end() }

    /// Runs `f` on the path's queue, if the path is still there. On libdatachannel's threads: touches nothing else.
    private static func hop(_ ptr: UnsafeMutableRawPointer?, _ f: @escaping (RTCPath) -> Void) {
        guard let ptr else { return }
        let t = Unmanaged<Token>.fromOpaque(ptr).takeUnretainedValue()
        t.queue.async { if let p = t.path, !p.over { f(p) } }
    }

    private func makeChannels() -> Bool {
        func make(_ label: String, _ stream: UInt16, unreliable: Bool) -> Int32 {
            var i = rtcDataChannelInit()
            i.negotiated = true; i.manualStream = true; i.stream = stream
            if unreliable { i.reliability.unordered = true; i.reliability.unreliable = true; i.reliability.maxRetransmits = 0 }
            let dc = rtcCreateDataChannelEx(pc, label, &i)
            guard dc >= 0 else { return dc }
            rtcSetUserPointer(dc, token.toOpaque())
            rtcSetOpenCallback(dc) { id, ptr in RTCPath.hop(ptr) { $0.channelOpened(id) } }
            rtcSetClosedCallback(dc) { _, ptr in RTCPath.hop(ptr) { $0.fail("peer closed") } }
            rtcSetErrorCallback(dc) { _, _, ptr in RTCPath.hop(ptr) { $0.fail("channel error") } }
            rtcSetMessageCallback(dc) { id, msg, size, ptr in
                guard ptr != nil, let msg else { return }
                // A negative size is a text message with its terminating zero.
                let d = Data(bytes: msg, count: size < 0 ? max(0, Int(-size) - 1) : Int(size))
                RTCPath.hop(ptr) { $0.received(id, d) }
            }
            return dc
        }
        let c = make("control", 0, unreliable: false), v = make("video", 1, unreliable: true)
        lock.lock(); control = c; video = v; lock.unlock()
        guard c >= 0, v >= 0 else { return false }
        rtcSetBufferedAmountLowThreshold(c, Int32(Self.controlLow))
        rtcSetBufferedAmountLowCallback(c) { _, ptr in RTCPath.hop(ptr) { $0.drained() } }
        return true
    }

    // MARK: Signaling

    /// Once the path is open, nothing more is needed, and a stray or late signal is ignored rather than ending it.
    func signal(_ data: [String: Any]) {
        guard !over, !opened else { return }
        if data["type"] != nil || data["sdp"] != nil {
            // Exactly one fingerprint line, so that the one reported is the one DTLS checks: libdatachannel would take a
            // media-level line over a session-level one, the last of several, and any hash.
            guard let type = data["type"] as? String, let sdp = data["sdp"] as? String, type == (role == .viewer ? "answer" : "offer"), !haveRemote,
                  let theirs = Self.fingerprint(sdp), rtcSetRemoteDescription(pc, Self.ipv4Only(sdp), type) >= 0 else { return fail("bad signal") }
            haveRemote = true
            lock.lock(); remoteFingerprint = theirs; lock.unlock()
            // Setting the offer made the answer already, so these don't start a new offer.
            if role == .host && !makeChannels() { return fail("bad signal") }
            let waiting = early; early = []
            for (c, m) in waiting where !over { add(c, m) }
        } else if data["candidate"] != nil {
            guard let c = data["candidate"] as? String, let m = data["mid"] as? String, let v4 = Self.isIPv4(c) else { return fail("bad signal") }
            guard v4 else { return }
            if haveRemote { add(c, m) } else if early.count < 64 { early.append((c, m)) } else { fail("bad signal") }
        } else {
            fail("bad signal")
        }
    }

    private func add(_ c: String, _ m: String) { if rtcAddRemoteCandidate(pc, c, m) < 0 { fail("bad signal") } }

    private func localDescription(_ sdp: String, _ type: String) { onSignal?(["type": type, "sdp": sdp]) }

    private func localCandidate(_ c: String, _ m: String) { if Self.isIPv4(c) == true { onSignal?(["candidate": c, "mid": m]) } }

    /// Whether a candidate's address is IPv4, or nil when it isn't a candidate.
    static func isIPv4(_ c: String) -> Bool? {
        let s = c.hasPrefix("a=") ? c.dropFirst(2) : Substring(c)
        let f = s.split(separator: " ")
        guard s.hasPrefix("candidate:"), f.count >= 8 else { return nil }
        return IPv4Address(String(f[4])) != nil && f[4].allSatisfy { $0.isNumber || $0 == "." }
    }

    /// The description without its IPv6 candidates.
    static func ipv4Only(_ sdp: String) -> String {
        sdp.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("a=candidate:") || isIPv4(String($0)) == true }.joined(separator: "\r\n")
    }

    // MARK: State

    private func changed(_ s: rtcState) {
        if s == RTC_FAILED { fail("connection failed") } else if s == RTC_DISCONNECTED || s == RTC_CLOSED { fail("connection lost") }
    }

    private func channelOpened(_ id: Int32) {
        open.insert(id)
        guard !opened, open.contains(control), open.contains(video) else { return }
        opened = true
        pump()
        onOpen?()
    }

    private func received(_ id: Int32, _ d: Data) {
        if id == video { onVideo?(d) } else if id == control { toLocal(d) }
    }

    /// Ends with a reason for `onFailed`.
    private func fail(_ why: String) {
        guard !over else { return }
        let f = onFailed
        end()
        f?(why)
    }

    /// Stops it. No callback comes after this.
    func close() { end() }

    private func end() {
        lock.lock()
        if over { lock.unlock(); return }
        over = true
        // libdatachannel finds no user pointer from here on, and stops calling back.
        for id in [control, video, pc] where id >= 0 { rtcSetUserPointer(id, nil) }
        for id in [control, video] where id >= 0 { rtcDelete(id) }
        if pc >= 0 { rtcDeletePeerConnection(pc) }
        control = -1; video = -1
        lock.unlock()
        token.takeUnretainedValue().path = nil
        // A callback on another thread may have taken the pointer just before it was cleared. It only reads the token.
        let t = token
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { t.release() }
        onSignal = nil; onOpen = nil; onFailed = nil; onVideo = nil; opening = nil
        listener?.cancel(); listener = nil
        if let c = local {
            // Lets what was already given to it go out first.
            c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            queue.asyncAfter(deadline: .now() + 2) { c.cancel() }
        }
        local = nil; inbox = []
    }

    // MARK: Video

    /// False when the frame wasn't taken: the channel isn't open, or more than 256 KiB wait to go out.
    func sendVideo(_ d: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !over, video >= 0, rtcIsOpen(video), rtcGetBufferedAmount(video) <= Self.videoLimit else { return false }
        return d.withUnsafeBytes { rtcSendMessage(video, $0.bindMemory(to: CChar.self).baseAddress, Int32(d.count)) } >= 0
    }

    /// The SHA-256 fingerprints of this side's DTLS certificate and the other side's, from the two descriptions. The
    /// remote one is the single fingerprint line that `signal` let through, which is the one DTLS verifies.
    var fingerprints: (local: Data, remote: Data)? {
        lock.lock(); defer { lock.unlock() }
        guard !over, pc >= 0 else { return nil }
        func text(_ get: (Int32, UnsafeMutablePointer<CChar>?, Int32) -> Int32) -> String? {
            let n = get(pc, nil, 0)
            guard n > 0 else { return nil }
            var b = [CChar](repeating: 0, count: Int(n) + 1)
            guard get(pc, &b, Int32(b.count)) >= 0 else { return nil }
            return String(cString: b)
        }
        guard let l = text(rtcGetLocalDescription).flatMap(Self.fingerprint), let r = remoteFingerprint else { return nil }
        return (l, r)
    }

    /// The bytes of the description's `a=fingerprint:sha-256 AA:BB:...` line. Nil unless there is exactly one
    /// `a=fingerprint:` line, at any level and with any hash, and it is a well-formed SHA-256 one.
    static func fingerprint(_ sdp: String) -> Data? {
        let lines = sdp.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased().hasPrefix("a=fingerprint:") }
        guard lines.count == 1 else { return nil }
        let f = lines[0].dropFirst("a=fingerprint:".count).split(separator: " ", omittingEmptySubsequences: true)
        guard f.count == 2, f[0].lowercased() == "sha-256" else { return nil }
        let hex = f[1].split(separator: ":", omittingEmptySubsequences: false)
        guard hex.count == 32 else { return nil }
        var d = Data()
        for h in hex { guard h.count == 2, let b = UInt8(h, radix: 16) else { return nil }; d.append(b) }
        return d
    }

    // MARK: The control bridge

    private static func tcp() -> NWParameters {
        let t = NWProtocolTCP.Options()
        t.noDelay = true
        return NWParameters(tls: nil, tcp: t)
    }

    /// The host's side: connects to the host's listener. `opening` gets the port the connection comes from, before any byte passes.
    func bridgeControl(listenerPort: UInt16, opening: ((UInt16) -> Void)? = nil) {
        guard !over, local == nil, listener == nil, let port = NWEndpoint.Port(rawValue: listenerPort) else { return }
        let c = NWConnection(host: "127.0.0.1", port: port, using: Self.tcp())
        local = c
        self.opening = opening
        c.stateUpdateHandler = { [weak self] s in self?.localChanged(s) }
        c.start(queue: queue)
    }

    /// The viewer's side. `ready` gets a local address that leads to the host. It takes one connection.
    func bridgeControl(ready: @escaping (NWEndpoint) -> Void) {
        guard !over, local == nil, listener == nil else { return }
        let p = Self.tcp()
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: p) else { return fail("local") }
        listener = l
        l.newConnectionHandler = { [weak self] c in
            guard let self, !self.over, self.local == nil else { return c.cancel() }
            self.local = c
            self.listener?.cancel(); self.listener = nil
            c.stateUpdateHandler = { [weak self] s in self?.localChanged(s) }
            c.start(queue: self.queue)
        }
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard let self, !self.over else { return }
            if case .ready = s, let port = l?.port { ready(.hostPort(host: "127.0.0.1", port: port)) }
            if case .failed = s { self.fail("local") }
        }
        l.start(queue: queue)
    }

    private func localChanged(_ s: NWConnection.State) {
        guard !over else { return }
        switch s {
        case .ready:
            if let o = opening, case .hostPort(_, let p)? = local?.currentPath?.localEndpoint { o(p.rawValue) }
            opening = nil
            guard !over else { return }
            localReady = true
            let waiting = inbox; inbox = []; inboxBytes = 0
            waiting.forEach(toLocal)
            pump()
        case .failed, .waiting: fail("local connection failed")
        default: break
        }
    }

    /// From `control` to the TCP connection. Kept until the connection is there.
    private func toLocal(_ d: Data) {
        guard localReady, let c = local else {
            inbox.append(d); inboxBytes += d.count
            return inboxBytes > Self.inboxLimit ? fail("local connection too slow") : ()
        }
        c.send(content: d, completion: .contentProcessed { [weak self] e in if e != nil { self?.fail("local connection failed") } })
    }

    /// From the TCP connection to `control`. Reads again only while `control` has room.
    private func pump() {
        guard !over, opened, localReady, !reading, !waitingLow, !localDone, let c = local else { return }
        reading = true
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] d, _, done, e in
            guard let self, !self.over else { return }
            self.reading = false
            if let d, !d.isEmpty {
                let r = d.withUnsafeBytes { rtcSendMessage(self.control, $0.bindMemory(to: CChar.self).baseAddress, Int32(d.count)) }
                guard r >= 0 else { return self.fail("control send failed") }
                if rtcGetBufferedAmount(self.control) > Self.controlHigh { self.waitingLow = true }
            }
            if done || e != nil { self.localDone = true; return self.finish(Date()) }
            self.pump()
        }
    }

    private func drained() { waitingLow = false; pump() }

    /// The TCP connection ended. Lets `control` send what it holds, for 2 seconds at most, then ends.
    private func finish(_ since: Date) {
        guard !over else { return }
        if rtcGetBufferedAmount(control) <= 0 || Date().timeIntervalSince(since) > 2 { return fail("local connection closed") }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.finish(since) }
    }
}

// Connecting through the backend's relay, as in its PROTOCOL.md under "Joining the relay". The relay forwards bytes
// that it cannot read. The TLS connection between the two Macs, and its key check, are the same as for a direct one.
import Foundation
import Network

/// Reads 192.168.1.20 or 192.168.1.20:5000. A colon or comma typed for a dot is understood when the result is a whole IPv4 address.
func parseAddress(_ text: String, defaultPort: UInt16) -> NWEndpoint? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    func host(_ name: String) -> NWEndpoint.Host? {
        let dotted = name.map { $0 == ":" || $0 == "," ? "." : String($0) }.joined()
        if dotted.split(separator: ".", omittingEmptySubsequences: false).count == 4, let ip = IPv4Address(dotted) { return .ipv4(ip) }
        guard name.contains(where: \.isLetter), name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        return .name(name, nil)
    }
    if let colon = t.lastIndex(of: ":"), let n = UInt16(t[t.index(after: colon)...]), n > 0, let h = host(String(t[..<colon])) { return .hostPort(host: h, port: NWEndpoint.Port(rawValue: n)!) }
    return host(t).map { .hostPort(host: $0, port: NWEndpoint.Port(rawValue: defaultPort)!) }
}

enum Route: String { case direct = "Direct", udp = "Direct UDP", relay = "Relay" }

/// Why a connection through the relay failed, for the user. The code is what the relay, the service or the other Mac said.
func relayReason(_ code: String) -> String {
    let text: String
    switch code {
    case "bad_ticket": text = "The relay did not accept the ticket. The server and the relay may not be set up for each other"
    case "expired": text = "The relay said the ticket was too old. Check the clocks of the server and the relay"
    case "used": text = "The relay said the ticket was already used"
    case "peer_timeout": text = "The other Mac did not join the relay in time"
    case "busy": text = "The relay or the server is full"
    case "limit": text = "Your account has reached this server's limit for the relay. Try again later. Direct connections have no limit"
    case "offline": text = "The other Mac is not connected to the server"
    case "not_found": text = "The server does not know that Mac, or your account may not use it"
    case "no_relay": text = "The server has no relay set up"
    case "relay_unreachable": text = "The relay cannot be reached"
    case "relay_closed": text = "The relay closed the connection without a reason"
    case "not_sharing": text = "The other Mac is online but not sharing"
    case "not_trusted": text = "The other Mac does not allow this one to control it"
    case "no_server": text = "This Mac is not connected to the server"
    default: text = "The relay connection failed"
    }
    return "\(text) (\(code.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }.prefix(32)))."
}

/// One side's place at the relay, from a `connect` reply or a `session.offer`.
struct RelaySeat {
    let session: String, peer: String, purpose: String
    /// Nil when the service has no relay.
    let relay: (endpoint: NWEndpoint, tls: Bool, ticket: Data)?

    init?(_ m: [String: Any], role: String) {
        guard let s = m["session"] as? String, let p = m["peer"] as? String, m["role"] as? String == role else { return nil }
        session = s; peer = p; purpose = m["purpose"] as? String ?? ""
        if let r = m["relay"] as? [String: Any] {
            guard let a = r["address"] as? String, let e = parseAddress(a, defaultPort: 443), let t = r["ticket"] as? String, let tls = r["tls"] as? Bool else { return nil }
            relay = (e, tls, Data(t.utf8))
        } else { relay = nil }
    }
}

/// Joins the relay and copies bytes between it and a connection on this Mac. Runs on its own queue.
final class RelayBridge {
    private let queue = DispatchQueue(label: "com.nubosoftware.dock.relay", qos: .userInteractive)
    private let ticket: Data, remote: NWConnection
    private var local: NWConnection?, listener: NWListener?
    private var joined = false, over = false, finished = 0
    /// Called once, with a code for `relayReason`, or nil when it ended normally after joining.
    var onEnd: (String?) -> Void = { _ in }

    init(_ r: (endpoint: NWEndpoint, tls: Bool, ticket: Data)) {
        ticket = r.ticket
        var tls: NWProtocolTLS.Options?
        if r.tls {
            // An ordinary certificate for the relay's name, checked by macOS.
            tls = .init()
            sec_protocol_options_set_min_tls_protocol_version(tls!.securityProtocolOptions, .TLSv13)
        }
        remote = NWConnection(to: r.endpoint, using: Self.parameters(tls))
    }

    private static func parameters(_ tls: NWProtocolTLS.Options?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.connectionTimeout = 8
        let p = NWParameters(tls: tls, tcp: tcp)
        p.serviceClass = .interactiveVideo
        return p
    }

    /// The host's side. `opening` gets the port the local connection comes from, before any byte passes.
    func join(listenerPort: UInt16, opening: @escaping (UInt16) -> Void) {
        join { [self] in
            let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: listenerPort)!, using: Self.parameters(nil))
            local = c
            c.stateUpdateHandler = { [weak self, weak c] s in
                guard let self, let c else { return }
                switch s {
                case .ready:
                    if case .hostPort(_, let p)? = c.currentPath?.localEndpoint { opening(p.rawValue) }
                    self.splice(c)
                case .failed, .waiting: self.end(nil)
                default: break
                }
            }
            c.start(queue: queue)
        }
    }

    /// The viewer's side. `ready` gets a local address that leads to the host. It takes one connection.
    func join(ready: @escaping (NWEndpoint) -> Void) {
        join { [self] in
            let p = Self.parameters(nil)
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            guard let l = try? NWListener(using: p) else { return end("local") }
            listener = l
            l.newConnectionHandler = { [weak self] c in
                guard let self, self.local == nil, !self.over else { return c.cancel() }
                self.local = c
                self.listener?.cancel(); self.listener = nil
                c.stateUpdateHandler = { [weak self, weak c] s in
                    if case .ready = s, let c { self?.splice(c) }
                    if case .failed = s { self?.end(nil) }
                }
                c.start(queue: self.queue)
            }
            l.stateUpdateHandler = { [weak l] s in if case .ready = s, let port = l?.port { ready(.hostPort(host: "127.0.0.1", port: port)) } }
            l.start(queue: queue)
        }
    }

    func cancel() { queue.async { self.end(nil) } }

    private func end(_ why: String?) {
        if over { return }
        over = true
        listener?.cancel(); listener = nil
        remote.cancel(); local?.cancel()
        onEnd(why)
        onEnd = { _ in }
    }

    private func join(then: @escaping () -> Void) {
        var head = Data(count: 6)
        guard head.withUnsafeMutableBytes({ rd_put_join(UInt64(ticket.count), $0.bindMemory(to: UInt8.self).baseAddress, 6) }) == 1 else { return queue.async { self.end("bad_ticket") } }
        remote.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                self.remote.send(content: head + self.ticket, completion: .contentProcessed { _ in })
                // Exactly one byte: what follows it already belongs to the other Mac.
                self.remote.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] d, _, _, _ in
                    guard let self, !self.over else { return }
                    guard let b = d?.first else { return self.end("relay_closed") }
                    guard b == 0 else { return self.end([1: "bad_ticket", 2: "expired", 3: "used", 4: "peer_timeout", 5: "busy", 6: "limit"][b] ?? "relay_\(b)") }
                    self.joined = true
                    then()
                }
            case .failed, .waiting: self.end(self.joined ? nil : "relay_unreachable")
            default: break
            }
        }
        remote.start(queue: queue)
        // Connecting takes 8 seconds at most, and the relay waits 10 for the other side.
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in if let self, !self.joined { self.end("relay_closed") } }
    }

    private func splice(_ c: NWConnection) { copy(remote, c); copy(c, remote) }

    /// Reads the next piece only when the last one was taken, so that a slow side holds the other back and nothing piles up here.
    private func copy(_ a: NWConnection, _ b: NWConnection) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] d, _, done, e in
            guard let self, !self.over else { return }
            if let d, !d.isEmpty {
                b.send(content: d, completion: .contentProcessed { [weak self] e2 in
                    guard let self else { return }
                    if e2 != nil { self.end(nil) } else if done || e != nil { self.half(b) } else { self.copy(a, b) }
                })
            } else if done || e != nil { self.half(b) } else { self.copy(a, b) }
        }
    }

    /// One side is finished. Lets the other receive what is on its way.
    private func half(_ b: NWConnection) {
        finished += 1
        b.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        if finished == 2 { return end(nil) }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.end(nil) }
    }
}

/// Answers `session.offer` on the Mac that shares, through the relay and, when the viewer offers it, over UDP. On the main thread.
final class RelayHost {
    private let trust: Trust
    /// The running host, or nil when this Mac is not sharing.
    var host: () -> Host? = { nil }
    private var bridges: [ObjectIdentifier: RelayBridge] = [:]
    /// UDP paths by session, from the offer until they end.
    private var paths: [String: RTCPath] = [:]
    /// Sessions whose UDP path opened. The relay join of such a session ends with the relay's timeout, which is no error.
    private var udpSessions: Set<String> = []
    /// Refusals held back because the session's UDP path may still open. Sent only if it fails or never opens.
    private var heldRejects: [String: () -> Void] = [:]
    /// Only for tests: skips the early answer, so that the key check alone has to refuse.
    var answersEarly = true
    /// Only for tests: a host without UDP never answers the viewer's offer, as an older version of the app does.
    static var udpEnabled = true
    /// Only for tests.
    var udpPaths: [RTCPath] { Array(paths.values) }
    /// Only for tests: joining the relay fails at once with this code.
    static var testRelayError: String?
    /// A viewer that does not race UDP, such as one that always uses the relay, never sends an offer.
    static let udpWaitSeconds = 10.0

    init(trust: Trust) { self.trust = trust }

    func offer(_ m: [String: Any], account: Account) {
        guard let seat = RelaySeat(m, role: "host") else { return }
        func reject(_ why: String) { account.request("session.reject", ["session": seat.session, "error": why]) { _ in } }
        // Older versions of the app paired with a code this way.
        guard seat.purpose == "control" else { return reject("not_pairing") }
        guard let host = host(), host.listeningPort != 0 else { return reject("not_sharing") }
        // Only to tell the viewer why. What the service says about the viewer proves nothing: the TLS key check decides.
        if answersEarly && !trust.viewers.contains(where: { $0.id == seat.peer }) { return reject("not_trusted") }
        let port = host.listeningPort
        guard open(seat, port, reject, opens: { host.relayOpens($0) }, ended: { host.relayEnded($0) }) else { return }
        // Without STUN servers the service offers no UDP path, and the viewer sends no offer.
        if Self.udpEnabled, let stun = m["stun"] as? [String], !stun.isEmpty {
            answer(seat.session, stun, port, account, opens: { host.relayOpens($0, as: .udp, path: $1) }, ended: { host.relayEnded($0) })
        }
    }

    /// `session.signal` from the service. Signals for sessions without a UDP path here are ignored.
    func signal(_ m: [String: Any]) {
        guard let s = m["session"] as? String, let p = paths[s], let d = m["data"] as? [String: Any] else { return }
        p.signal(d)
    }

    /// Whether the relay part started. Otherwise the viewer was told why.
    private func open(_ seat: RelaySeat, _ port: UInt16, _ reject: @escaping (String) -> Void, opens: @escaping (UInt16) -> Void, ended: @escaping (UInt16) -> Void) -> Bool {
        guard let relay = seat.relay else { reject("no_relay"); return false }
        guard bridges.count < 8 else { reject("busy"); return false }
        let b = RelayBridge(relay), id = ObjectIdentifier(b), session = seat.session
        var from: UInt16 = 0
        bridges[id] = b
        b.onEnd = { [weak self] why in
            DispatchQueue.main.async {
                guard let self else { return }
                self.bridges[id] = nil
                if from != 0 { ended(from) }
                let udp = self.udpSessions.remove(session) != nil
                guard let why, why != "peer_timeout", !udp else { return }
                // A UDP path that is still trying may yet connect. The viewer would otherwise wait for nothing.
                if self.paths[session] != nil { self.heldRejects[session] = { reject(why) } } else { reject(why) }
            }
        }
        if let code = Self.testRelayError {
            DispatchQueue.main.async { b.onEnd(code) }
            return true
        }
        b.join(listenerPort: port) { p in from = p; opens(p) }
        return true
    }

    /// Answers the viewer's offer for `session`, and once the path is open, connects it to the listener as the relay does.
    private func answer(_ session: String, _ stun: [String], _ port: UInt16, _ account: Account, opens: @escaping (UInt16, RTCPath?) -> Void, ended: @escaping (UInt16) -> Void) {
        guard paths[session] == nil, paths.count < 8 else { return }
        let p = RTCPath(role: .host, stun: stun, queue: .main)
        var from: UInt16 = 0, opened = false
        paths[session] = p
        p.onSignal = { [weak account] d in account?.request("session.signal", ["session": session, "data": d]) { _ in } }
        p.onOpen = { [weak self, weak p] in
            guard let self, let p, self.paths[session] === p else { return }
            opened = true
            self.udpSessions.insert(session)
            self.heldRejects[session] = nil
            p.bridgeControl(listenerPort: port) { [weak p] f in from = f; opens(f, p) }
        }
        p.onFailed = { [weak self, weak p] _ in
            guard let self, let p, self.paths[session] === p else { return }
            self.paths[session] = nil
            self.udpSessions.remove(session)
            if from != 0 { ended(from) }
            self.heldRejects.removeValue(forKey: session)?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.udpWaitSeconds) { [weak self, weak p] in
            guard let self, let p, self.paths[session] === p, !opened else { return }
            self.paths[session] = nil
            p.close()
            self.heldRejects.removeValue(forKey: session)?()
        }
    }

    /// Together with the host, whose goodbye leaves through these: they stay open a moment longer than it takes.
    func stop() {
        let open = Array(bridges.values), all = Array(paths.values)
        paths = [:]; heldRejects = [:]
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            open.forEach { $0.cancel() }
            all.forEach { $0.close() }
        }
    }
}

/// Opens a connection to another Mac. Direct TCP to an address on this network and a UDP path through WebRTC race;
/// the relay is joined only when neither has connected within a head start. On the main thread.
final class Connector {
    private let device: Device, trust: Trust, account: Account?
    /// Asked before each try, because the address can change.
    private let direct: () -> NWEndpoint?, alwaysRelay: Bool
    /// Once a session has worked, a lost connection is made again until the user or the other Mac ends it.
    private var worked = false, retry = rd_Retry(), again: DispatchWorkItem?, attempt = 0
    /// The connected viewer, and those of the current try that are still connecting, by route.
    private var viewer: Viewer?, trying: [Route: Viewer] = [:]
    private var rtc: RTCPath?, bridge: RelayBridge?, session: String?
    /// Where the open UDP path leads, until the viewer connects through it. Held back while direct TCP still tries.
    private var udpAt: NWEndpoint?
    /// The seat from `connect`, until the relay is joined. `asked`: `connect` was sent in this try. `waited`: the head start is over.
    private var seat: RelaySeat?, asked = false, waited = false
    /// Why the direct try failed, and why the relay cannot be used, kept until nothing direct is left.
    private var directWhy: String?, relayWhy: String?, over = false
    private(set) var route: Route?
    /// The other Mac answered that it does not allow this one.
    private(set) var notAllowed = false
    /// Gets each viewer before it connects, so that nothing is missed. Racing paths each get one.
    var prepare: (Viewer) -> Void = { _ in }
    var onStatus: (String) -> Void = { _ in }
    var onConnected: (Viewer, Route) -> Void = { _, _ in }
    /// The connection was lost and is being made again.
    var onLost: (String) -> Void = { _ in }
    /// Called once, also when it never connected.
    var onEnd: (String) -> Void = { _ in }
    /// Long enough for bad Wi-Fi, short enough to wait for when the other Mac is elsewhere.
    static let directSeconds = 3.0
    /// UDP's head start over the relay. An older host never answers the offer, and costs this much.
    static let udpSeconds: Double = 3.0
    /// How long an open UDP path waits for a direct TCP try that is still going. Both handshakes at once would give
    /// the host two sessions from this Mac, and it keeps the newer one.
    static let udpGraceSeconds = 1.0

    init(to d: Device, direct: @escaping () -> NWEndpoint?, trust: Trust, account: Account?, alwaysRelay: Bool) {
        device = d; self.direct = direct; self.trust = trust; self.account = account; self.alwaysRelay = alwaysRelay
        rd_retry_start(&retry)
    }

    func start() {
        if over { return }
        attempt += 1
        if alwaysRelay { return ask(udp: false) }
        let d = direct(), online = account?.state == .online
        guard d != nil || online else { return relayFailed("no_server") }
        onStatus("Connecting to \(device.name)…")
        if let d { view(d, .direct) }
        guard online else { return }
        ask(udp: true)
        let mine = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + max(Self.directSeconds, Self.udpSeconds)) { [weak self] in
            guard let self, self.attempt == mine, self.route == nil, !self.over else { return }
            self.waited = true
            if let v = self.trying.removeValue(forKey: .direct) {
                self.directWhy = "It did not answer directly."
                v.close()
            }
            self.dropUDP()
            self.next()
        }
    }

    func cancel() { end("") }

    /// `session.rejected` from the service.
    func rejected(_ m: [String: Any]) {
        guard route == nil, let s = session, m["session"] as? String == s else { return }
        // The host answers no UDP offer of a session it refused.
        relayWhy = m["error"] as? String ?? "rejected"
        seat = nil
        dropUDP()
        next()
    }

    /// `session.signal` from the service. Signals for another session are ignored.
    func signal(_ m: [String: Any]) {
        guard let p = rtc, let s = session, m["session"] as? String == s, let d = m["data"] as? [String: Any] else { return }
        p.signal(d)
    }

    private func end(_ why: String) {
        if over { return }
        over = true
        again?.cancel()
        letGo()
        onEnd(why)
    }

    private func letGo() {
        let vs = [viewer].compactMap { $0 } + trying.values, p = rtc, b = bridge
        viewer = nil; trying = [:]; rtc = nil; bridge = nil; seat = nil; session = nil; route = nil
        directWhy = nil; relayWhy = nil; asked = false; waited = false; udpAt = nil
        let left = DispatchGroup()
        for v in vs { left.enter(); v.close { left.leave() } }
        // The last message may still be on its way through these.
        left.notify(queue: .main) { p?.close(); b?.cancel() }
    }

    /// Ends, or tries again if there was a session before.
    private func failed(_ why: String, final: Bool) {
        if over { return }
        guard worked, !final else { return end(why) }
        letGo()
        onLost(why)
        // Never more than ten seconds, because somebody is waiting in front of the window.
        let ms = min(10_000, Int(rd_retry_closed(&retry, 0, nowUs(), UInt32.random(in: 0...UInt32.max))))
        let w = DispatchWorkItem { [weak self] in self?.start() }
        again?.cancel(); again = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: w)
    }

    private func view(_ e: NWEndpoint, _ r: Route) {
        let v = Viewer()
        trying[r] = v
        prepare(v)
        v.onConnected = { [weak self] in DispatchQueue.main.async {
            guard let self, self.trying[r] === v, self.route == nil, !self.over else { return }
            self.won(v, r)
        } }
        v.onClosed = { [weak self] why in DispatchQueue.main.async {
            guard let self, !self.over else { return }
            if self.viewer === v { return self.failed(why, final: !v.mayReturn) }
            guard self.trying[r] === v else { return }
            self.trying[r] = nil
            // A direct try that fails leaves the others, and the relay after them.
            guard r != .relay, self.asked else { return self.failed(why, final: !v.mayReturn) }
            if r == .direct { self.directWhy = why; self.viaUDP() } else { self.dropUDP() }
            if why == Viewer.checkFailed { self.onStatus("\(why) Connecting through the relay…") }
            self.next()
        } }
        v.connect(to: e, identity: trust.identity, hostKey: device.key, path: r == .udp ? rtc : nil)
    }

    /// The first to connect. The others are closed, and the relay is not joined.
    private func won(_ v: Viewer, _ r: Route) {
        trying[r] = nil
        let losers = trying.values
        trying = [:]
        losers.forEach { $0.close() }
        if r != .udp { dropUDP() }
        seat = nil
        viewer = v
        route = r
        worked = true
        rd_retry_ready(&retry, nowUs())
        onConnected(v, r)
    }

    private func dropUDP() {
        let p = rtc
        rtc = nil; udpAt = nil
        p?.close()
        trying.removeValue(forKey: .udp)?.close()
    }

    /// After a direct try ended before connecting: once nothing direct is left, joins the relay, or tells why it cannot.
    private func next() {
        guard !over, route == nil, trying[.direct] == nil, trying[.udp] == nil, rtc == nil else { return }
        if let why = relayWhy { return relayFailed(why) }
        // Otherwise `connect` has not answered yet, and its answer comes here again.
        guard bridge == nil, let s = seat else { return }
        seat = nil
        join(s)
    }

    private func relayFailed(_ code: String) {
        notAllowed = code == "not_trusted"
        failed(directWhy == nil ? relayReason(code) : "No direct connection, and the relay failed: \(relayReason(code))", final: code == "not_trusted" || code == "not_found")
    }

    /// Sends `connect`. With `udp`, also offers a UDP path and holds the seat back for `next`.
    private func ask(udp: Bool) {
        if over { return }
        guard let account, account.state == .online else { return relayFailed("no_server") }
        if !udp { onStatus("Connecting to \(device.name) through the relay…") }
        asked = true
        let mine = attempt
        account.call("connect", ["host": device.id, "purpose": "control"]) { [weak self] r in
            guard let self, !self.over, self.attempt == mine, self.route == nil else { return }
            switch r {
            case .failure(let e): self.relayWhy = e.code
            case .success(let m):
                guard let seat = RelaySeat(m, role: "viewer"), seat.peer == self.device.id, seat.purpose == "control" else { self.relayWhy = "bad_reply"; break }
                self.session = seat.session
                guard seat.relay != nil else { self.relayWhy = "no_relay"; break }
                self.seat = seat
                // No STUN servers means no UDP path: the relay is joined as soon as nothing direct is left.
                if udp, !self.waited, let stun = m["stun"] as? [String], !stun.isEmpty { self.offer(seat.session, stun) }
            }
            self.next()
        }
    }

    /// The viewer's side of the UDP path. Once it is open, the viewer connects through it like through the relay.
    private func offer(_ session: String, _ stun: [String]) {
        let p = RTCPath(role: .viewer, stun: stun, queue: .main)
        rtc = p
        // A refusal, such as `not_found` for a session that ended, leaves the head start to decide.
        p.onSignal = { [weak self] d in self?.account?.request("session.signal", ["session": session, "data": d]) { _ in } }
        p.onFailed = { [weak self, weak p] _ in
            guard let self, let p, self.rtc === p else { return }
            self.rtc = nil
            // After a UDP win, the viewer's own connection ends too, and reconnects.
            self.trying.removeValue(forKey: .udp)?.close()
            self.next()
        }
        p.onOpen = { [weak self, weak p] in
            guard let self, let p, self.rtc === p, self.route == nil else { return }
            p.bridgeControl { [weak self, weak p] local in
                guard let self, let p, self.rtc === p, self.route == nil, !self.over else { return }
                self.udpAt = local
                guard self.trying[.direct] != nil else { return self.viaUDP() }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.udpGraceSeconds) { [weak self, weak p] in
                    if let self, let p, self.rtc === p { self.viaUDP() }
                }
            }
        }
    }

    /// Connects through the open UDP path, once.
    private func viaUDP() {
        guard let e = udpAt, rtc != nil, route == nil, !over, trying[.udp] == nil else { return }
        udpAt = nil
        view(e, .udp)
    }

    private func join(_ s: RelaySeat) {
        guard let relay = s.relay else { return relayFailed("no_relay") }
        onStatus("Connecting to \(device.name) through the relay…")
        let b = RelayBridge(relay)
        bridge = b
        b.onEnd = { [weak self] why in DispatchQueue.main.async { if let self, let why, self.bridge === b { self.relayFailed(why) } } }
        b.join { [weak self] local in DispatchQueue.main.async { if let self, !self.over, self.bridge === b { self.view(local, .relay) } } }
    }
}

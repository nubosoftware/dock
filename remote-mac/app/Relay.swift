// Connecting through the backend's relay, as in its PROTOCOL.md under "Joining the relay". The relay forwards bytes
// that it cannot read. The TLS connection between the two Macs, and its key check, are the same as for a direct one.
import Foundation
import Network
import os

/// Reads 192.168.1.20, 192.168.1.20:5000 or a name, as core/address.blood says.
func parseAddress(_ text: String, defaultPort: UInt16) -> NWEndpoint? {
    let t = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    var a = rd_Address()
    guard rd_address(t, t.count, &a) == 1 else { return nil }
    let port = NWEndpoint.Port(rawValue: a.port == 0 ? defaultPort : UInt16(a.port))!
    if a.kind == 1 { return IPv4Address(withUnsafeBytes(of: a.ip.bigEndian) { Data($0) }).map { .hostPort(host: .ipv4($0), port: port) } }
    return .hostPort(host: .name(String(decoding: t[Int(a.start)..<Int(a.start + a.len)], as: UTF8.self), nil), port: port)
}

enum Route: String, CaseIterable {
    case direct = "Direct", udp = "Direct UDP", relay = "Relay"
    /// As core/race.blood numbers them, from 1.
    var number: UInt32 { UInt32(Self.allCases.firstIndex(of: self)!) + 1 }
    init?(_ n: UInt32) { guard n > 0, n <= Self.allCases.count else { return nil }; self = Self.allCases[Int(n) - 1] }
}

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
    /// What is open for one session. `answer` decides when the viewer is told that it will not work.
    private struct Session { var answer = rd_Answer(), bridge: RelayBridge?, path: RTCPath?, why: String?; let reject: (String) -> Void }
    private var sessions: [String: Session] = [:]
    /// Only for tests: skips the early answer, so that the key check alone has to refuse.
    var answersEarly = true
    /// Only for tests: a host without UDP never answers the viewer's offer, as an older version of the app does.
    static var udpEnabled = true
    /// Only for tests.
    var udpPaths: [RTCPath] { sessions.values.compactMap(\.path) }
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
        guard let relay = seat.relay else { return reject("no_relay") }
        guard sessions[seat.session] == nil else { return }
        guard sessions.values.filter({ $0.answer.relay != 0 }).count < 8 else { return reject("busy") }
        let port = host.listeningPort
        join(seat.session, RelayBridge(relay), port, reject, opens: { host.relayOpens($0) }, ended: { host.relayEnded($0) })
        // Without STUN servers the service offers no UDP path, and the viewer sends no offer.
        if Self.udpEnabled, let stun = m["stun"] as? [String], !stun.isEmpty {
            answer(seat.session, stun, port, account, opens: { host.relayOpens($0, as: .udp, path: $1) }, ended: { host.relayEnded($0) })
        }
    }

    /// `session.signal` from the service. Signals for sessions without a UDP path here are ignored.
    func signal(_ m: [String: Any]) {
        guard let s = m["session"] as? String, let p = sessions[s]?.path, let d = m["data"] as? [String: Any] else { return }
        p.signal(d)
    }

    /// Something ended or opened. Tells the viewer why it will not work, if `event` says so.
    private func update(_ session: String, _ event: (inout Session) -> UInt32) {
        guard var s = sessions[session] else { return }
        let tell = event(&s) == 1
        sessions[session] = rd_answer_over(&s.answer) == 1 ? nil : s
        if tell, let why = s.why { s.reject(why) }
    }

    private func join(_ session: String, _ b: RelayBridge, _ port: UInt16, _ reject: @escaping (String) -> Void, opens: @escaping (UInt16) -> Void, ended: @escaping (UInt16) -> Void) {
        var s = Session(bridge: b, reject: reject), from: UInt16 = 0
        rd_answer_start(&s.answer)
        sessions[session] = s
        b.onEnd = { [weak self] why in
            DispatchQueue.main.async {
                if from != 0 { ended(from) }
                self?.update(session) { s in
                    s.bridge = nil; s.why = why
                    // A viewer that connected directly or over UDP never joins.
                    return rd_answer_relay_ended(&s.answer, why != nil && why != "peer_timeout" ? 1 : 0)
                }
            }
        }
        if let code = Self.testRelayError { return DispatchQueue.main.async { b.onEnd(code) } }
        b.join(listenerPort: port) { p in from = p; opens(p) }
    }

    /// Answers the viewer's offer for `session`, and once the path is open, connects it to the listener as the relay does.
    private func answer(_ session: String, _ stun: [String], _ port: UInt16, _ account: Account, opens: @escaping (UInt16, RTCPath?) -> Void, ended: @escaping (UInt16) -> Void) {
        guard udpPaths.count < 8 else { return }
        let p = RTCPath(role: .host, stun: stun, queue: .main)
        var from: UInt16 = 0
        update(session) { s in s.path = p; rd_answer_udp_started(&s.answer); return 0 }
        p.onSignal = { [weak account] d in account?.request("session.signal", ["session": session, "data": d]) { _ in } }
        p.onOpen = { [weak self, weak p] in
            guard let self, let p, self.sessions[session]?.path === p else { return }
            self.update(session) { s in rd_answer_udp_opened(&s.answer); return 0 }
            p.bridgeControl(listenerPort: port) { [weak p] f in from = f; opens(f, p) }
        }
        p.onFailed = { [weak self, weak p] _ in
            guard let self, let p, self.sessions[session]?.path === p else { return }
            if from != 0 { ended(from) }
            self.udpOver(session)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.udpWaitSeconds) { [weak self, weak p] in
            guard let self, let p, let s = self.sessions[session], s.path === p, s.answer.udp == 1 else { return }
            p.close()
            self.udpOver(session)
        }
    }

    private func udpOver(_ session: String) { update(session) { s in s.path = nil; return rd_answer_udp_ended(&s.answer) } }

    /// Together with the host, whose goodbye leaves through these: they stay open a moment longer than it takes.
    func stop() {
        let all = sessions.values
        sessions = [:]
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { all.forEach { $0.bridge?.cancel(); $0.path?.close() } }
    }
}

/// Opens a connection to another Mac. core/race.blood decides which paths are tried, and when; this does its steps, and
/// keeps what it opened. On the main thread.
final class Connector {
    private let device: Device, trust: Trust, account: Account?
    /// Asked before each try, because the address can change.
    private let direct: () -> NWEndpoint?, alwaysRelay: Bool
    private var race = rd_Race(), timer: DispatchWorkItem?
    /// The viewer of the session, or those that are still connecting. Racing paths each get one.
    private var viewers: [Route: Viewer] = [:]
    /// The viewer on the relay, while the session moves from it to UDP.
    private var parked: Viewer?
    /// Where each path leads: the address on this network, or one on this Mac that goes through the UDP path or the relay.
    private var at: [Route: NWEndpoint] = [:]
    private var rtc: RTCPath?, bridge: RelayBridge?
    /// What `connect` gave.
    private var session: String?, seat: RelaySeat?, stun: [String] = []
    /// Why a viewer closed last, why the direct one did, and the code for why the relay cannot be used.
    private var viewerWhy = "", directWhy: String?, relayWhy: String?
    /// The other Mac answered that it does not allow this one.
    private(set) var notAllowed = false
    /// How long each path took, for finding out why a slower one was used. Without names and addresses.
    private static let log = Logger(subsystem: "com.nubosoftware.dock", category: "connect")
    private var began = nowUs()
    private func note(_ what: String) { Self.log.notice("try \(self.race.tries), \((nowUs() - self.began) / 1000) ms: \(what, privacy: .public)") }
    /// Gets each viewer before it connects, so that nothing is missed.
    var prepare: (Viewer) -> Void = { _ in }
    var onStatus: (String) -> Void = { _ in }
    /// Called again, without `onLost` before, when the session moved from the relay to UDP.
    var onConnected: (Viewer, Route) -> Void = { _, _ in }
    /// The connection was lost and is being made again.
    var onLost: (String) -> Void = { _ in }
    /// Called once, also when it never connected.
    var onEnd: (String) -> Void = { _ in }

    init(to d: Device, direct: @escaping () -> NWEndpoint?, trust: Trust, account: Account?, alwaysRelay: Bool) {
        device = d; self.direct = direct; self.trust = trust; self.account = account; self.alwaysRelay = alwaysRelay
        rd_race_start(alwaysRelay ? 1 : 0, &race)
    }

    func start() {
        began = nowUs()
        at[.direct] = alwaysRelay ? nil : direct()
        if at[.direct] != nil || !alwaysRelay && online { onStatus("Connecting to \(device.name)…") }
        rd_race_begin(&race, at[.direct] != nil ? 1 : 0, online ? 1 : 0, nowUs(), UInt32.random(in: 0...UInt32.max))
        run()
    }

    func cancel() { rd_race_cancel(&race); run() }

    private var online: Bool { account?.state == .online }
    /// The route of the session, if there is one.
    var route: Route? { Route(race.route) }

    /// `session.rejected` from the service.
    func rejected(_ m: [String: Any]) {
        guard route == nil, let s = session, m["session"] as? String == s else { return }
        refused(m["error"] as? String ?? "rejected")
    }

    /// `session.signal` from the service. Signals for another session are ignored.
    func signal(_ m: [String: Any]) {
        guard let p = rtc, let s = session, m["session"] as? String == s, let d = m["data"] as? [String: Any] else { return }
        p.signal(d)
    }

    /// After each event: does what was decided, and comes back when the time matters. A step may cause the next event, whose
    /// steps then follow. If the window is closed in one of the callbacks, the steps that are left are dropped.
    private func run() {
        var s = rd_Step()
        while rd_race_next(&race, &s) == 1 { act(Int(s.what), s.id) }
        // Without a login over UDP any more, the session did not move.
        if let p = parked, race.trying >> Route.udp.number & 1 == 0 { parked = nil; p.stays() }
        timer?.cancel(); timer = nil
        let due = rd_race_due(&race), now = nowUs()
        guard due > 0 else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            rd_race_tick(&self.race, nowUs())
            self.run()
        }
        timer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .microseconds(due > now ? Int(due - now) : 0), execute: w)
    }

    private func act(_ what: Int, _ id: UInt32) {
        let route = Route(id)
        switch what {
        case RACE_BEGIN: start()
        case RACE_VIEW: if let route, let e = at[route] { view(e, route) }
        case RACE_CONNECT: ask(udp: id == 1)
        case RACE_OFFER: if let session { offer(session, stun) }
        case RACE_JOIN: if let relay = seat?.relay { join(relay) }
        case RACE_CLOSE:
            if route == .direct { directWhy = "It did not answer directly." }
            // The user goes on over another route, so black screens and a virtual one stay.
            if let route { note("\(route.rawValue) is closed"); viewers.removeValue(forKey: route)?.close(leaves: false) }
        case RACE_DROP_UDP:
            let p = rtc
            rtc = nil
            p?.close()
            if p != nil { note("the UDP path is closed") }
        case RACE_DROP_RELAY:
            let b = bridge
            bridge = nil
            b?.cancel()
        case RACE_ASK:
            guard let v = viewers[.relay] else { return }
            v.park { [weak self] yes in
                guard yes else { return }
                DispatchQueue.main.async {
                    guard let self, self.viewers[.relay] === v else { return v.stays() }
                    self.parked = v
                    rd_race_may_move(&self.race, nowUs())
                    self.run()
                }
            }
        case RACE_WON:
            guard let route, let v = viewers[route] else { return }
            note("\(route.rawValue) has the session")
            let old = parked
            parked = nil
            onConnected(v, route)
            old?.moves(to: v)
        case RACE_LOST:
            let why = reason(Int(id))
            note("the session is lost")
            letGo()
            onLost(why)
        default:
            let why = reason(Int(id))
            letGo()
            onEnd(why)
        }
    }

    private func reason(_ why: Int) -> String {
        if why == WHY_USER { return "" }
        if why == WHY_VIEWER { return viewerWhy }
        let code = relayWhy ?? "no_server"
        notAllowed = code == "not_trusted"
        return directWhy == nil ? relayReason(code) : "No direct connection, and the relay failed: \(relayReason(code))"
    }

    private func letGo() {
        let vs = viewers.values, p = rtc, b = bridge
        viewers = [:]; at = [:]; rtc = nil; bridge = nil; seat = nil; session = nil; stun = []
        directWhy = nil; relayWhy = nil
        let left = DispatchGroup()
        for v in vs { left.enter(); v.close { left.leave() } }
        // The last message may still be on its way through these.
        left.notify(queue: .main) { p?.close(); b?.cancel() }
    }

    private func view(_ e: NWEndpoint, _ r: Route) {
        let v = Viewer()
        note("\(r.rawValue) logs in")
        viewers[r] = v
        prepare(v)
        guard viewers[r] === v else { return }
        v.onConnected = { [weak self] in DispatchQueue.main.async {
            guard let self, self.viewers[r] === v else { return }
            rd_race_connected(&self.race, r.number, nowUs())
            self.run()
        } }
        v.onClosed = { [weak self] why in DispatchQueue.main.async {
            guard let self, self.viewers[r] === v else { return }
            self.viewers[r] = nil
            self.viewerWhy = why
            self.note("\(r.rawValue) ended")
            if r == .direct { self.directWhy = why }
            if why == Viewer.checkFailed && self.route == nil { self.onStatus("\(why) Connecting through the relay…") }
            rd_race_closed(&self.race, r.number, v.mayReturn ? 1 : 0, nowUs())
            self.run()
        } }
        v.connect(to: e, identity: trust.identity, hostKey: device.key, path: r == .udp ? rtc : nil)
    }

    /// The service, the relay or the other Mac said no.
    private func refused(_ code: String, joining: Bool = false) {
        relayWhy = code
        note(joining ? "the relay failed" : "refused")
        let final: UInt32 = code == "not_trusted" || code == "not_found" ? 1 : 0
        if joining { rd_race_relay_failed(&race, final, nowUs()) } else { rd_race_refused(&race, final, nowUs()) }
        run()
    }

    /// Sends `connect`. With `udp`, its answer may lead to a UDP path.
    private func ask(udp: Bool) {
        if !udp { onStatus("Connecting to \(device.name) through the relay…") }
        let mine = race.tries
        account?.call("connect", ["host": device.id, "purpose": "control"]) { [weak self] r in
            guard let self, self.race.tries == mine, self.race.asked == 1, self.route == nil else { return }
            switch r {
            case .failure(let e): self.refused(e.code)
            case .success(let m):
                guard let seat = RelaySeat(m, role: "viewer"), seat.peer == self.device.id, seat.purpose == "control" else { return self.refused("bad_reply") }
                self.session = seat.session
                guard seat.relay != nil else { return self.refused("no_relay") }
                self.seat = seat
                self.note("the server answered")
                // No STUN servers means no UDP path: the relay is joined as soon as nothing direct is left.
                self.stun = m["stun"] as? [String] ?? []
                rd_race_seat(&self.race, self.stun.isEmpty ? 0 : 1, nowUs())
                self.run()
            }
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
            self.note("the UDP path failed")
            rd_race_udp_failed(&self.race, nowUs())
            self.run()
        }
        p.onOpen = { [weak self, weak p] in
            guard let self, let p, self.rtc === p else { return }
            p.bridgeControl { [weak self, weak p] local in
                guard let self, let p, self.rtc === p else { return }
                self.at[.udp] = local
                self.note("the UDP path is open")
                rd_race_udp_open(&self.race, nowUs())
                self.run()
            }
        }
    }

    private func join(_ relay: (endpoint: NWEndpoint, tls: Bool, ticket: Data)) {
        onStatus("Connecting to \(device.name) through the relay…")
        guard seat != nil else { return }
        let b = RelayBridge(relay)
        bridge = b
        b.onEnd = { [weak self] why in DispatchQueue.main.async { if let self, let why, self.bridge === b { self.refused(why, joining: true) } } }
        b.join { [weak self] local in DispatchQueue.main.async {
            guard let self, self.bridge === b else { return }
            self.at[.relay] = local
            self.note("the relay is open")
            rd_race_relay_open(&self.race)
            self.run()
        } }
    }
}

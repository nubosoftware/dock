// Connecting through the backend's relay, as in its PROTOCOL.md under "Joining the relay". The relay forwards bytes
// that it cannot read. The TLS connection between the two Macs, and its key check, are the same as for a direct one.
import Foundation
import Network

enum Route: String { case direct = "Direct", relay = "Relay" }

/// Why a connection through the relay failed, for the user. The code is what the relay, the service or the other Mac said.
func relayReason(_ code: String) -> String {
    let text: String
    switch code {
    case "bad_ticket": text = "The relay did not accept the ticket. The server and the relay may not be set up for each other"
    case "expired": text = "The relay said the ticket was too old. Check the clocks of the server and the relay"
    case "used": text = "The relay said the ticket was already used"
    case "peer_timeout": text = "The other Mac did not join the relay in time"
    case "busy": text = "The relay or the server is full"
    case "offline": text = "The other Mac is not connected to the server"
    case "not_found": text = "The server does not know that Mac, or your account may not use it"
    case "no_relay": text = "The server has no relay set up"
    case "relay_unreachable": text = "The relay cannot be reached"
    case "relay_closed": text = "The relay closed the connection without a reason"
    case "not_sharing": text = "The other Mac is online but not sharing"
    case "not_trusted": text = "The other Mac does not trust this one. Pair again if you expected this"
    case "not_pairing": text = "The other Mac is not showing a pairing code"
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
    private let queue = DispatchQueue(label: "blood.remote.relay", qos: .userInteractive)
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
                    guard b == 0 else { return self.end([1: "bad_ticket", 2: "expired", 3: "used", 4: "peer_timeout", 5: "busy"][b] ?? "relay_\(b)") }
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

/// Answers `session.offer` on the Mac that shares. On the main thread.
final class RelayHost {
    private let trust: Trust
    /// The running host, or nil when this Mac is not sharing.
    var host: () -> Host? = { nil }
    /// The pairing code on screen, or nil.
    var pairing: () -> PairingHost? = { nil }
    private var bridges: [ObjectIdentifier: RelayBridge] = [:]
    /// Only for tests: skips the early answer, so that the key check alone has to refuse.
    var answersEarly = true

    init(trust: Trust) { self.trust = trust }

    func offer(_ m: [String: Any], account: Account) {
        guard let seat = RelaySeat(m, role: "host") else { return }
        func reject(_ why: String) { account.request("session.reject", ["session": seat.session, "error": why]) { _ in } }
        // A pairing session must never reach screen sharing. It only ever gets the port of the pairing code.
        if seat.purpose == "pair" {
            guard let p = pairing() else { return reject("not_pairing") }
            let port = p.listeningPort
            guard port != 0 else { return reject("not_pairing") }
            return open(seat, port, reject, opens: { _ in }, ended: { _ in })
        }
        guard seat.purpose == "control" else { return reject("bad_request") }
        guard let host = host(), host.listeningPort != 0 else { return reject("not_sharing") }
        // Only to tell the viewer why. What the service says about the viewer proves nothing: the TLS key check decides.
        if answersEarly && !trust.viewers.contains(where: { $0.id == seat.peer }) { return reject("not_trusted") }
        open(seat, host.listeningPort, reject, opens: { host.relayOpens($0) }, ended: { host.relayEnded($0) })
    }

    private func open(_ seat: RelaySeat, _ port: UInt16, _ reject: @escaping (String) -> Void, opens: @escaping (UInt16) -> Void, ended: @escaping (UInt16) -> Void) {
        guard let relay = seat.relay else { return reject("no_relay") }
        guard bridges.count < 8 else { return reject("busy") }
        let b = RelayBridge(relay), id = ObjectIdentifier(b)
        var from: UInt16 = 0
        bridges[id] = b
        b.onEnd = { [weak self] why in
            DispatchQueue.main.async {
                self?.bridges[id] = nil
                if from != 0 { ended(from) }
                // The viewer would otherwise wait for nothing.
                if let why, why != "peer_timeout" { reject(why) }
            }
        }
        b.join(listenerPort: port) { p in from = p; opens(p) }
    }

    func stop() { bridges.values.forEach { $0.cancel() } }
}

/// Opens a connection to a paired Mac: directly if that works, otherwise through the relay. On the main thread.
final class Connector {
    private let device: Device, trust: Trust, account: Account?
    /// Asked before each try, because the address can change.
    private let direct: () -> NWEndpoint?, alwaysRelay: Bool
    /// Once a session has worked, a lost connection is made again until the user or the other Mac ends it.
    private var worked = false, retry = rd_Retry(), again: DispatchWorkItem?, attempt = 0
    private var viewer: Viewer?, bridge: RelayBridge?, session: String?
    private var directWhy: String?, over = false
    private(set) var route: Route?
    /// Gets each viewer before it connects, so that nothing is missed.
    var prepare: (Viewer) -> Void = { _ in }
    var onStatus: (String) -> Void = { _ in }
    var onConnected: (Viewer, Route) -> Void = { _, _ in }
    /// The connection was lost and is being made again.
    var onLost: (String) -> Void = { _ in }
    /// Called once, also when it never connected.
    var onEnd: (String) -> Void = { _ in }
    /// Long enough for bad Wi-Fi, short enough to wait for when the other Mac is elsewhere.
    static let directSeconds = 3.0

    init(to d: Device, direct: @escaping () -> NWEndpoint?, trust: Trust, account: Account?, alwaysRelay: Bool) {
        device = d; self.direct = direct; self.trust = trust; self.account = account; self.alwaysRelay = alwaysRelay
        rd_retry_start(&retry)
    }

    func start() {
        if over { return }
        attempt += 1
        guard !alwaysRelay, let direct = direct() else { return askForRelay() }
        onStatus("Connecting to \(device.name)…")
        let v = view(direct, .direct)
        guard account?.state == .online else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.directSeconds) { [weak self] in
            guard let self, self.viewer === v, self.route == nil else { return }
            self.directWhy = "It did not answer directly."
            self.viewer = nil
            v.close()
            self.askForRelay()
        }
    }

    func cancel() { end("") }

    /// `session.rejected` from the service.
    func rejected(_ m: [String: Any]) {
        guard route == nil, let s = session, m["session"] as? String == s else { return }
        relayFailed(m["error"] as? String ?? "rejected")
    }

    private func end(_ why: String) {
        if over { return }
        over = true
        again?.cancel()
        letGo()
        onEnd(why)
    }

    private func letGo() {
        let v = viewer, b = bridge
        viewer = nil; bridge = nil; session = nil; route = nil; directWhy = nil
        v?.close(); b?.cancel()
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

    @discardableResult private func view(_ e: NWEndpoint, _ r: Route) -> Viewer {
        let v = Viewer()
        viewer = v
        prepare(v)
        v.onConnected = { [weak self] in DispatchQueue.main.async {
            guard let self, self.viewer === v, !self.over else { return }
            self.route = r
            self.worked = true
            rd_retry_ready(&self.retry, nowUs())
            self.onConnected(v, r)
        } }
        v.onClosed = { [weak self] why in DispatchQueue.main.async {
            guard let self, self.viewer === v, !self.over else { return }
            if self.route == nil && r == .direct && self.account?.state == .online {
                self.directWhy = why
                self.viewer = nil
                self.askForRelay()
            } else { self.failed(why, final: !v.mayReturn) }
        } }
        v.connect(to: e, identity: trust.identity, hostKey: device.key)
        return v
    }

    private func relayFailed(_ code: String) {
        failed(directWhy == nil ? relayReason(code) : "No direct connection, and the relay failed: \(relayReason(code))", final: code == "not_trusted" || code == "not_found")
    }

    private func askForRelay() {
        if over { return }
        guard let account, account.state == .online else { return relayFailed("no_server") }
        onStatus("Connecting to \(device.name) through the relay…")
        let mine = attempt
        account.call("connect", ["host": device.id, "purpose": "control"]) { [weak self] r in
            guard let self, !self.over, self.attempt == mine else { return }
            switch r {
            case .failure(let e): self.relayFailed(e.code)
            case .success(let m):
                guard let seat = RelaySeat(m, role: "viewer"), seat.peer == self.device.id, seat.purpose == "control" else { return self.relayFailed("bad_reply") }
                guard let relay = seat.relay else { return self.relayFailed("no_relay") }
                self.session = seat.session
                let b = RelayBridge(relay)
                self.bridge = b
                b.onEnd = { [weak self] why in DispatchQueue.main.async { if let self, let why, self.bridge === b { self.relayFailed(why) } } }
                b.join { [weak self] local in DispatchQueue.main.async { if let self, !self.over, self.bridge === b { self.view(local, .relay) } } }
            }
        }
    }
}

/// Pairs through the relay with a Mac of the same account that shows a code. The code protects this, as it does without the
/// relay: the relay and the service never see it. On the main thread.
final class RelayPairing {
    private let host: AccountDevice, code: String, trust: Trust, account: Account
    private var bridge: RelayBridge?, session: String?
    private var done: ((Result<Device, Error>) -> Void)?

    /// `done` is called once.
    init(with host: AccountDevice, code: String, trust: Trust, account: Account, done: @escaping (Result<Device, Error>) -> Void) {
        self.host = host; self.code = code; self.trust = trust; self.account = account; self.done = done
    }

    func start() {
        account.call("connect", ["host": host.id, "purpose": "pair"]) { [weak self] r in
            guard let self, self.done != nil else { return }
            switch r {
            case .failure(let e): self.end(.failure(Failure(relayReason(e.code))))
            case .success(let m):
                guard let seat = RelaySeat(m, role: "viewer"), seat.peer == self.host.id, seat.purpose == "pair" else { return self.fail("bad_reply") }
                guard let relay = seat.relay else { return self.fail("no_relay") }
                self.session = seat.session
                let b = RelayBridge(relay)
                self.bridge = b
                b.onEnd = { [weak self] why in DispatchQueue.main.async { if let why { self?.fail(why) } } }
                b.join { [weak self] local in DispatchQueue.main.async { self?.talk(local) } }
            }
        }
    }

    private func talk(_ local: NWEndpoint) {
        guard done != nil else { return }
        pair(with: local, code: code, trust: trust, expected: host.id) { r in DispatchQueue.main.async { self.end(r) } }
    }

    /// `session.rejected` from the service.
    func rejected(_ m: [String: Any]) {
        guard let s = session, m["session"] as? String == s else { return }
        fail(m["error"] as? String ?? "rejected")
    }

    private func fail(_ code: String) { end(.failure(Failure(relayReason(code)))) }
    private func end(_ r: Result<Device, Error>) {
        let f = done
        done = nil
        bridge?.cancel(); bridge = nil
        f?(r)
    }
}

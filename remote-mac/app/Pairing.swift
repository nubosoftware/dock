// Pairing: two Macs that know the same code exchange their keys. Afterwards the code is not needed.
import Foundation
import Network

let pairingType = "_bloodpair._tcp"
let sharingPort: UInt16 = 47100, pairingPort: UInt16 = 47101

/// Listens and hands over connections that passed the TLS check. Until then a connection can do nothing.
final class Door {
    private let queue: DispatchQueue, parameters: () -> NWParameters
    private let service: NWListener.Service?, loopbackOnly: Bool, refused: String
    private var listener: NWListener?, pending: [ObjectIdentifier: Peer] = [:], port: UInt16
    var onPeer: (Peer) -> Void = { _ in }
    var onOpen: (UInt16) -> Void = { _ in }
    var onFail: (String) -> Void = { _ in }

    /// Uses another port if `port` is taken.
    init(queue: DispatchQueue, port: UInt16, loopbackOnly: Bool = false, service: NWListener.Service?, refused: String, parameters: @escaping () -> NWParameters) {
        self.queue = queue; self.port = port; self.loopbackOnly = loopbackOnly; self.service = service; self.refused = refused; self.parameters = parameters
    }

    func open() throws {
        let p = parameters()
        p.includePeerToPeer = false
        let l: NWListener
        if loopbackOnly {
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
            l = try NWListener(using: p)
        } else { l = try NWListener(using: p, on: NWEndpoint.Port(rawValue: port) ?? .any) }
        l.service = service
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard let self, let l, self.listener === l else { return }
            switch s {
            case .ready: self.onOpen(l.port?.rawValue ?? 0)
            case .failed(.posix(.EADDRINUSE)) where self.port != 0 && !self.loopbackOnly:
                self.port = 0
                l.cancel()
                do { try self.open() } catch { self.onFail(error.localizedDescription) }
            case .failed(let e):
                self.onFail(e.localizedDescription)
                // Such as after the network services restarted.
                l.cancel()
                self.queue.asyncAfter(deadline: .now() + 5) { if self.listener === l { try? self.open() } }
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    /// Call on the queue.
    func close() {
        listener?.cancel(); listener = nil
        pending.values.forEach { $0.close("") }
    }

    private func accept(_ c: NWConnection) {
        guard listener != nil, pending.count < 8 else { return c.cancel() }
        let p = Peer(c, isHost: true, queue: queue, refused: refused), id = ObjectIdentifier(p)
        pending[id] = p
        p.onReady = { [weak self, weak p] in
            guard let self, let p else { return }
            self.pending[id] = nil
            p.onClose = { _ in }
            self.onPeer(p)
        }
        p.onClose = { [weak self] _ in self?.pending[id] = nil }
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.pending[id]?.close("") }
        p.start()
    }
}

private func pairBody(key: Data, port: UInt16) -> Data { Data([UInt8(port & 255), UInt8(port >> 8)]) + key + Data(computerName().utf8) }

private func readPair(_ b: Data) -> (key: Data, name: String, port: UInt16)? {
    var p = rd_Pair()
    guard b.withUnsafeBytes({ rd_parse_pair($0.bindMemory(to: UInt8.self).baseAddress, b.count, &p) }) == 1 else { return nil }
    let b = Data(b), key = b[2..<67]
    // Must be a real point on the curve.
    guard SecKeyCreateWithData(key as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil) != nil else { return nil }
    return (Data(key), cleanName(String(decoding: b[67...], as: UTF8.self)), UInt16(p.port))
}

/// Shows a code on the Mac that will be controlled, and accepts one Mac that knows it.
final class PairingHost {
    let code = PairingCode.make()
    private let queue = DispatchQueue(label: "blood.remote.pairing"), trust: Trust, sharingPort: UInt16
    private var openPort: UInt16 = 0
    private var door: Door?, invite = rd_Invite(), peers: [Peer] = []
    var onOpen: (UInt16) -> Void = { _ in }
    /// The new device, or nil when the code ended without one. Called once.
    private var finish: ((Result<Device, Error>?) -> Void)?

    /// `sharingPort` is where the paired Mac must connect afterwards.
    init(trust: Trust, sharingPort: UInt16, done: @escaping (Result<Device, Error>?) -> Void) { self.trust = trust; self.sharingPort = sharingPort; finish = done }

    func start(port: UInt16 = pairingPort, loopbackOnly: Bool = false) throws {
        rd_invite_start(&invite, nowUs())
        let normal = PairingCode.normalize(code)!
        let d = Door(queue: queue, port: port, loopbackOnly: loopbackOnly, service: loopbackOnly ? nil : .init(type: pairingType), refused: "") { secureParameters(code: normal) }
        d.onOpen = { [weak self] in self?.openPort = $0; self?.onOpen($0) }
        d.onFail = { [weak self] in self?.end(.failure(Failure("Cannot pair: \($0)"))) }
        d.onPeer = { [weak self] p in self?.talk(p) }
        door = d
        try d.open()
        queue.asyncAfter(deadline: .now() + 600) { [weak self] in self?.end(nil) }
    }

    func stop() { queue.async { self.end(nil) } }
    /// Zero when no code is valid. For the relay.
    var listeningPort: UInt16 { queue.sync { door == nil ? 0 : openPort } }

    private func end(_ r: Result<Device, Error>?) {
        door?.close(); door = nil
        let f = finish; finish = nil
        // Leave time for the answer to arrive.
        let old = peers; peers = []
        queue.asyncAfter(deadline: .now() + 2) { old.forEach { $0.close("") } }
        f?(r)
    }

    private func talk(_ p: Peer) {
        peers.append(p)
        p.onMessage = { [weak self, weak p] h, body in
            guard let self, let p else { return }
            guard self.finish != nil, Int(h.kind) == Int(MSG_PAIR), let other = readPair(body), other.key != self.trust.identity.publicKey, rd_invite_take(&self.invite, nowUs()) == 1 else { return p.close("") }
            let d = Device(key: other.key, name: other.name)
            do { try self.trust.add(viewer: d) } catch { p.close(""); return self.end(.failure(error)) }
            p.send(kind: MSG_PAIR, body: pairBody(key: self.trust.identity.publicKey, port: self.sharingPort))
            self.end(.success(d))
        }
        p.onClose = { [weak self, weak p] _ in self?.peers.removeAll { $0 === p } }
        queue.asyncAfter(deadline: .now() + 8) { [weak p] in p?.close("") }
    }
}

/// Pairs with the Mac that shows the code. `expected` is the device ID it must have, if known. It is then reached through
/// the relay, so its address is not kept. `done` gets the Mac that this one may now control. Called once.
func pair(with endpoint: NWEndpoint, code: String, trust: Trust, expected: String? = nil, done: @escaping (Result<Device, Error>) -> Void) {
    let queue = DispatchQueue(label: "blood.remote.pair")
    let p = Peer(NWConnection(to: endpoint, using: secureParameters(code: code)), isHost: false, queue: queue, refused: "The other Mac did not accept the pairing code.")
    // Kept alive by these handlers until the end.
    var finish: ((Result<Device, Error>) -> Void)? = done
    func end(_ r: Result<Device, Error>) { let f = finish; finish = nil; f?(r); p.close(""); p.onReady = {}; p.onMessage = { _, _ in }; p.onClose = { _ in } }
    p.onReady = { p.send(kind: MSG_PAIR, body: pairBody(key: trust.identity.publicKey, port: 0)) }
    p.onMessage = { h, body in
        guard Int(h.kind) == Int(MSG_PAIR), let other = readPair(body) else { return end(.failure(Failure("The other Mac sent something invalid."))) }
        var d = Device(key: other.key, name: other.name, port: other.port)
        if let expected {
            guard d.id == expected else { return end(.failure(Failure("The code belongs to another Mac than the one you chose. Nothing was saved here."))) }
        } else if case .hostPort(let host, _)? = p.connection.currentPath?.remoteEndpoint { d.address = "\(host)" }
        do { try trust.add(host: d); end(.success(d)) } catch { end(.failure(error)) }
    }
    p.onClose = { why in queue.async { end(.failure(Failure(why == "The other Mac disconnected." ? "The code has already been used or has run out. Make a new one on the other Mac." : why))) } }
    queue.asyncAfter(deadline: .now() + 10) { end(.failure(Failure("The other Mac did not answer."))) }
    p.start()
}

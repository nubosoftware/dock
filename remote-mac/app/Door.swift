// Where other Macs connect to this one.
import Foundation
import Network

let sharingPort: UInt16 = 47100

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
        // `id` is a place in memory, which a later connection can get.
        queue.asyncAfter(deadline: .now() + 8) { [weak self, weak p] in if let self, let p, self.pending[id] === p { p.close("") } }
        p.start()
    }
}

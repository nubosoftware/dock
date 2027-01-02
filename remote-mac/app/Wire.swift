// Encrypted connection between the two Macs. Message layout and checks live in the Blood core.
import CryptoKit
import CoreMedia
import Foundation
import Network

let serviceType = "_nubodock._tcp"

func nowUs() -> UInt64 {
    UInt64(CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000, method: .default).value)
}

func parameters(_ tls: NWProtocolTLS.Options) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.connectionTimeout = 8
    let p = NWParameters(tls: tls, tcp: tcp)
    p.serviceClass = .interactiveVideo
    return p
}

final class Peer {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let isHost: Bool, refused: String
    private var closed = false, ready = false
    var onReady: () -> Void = {}
    var onMessage: (rd_Header, Data) -> Void = { _, _ in }
    var onClose: (String) -> Void = { _ in }
    private(set) var bytesSent = 0

    /// `refused` is what to say when the TLS check fails.
    init(_ c: NWConnection, isHost: Bool, queue: DispatchQueue, refused: String) {
        connection = c; self.isHost = isHost; self.queue = queue; self.refused = refused
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.ready = true; self.onReady(); self.readHeader()
            case .failed(let e): self.close(self.explain(e))
            // A wrong code shows up here: the other side ends the handshake and the connection waits to retry.
            case .waiting(let e): self.close(self.explain(e))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func explain(_ e: NWError) -> String {
        if case .tls = e { return refused }
        if case .posix(let c) = e, [.ECONNREFUSED, .ETIMEDOUT, .EHOSTUNREACH, .EHOSTDOWN, .ENETUNREACH].contains(c) {
            return "The other Mac did not answer. Check that it is awake, on the same network, and sharing or showing a new code."
        }
        return "Connection failed: \(e.localizedDescription)"
    }

    /// `bye` tells the viewer the reason first.
    func close(_ why: String, bye: Int? = nil) {
        if closed { return }
        var last = Data()
        if let bye, ready, isHost {
            var h = rd_Header(kind: UInt32(MSG_BYE), flags: 0, len: 4, id: 0, time_us: nowUs())
            last = Data(count: 24)
            _ = last.withUnsafeMutableBytes { rd_put_header(&h, $0.bindMemory(to: UInt8.self).baseAddress, 24) }
            last.append(contentsOf: [UInt8(bye), 0, 0, 0])
        }
        closed = true
        let c = connection
        if last.isEmpty { c.cancel() } else {
            c.send(content: last, completion: .contentProcessed { _ in })
            Self.discard(c)
            // A dead connection never ends by itself.
            queue.asyncAfter(deadline: .now() + 1) { c.cancel() }
        }
        onClose(why)
    }

    /// Reads on without looking until the viewer has closed. Ending with unread data resets the connection, and a viewer
    /// that has not read the goodbye by then never gets it.
    private static func discard(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, done, e in
            if done || e != nil { c.cancel() } else { discard(c) }
        }
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: 24, maximumLength: 24) { [weak self] data, _, _, error in
            guard let self, !self.closed else { return }
            guard let data, data.count == 24, error == nil else { return self.close("The other Mac disconnected.") }
            var h = rd_Header()
            let ok = data.withUnsafeBytes { rd_parse_header($0.bindMemory(to: UInt8.self).baseAddress, 24, self.isHost ? 1 : 0, &h) }
            guard ok == 1 else { return self.close("The other Mac sent something invalid. Check that both have the same version of the app.") }
            if h.len == 0 { self.onMessage(h, Data()); return self.readHeader() }
            let n = Int(h.len)
            self.connection.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] body, _, _, error in
                guard let self, !self.closed else { return }
                guard let body, body.count == n, error == nil else { return self.close("The other Mac disconnected.") }
                self.onMessage(h, body)
                self.readHeader()
            }
        }
    }

    func send(kind: Int, flags: UInt32 = 0, id: UInt32 = 0, time: UInt64 = 0, body: Data = Data(), sent: (() -> Void)? = nil) {
        if closed || !ready { return }
        var h = rd_Header(kind: UInt32(kind), flags: flags, len: UInt32(body.count), id: id, time_us: time)
        var out = Data(count: 24)
        guard out.withUnsafeMutableBytes({ rd_put_header(&h, $0.bindMemory(to: UInt8.self).baseAddress, 24) }) == 1 else { return }
        out.append(body)
        bytesSent += out.count
        connection.send(content: out, completion: .contentProcessed { [weak self] e in
            if e != nil { self?.close("The other Mac disconnected.") } else { sent?() }
        })
    }

    func send(input: rd_Input) {
        var e = input
        var out = Data(count: 32)
        guard out.withUnsafeMutableBytes({ rd_put_input(&e, $0.bindMemory(to: UInt8.self).baseAddress, 32) }) == 1 else { return }
        send(kind: MSG_EVENT, body: out)
    }
}

// Adding a viewer when nobody is at the host, as in the backend's PROTOCOL.md under "Approval by a trusted viewer".
// N is the new viewer, T a viewer that the host trusts, H the host. This Mac can be any of them.
// The numbers below are that document's checks. They are made here because the backend could be hacked.
import CryptoKit
import Foundation

func isToken(_ s: String, _ size: ClosedRange<Int> = 43...43) -> Bool {
    size.contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
}
private func hash(_ parts: [String]) -> Data { Data(SHA256.hash(data: Data(parts.joined(separator: "\0").utf8))) }
func approvalCommit(_ new: String, _ nonce: String) -> String { base64url(hash(["rd-vouch-commit-v1", new, nonce])) }
/// Six digits that agree only when both Macs mean the same three devices.
func approvalCode(new: String, approver: String, host: String, newNonce: String, approverNonce: String) -> String {
    let h = hash(["rd-vouch-code-v1", new, approver, host, newNonce, approverNonce])
    return String(format: "%06u", h.withUnsafeBytes { rd_approval_code($0.bindMemory(to: UInt8.self).baseAddress, h.count) })
}

/// A viewer's signed word that a host may trust another one.
struct Statement: Codable, Equatable {
    var v = 1
    /// Device IDs of the approver, the host and the new viewer.
    var iss: String, host: String, device: String
    /// The new viewer's public key, SPKI in base64url.
    var key: String
    var name: String, jti: String
    var iat: UInt64, exp: UInt64
    static let type = "rd-vouch+jwt"
    private struct Head: Codable { var alg: String, typ: String }

    func signed(by i: Identity) throws -> String {
        let e = JSONEncoder()
        let text = try [e.encode(Head(alg: "ES256", typ: Self.type)), e.encode(self)].map(base64url).joined(separator: ".")
        return try text + "." + base64url(i.sign(text))
    }

    /// Check 5, all except whether the approver is trusted, which comes with its key from `approver`. Nil if anything is wrong.
    static func read(_ jws: String, host: String, now: UInt64, approver: (String) -> Data?) -> (Statement, key: Data)? {
        let p = jws.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard jws.utf8.count <= 4096, p.count == 3, let head = fromBase64url(p[0]), let body = fromBase64url(p[1]), let sig = fromBase64url(p[2]),
              let h = try? JSONDecoder().decode(Head.self, from: head), h.alg == "ES256", h.typ == type,
              let all = try? JSONSerialization.jsonObject(with: head) as? [String: Any], all["crit"] == nil,
              let s = try? JSONDecoder().decode(Statement.self, from: body), let signer = approver(s.iss), deviceID(signer) == s.iss,
              let pub = try? P256.Signing.PublicKey(x963Representation: signer), let raw = try? P256.Signing.ECDSASignature(rawRepresentation: sig),
              pub.isValidSignature(raw, for: Data("\(p[0]).\(p[1])".utf8)) else { return nil }
        guard s.v == 1, s.host == host, isToken(s.jti, 16...128), rd_approval_fresh(s.iat, s.exp, now) == 1,
              let key = fromBase64url(s.key).flatMap(pointFromSPKI), (try? P256.Signing.PublicKey(x963Representation: key)) != nil,
              deviceID(key) == s.device, s.device != host, s.device != s.iss else { return nil }
        return (s, key)
    }
}

/// On the main thread.
final class Approval {
    /// At the new viewer.
    enum Asking: Equatable { case waiting(host: String), code(String, approver: String, host: String), confirm(String, approver: String, host: String) }
    /// Somebody asks this Mac to approve.
    struct Request: Identifiable, Equatable {
        let id: String, device: String, name: String, commit: String
        /// From this Mac's own list.
        let host: Device
    }
    enum Approving: Equatable { case waiting(Request), typing(Request), sent(Request) }
    typealias Send = (_ type: String, _ fields: [String: Any], _ done: @escaping (Result<[String: Any], Refusal>) -> Void) -> Void

    private let trust: Trust, send: Send
    var onChange: () -> Void = {}
    /// This Mac may now control `Device`.
    var onHost: (Device) -> Void = { _ in }
    /// This Mac now accepts `Device`, approved by the name.
    var onViewer: (Device, String) -> Void = { _, _ in }
    /// How long a request lasts at the service.
    var life = 300.0
    var now: () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) }

    private(set) var asking: Asking?, askStatus = ""
    private var chosen: Device?, askID: String?, askNonce = "", asked = 0
    private(set) var requests: [Request] = [], approving: Approving?, approveStatus = ""
    private var nonce = "", newKey = Data(), code = "", accepted = 0

    init(trust: Trust, send: @escaping Send) { self.trust = trust; self.send = send }

    /// After signing out.
    func reset() { asking = nil; chosen = nil; askID = nil; askStatus = ""; requests = []; approving = nil; approveStatus = ""; code = ""; asked += 1; accepted += 1; onChange() }

    /// The user has read how it ended.
    func dismiss() { askStatus = ""; approveStatus = ""; onChange() }

    /// Pushes from the service.
    func handle(_ m: [String: Any]) {
        guard let id = m["vouch"] as? String, isToken(id, 16...128) else { return }
        switch m["type"] as? String {
        case "vouch.requested": requested(id, m)
        case "vouch.accepted": if id == askID { answered(m) }
        case "vouch.revealed": revealed(id, m)
        case "vouch.deliver": deliver(id, m)
        case "vouch.finished": finished(id, m["error"] as? String)
        default: break
        }
    }

    static func reason(_ code: String) -> String {
        switch code {
        case "no_approver": return "None of your other Macs is online to approve this one."
        case "offline": return "The other Mac is not connected to the server."
        case "cancelled": return "It was cancelled, or a wrong code was entered."
        case "not_found": return "This request is no longer open."
        case "not_trusted": return "The Mac to be controlled does not trust the one that approved."
        case "expired": return "The approval came too late. Check that the clocks of both Macs are right."
        case "bad_statement": return "The approval was not valid. Check that the clocks of your Macs are right."
        case "not_saved": return "The Mac to be controlled could not save it."
        default: return Account.explain(code)
        }
    }

    // N, the new viewer

    func ask(_ host: Device) {
        cancelAsking()
        askStatus = ""
        askNonce = randomToken()
        chosen = host
        asking = .waiting(host: host.name)
        asked += 1
        let mine = asked
        send("vouch.start", ["host": host.id, "commit": approvalCommit(trust.identity.id, askNonce)]) { [weak self] r in
            guard let self else { return }
            let id = (try? r.get())?["vouch"] as? String
            guard mine == self.asked else { if let id { self.send("vouch.cancel", ["vouch": id]) { _ in } }; return }
            switch r {
            case .failure(let e): self.stopAsking(Self.reason(e.code))
            case .success: if id == nil { self.stopAsking(Self.reason("bad_reply")) } else { self.askID = id }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + life) { [weak self] in
            guard let self, mine == self.asked, self.asking != nil else { return }
            if case .confirm = self.asking { return }
            self.stopAsking("Nobody approved this Mac in time.")
        }
        onChange()
    }

    private func stopAsking(_ why: String) { asking = nil; chosen = nil; askID = nil; askNonce = ""; askStatus = why; asked += 1; onChange() }

    func cancelAsking() {
        guard asking != nil else { return }
        if let askID { send("vouch.cancel", ["vouch": askID]) { _ in } }
        stopAsking("")
    }

    private func answered(_ m: [String: Any]) {
        // Check 2. The nonce is revealed once, for one answer: after this the state is another one.
        guard case .waiting = asking, let chosen, let askID else { return }
        guard let k = (m["host_key"] as? String).flatMap(fromBase64url).flatMap(pointFromSPKI), k == chosen.key, deviceID(k) == chosen.id,
              let approver = m["approver"] as? String, isToken(approver), approver != trust.identity.id, approver != chosen.id,
              let theirs = m["nonce"] as? String, isToken(theirs) else {
            cancelAsking()
            askStatus = "The approval did not match the Mac you chose, so it was stopped."
            return onChange()
        }
        let code = approvalCode(new: trust.identity.id, approver: approver, host: chosen.id, newNonce: askNonce, approverNonce: theirs)
        asking = .code(code, approver: cleanName(m["name"] as? String ?? ""), host: chosen.name)
        let mine = asked
        send("vouch.reveal", ["vouch": askID, "nonce": askNonce]) { [weak self] r in
            if let self, mine == self.asked, case .failure(let e) = r { self.stopAsking(Self.reason(e.code)) }
        }
        onChange()
    }

    /// Check 6: only the user can say that T accepted the code. The service's word is not enough.
    func confirm(_ yes: Bool) {
        guard case .confirm(_, let approver, _) = asking, let chosen else { return }
        guard yes else { return stopAsking("Nothing was saved, because \(approver) did not accept the code.") }
        do { try trust.add(host: chosen) } catch { return stopAsking(error.localizedDescription) }
        stopAsking("")
        onHost(chosen)
    }

    // T, the approving viewer

    private func requested(_ id: String, _ m: [String: Any]) {
        // Check 1. Only for a host in this Mac's own list.
        guard let device = m["device"] as? String, isToken(device), device != trust.identity.id, let commit = m["commit"] as? String, isToken(commit),
              let host = trust.hosts.first(where: { $0.id == m["host"] as? String }), host.id != device,
              !requests.contains(where: { $0.id == id }), request?.id != id else { return }
        // Asking again replaces the last time, which the service does not say is over.
        requests.removeAll { $0.device == device && $0.host.id == host.id }
        guard requests.count < 5 else { return }
        requests.append(Request(id: id, device: device, name: cleanName(m["name"] as? String ?? ""), commit: commit, host: host))
        DispatchQueue.main.asyncAfter(deadline: .now() + life) { [weak self] in
            guard let self, self.requests.contains(where: { $0.id == id }) else { return }
            self.requests.removeAll { $0.id == id }
            self.onChange()
        }
        onChange()
    }

    private var request: Request? {
        switch approving { case .waiting(let r), .typing(let r), .sent(let r): return r; case nil: return nil }
    }

    func ignore(_ r: Request) { requests.removeAll { $0.id == r.id }; onChange() }

    func accept(_ r: Request) {
        guard approving == nil, requests.contains(r) else { return }
        requests.removeAll { $0.id == r.id }
        nonce = randomToken()
        approving = .waiting(r); approveStatus = ""
        accepted += 1
        let mine = accepted
        // The host's key comes from this Mac's own list, never from the service.
        send("vouch.accept", ["vouch": r.id, "host_key": base64url(r.host.spki), "nonce": nonce]) { [weak self] a in
            if let self, mine == self.accepted, case .failure(let e) = a { self.stopApproving(Self.reason(e.code)) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + life) { [weak self] in
            if let self, mine == self.accepted, self.approving != nil { self.cancelApproving("The request ran out.") }
        }
        onChange()
    }

    private func stopApproving(_ why: String) { approving = nil; code = ""; nonce = ""; newKey = Data(); approveStatus = why; accepted += 1; onChange() }

    func cancelApproving(_ why: String = "") {
        guard let request else { return }
        send("vouch.cancel", ["vouch": request.id]) { _ in }
        stopApproving(why)
    }

    private func revealed(_ id: String, _ m: [String: Any]) {
        guard case .waiting(let r) = approving, r.id == id else { return }
        // Check 3, the first half.
        guard let k = (m["key"] as? String).flatMap(fromBase64url).flatMap(pointFromSPKI), deviceID(k) == r.device,
              let theirs = m["nonce"] as? String, isToken(theirs), approvalCommit(r.device, theirs) == r.commit else {
            return cancelApproving("The request was not consistent, so it was stopped. Nothing was approved.")
        }
        newKey = k
        code = approvalCode(new: r.device, approver: trust.identity.id, host: r.host.id, newNonce: theirs, approverNonce: nonce)
        approving = .typing(r)
        onChange()
    }

    /// Check 3, the second half: the user types the code from N's screen. One wrong code ends the request. False if it is not six digits yet.
    @discardableResult func enter(_ typed: String) -> Bool {
        guard case .typing(let r) = approving else { return false }
        let t = typed.filter { !$0.isWhitespace && $0 != "-" }
        guard t.utf8.count == 6, t.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        guard t == code else { cancelApproving("The code was wrong, so the request ended. Nothing was approved."); return true }
        // It may have been removed while the user was typing.
        guard trust.hosts.contains(where: { $0.id == r.host.id }) else { cancelApproving("This Mac is no longer paired with \(r.host.name)."); return true }
        // Check 4.
        let t0 = now()
        let s = Statement(iss: trust.identity.id, host: r.host.id, device: r.device, key: base64url(Device(key: newKey, name: "").spki), name: r.name, jti: randomToken(), iat: t0, exp: t0 + 600)
        guard let jws = try? s.signed(by: trust.identity) else { cancelApproving("This Mac's key could not sign the approval."); return true }
        approving = .sent(r); code = ""
        let mine = accepted
        send("vouch.approve", ["vouch": r.id, "statement": jws]) { [weak self] a in
            if let self, mine == self.accepted, case .failure(let e) = a { self.stopApproving("The code was right, but the approval failed. \(Self.reason(e.code))") }
        }
        onChange()
        return true
    }

    // H, the host

    private func deliver(_ id: String, _ m: [String: Any]) {
        var why: String?
        do {
            let by = try trust.approve(m["statement"] as? String ?? "", now: now())
            onViewer(by.new, by.approver)
        } catch let e as Refusal { why = e.code } catch { why = "not_saved" }
        send("vouch.result", ["vouch": id, "error": why.map { $0 as Any } ?? NSNull()]) { _ in }
    }

    // The end, at N and T

    private func finished(_ id: String, _ error: String?) {
        if id == askID {
            if let error { stopAsking(Self.reason(error)) } else if case .code(let c, let a, let h) = asking { asking = .confirm(c, approver: a, host: h); onChange() }
        } else if let r = request, r.id == id {
            if let error { stopApproving(Self.reason(error)) } else if case .sent = approving { stopApproving("Code accepted. \(r.host.name) now accepts \(r.name).") }
        } else if requests.contains(where: { $0.id == id }) { requests.removeAll { $0.id == id }; onChange() }
    }
}

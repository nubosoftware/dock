// This Mac's own key, and the Macs it trusts.
import CryptoKit
import Foundation
import Network
import Security
import SystemConfiguration

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Before a P-256 point, these bytes make it a standard public key (SPKI, DER).
private let spkiPrefix = Data([0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00])

/// SHA-256 of the public key as base64url, the same as the backend's device ID.
func deviceID(_ publicKey: Data) -> String {
    base64url(Data(SHA256.hash(data: spkiPrefix + publicKey)))
}
func pointFromSPKI(_ d: Data) -> Data? { d.count == 91 && d.starts(with: spkiPrefix) ? Data(d.dropFirst(26)) : nil }

/// A name from another computer, made safe to show.
func cleanName(_ s: String) -> String {
    let shown = s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) && !($0.properties.generalCategory == .format) }
    var out = String(String.UnicodeScalarView(shown)).trimmingCharacters(in: .whitespaces)
    while out.utf8.count > 128 { out.removeLast() }
    return out.isEmpty ? "Unnamed Mac" : out
}

func computerName() -> String { cleanName((SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac") }

/// The key and a certificate around it. Nobody checks the certificate's contents, only its key, so it is made anew each time.
final class Identity {
    let publicKey: Data
    let tls: sec_identity_t
    private let key: SecKey
    var id: String { deviceID(publicKey) }
    var spki: Data { spkiPrefix + publicKey }

    /// ECDSA with SHA-256 as raw r and s, which the backend expects.
    func sign(_ text: String) throws -> Data {
        var e: Unmanaged<CFError>?
        guard let der = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, Data(text.utf8) as CFData, &e) as Data? else { throw Failure("The device key cannot sign: \(e?.takeRetainedValue().localizedDescription ?? "")") }
        return try P256.Signing.ECDSASignature(derRepresentation: der).rawRepresentation
    }

    init(key: SecKey) throws {
        guard let pub = SecKeyCopyPublicKey(key), let point = SecKeyCopyExternalRepresentation(pub, nil) as Data?, point.count == 65 else { throw Failure("The device key is not usable.") }
        publicKey = point
        self.key = key
        func der(_ tag: UInt8, _ parts: Data...) -> Data {
            let body = parts.reduce(Data(), +), n = body.count
            return Data([tag] + (n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 255)])) + body
        }
        let algorithm = der(0x30, Data([0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
        let name = der(0x30, der(0x31, der(0x30, Data([0x06, 0x03, 0x55, 0x04, 0x03]), der(0x0c, Data("Blood Remote".utf8)))))
        let validity = der(0x30, der(0x17, Data("260101000000Z".utf8)), der(0x18, Data("99991231235959Z".utf8)))
        let body = der(0x30, der(0xa0, der(0x02, Data([2]))), der(0x02, Data([1])), algorithm, name, validity, name, spkiPrefix + point)
        var e: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, body as CFData, &e) as Data? else { throw Failure("The device key cannot sign: \(e?.takeRetainedValue().localizedDescription ?? "")") }
        let whole = der(0x30, body, algorithm, der(0x03, Data([0]), signature))
        guard let certificate = SecCertificateCreateWithData(nil, whole as CFData), let identity = SecIdentityCreate(nil, certificate, key), let t = sec_identity_create(identity) else { throw Failure("The device certificate could not be made.") }
        tls = t
    }
}

struct Device: Codable, Identifiable, Hashable {
    /// Uncompressed P-256 point.
    var key: Data
    var name: String
    var added = Date()
    /// Where a Mac that this one controls was last reached.
    var address: String?
    var port: UInt16?
    /// For a viewer that another one approved: the device ID of that one, then of the one that approved it, and so on.
    /// The whole row is kept, so that it is still known after one in the middle is removed. Nil when paired with a code.
    var vouchedBy: [String]?
    var id: String { deviceID(key) }
    var spki: Data { spkiPrefix + key }
}

struct Saved: Codable {
    var inEnclave: Bool
    /// The enclave's own encrypted form, which only this Mac's enclave can use. Otherwise the plain key.
    var key: Data
    /// Macs that may control this one.
    var viewers: [Device] = []
    /// Macs that this one may control.
    var hosts: [Device] = []
    /// Approvals that were used, until they run out, so that none works twice.
    var usedApprovals: [String: UInt64]?
}

protocol Vault { func load() throws -> Data?; func save(_ d: Data) throws }

/// One item in the login keychain. macOS lets only this app read it, also after an update signed with the same certificate.
///
/// Limit: another program of the same user can overwrite the item, though not read it. That gives this Mac a new
/// key, so every paired Mac refuses it, but the program could then list a viewer of its own. Preventing this needs
/// the data protection keychain, which needs an Apple Developer ID.
struct KeychainVault: Vault {
    private let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "local.blood-remote", kSecAttrAccount: "device"]
    private func text(_ r: OSStatus) -> String { SecCopyErrorMessageString(r, nil) as String? ?? "error \(r)" }
    func load() throws -> Data? {
        var out: CFTypeRef?
        let r = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        if r == errSecItemNotFound { return nil }
        // Never make a new key instead: every paired Mac would have to pair again.
        guard r == errSecSuccess, let d = out as? Data else { throw Failure("The device key in the keychain cannot be read: \(text(r))") }
        return d
    }
    func save(_ d: Data) throws {
        var r = SecItemUpdate(item as CFDictionary, [kSecValueData: d] as CFDictionary)
        if r == errSecItemNotFound { r = SecItemAdd(item.merging([kSecValueData: d, kSecAttrLabel: "Blood Remote device key"]) { $1 } as CFDictionary, nil) }
        guard r == errSecSuccess else { throw Failure("The keychain did not save: \(text(r))") }
    }
}

/// Safe to use from any thread.
final class Trust {
    let identity: Identity
    private let vault: Vault, lock = NSLock()
    private var saved: Saved

    init(vault: Vault) throws {
        self.vault = vault
        if let d = try vault.load() {
            guard let s = try? JSONDecoder().decode(Saved.self, from: d) else { throw Failure("The saved device key is damaged.") }
            saved = s
            identity = try Identity(key: Self.open(s))
        } else {
            let (s, key) = try Self.make()
            identity = try Identity(key: key)
            saved = s
            try vault.save(JSONEncoder().encode(s))
        }
    }

    private static let kind: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
    private static let enclave: [CFString: Any] = [kSecAttrTokenID: kSecAttrTokenIDSecureEnclave]
    /// The attribute that holds the enclave's encrypted key. Apple's headers do not name it.
    private static let token = "toid" as CFString

    private static func make() throws -> (Saved, SecKey) {
        let notStored: [CFString: Any] = [kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false]]
        if let k = SecKeyCreateRandomKey(kind.merging(enclave) { $1 }.merging(notStored) { $1 } as CFDictionary, nil),
           let blob = (SecKeyCopyAttributes(k) as? [CFString: Any])?[token] as? Data {
            let s = Saved(inEnclave: true, key: blob)
            // Only if it can be opened again.
            if let again = try? open(s), SecKeyCopyPublicKey(again) != nil { return (s, again) }
        }
        var e: Unmanaged<CFError>?
        guard let k = SecKeyCreateRandomKey(kind.merging(notStored) { $1 } as CFDictionary, &e), let d = SecKeyCopyExternalRepresentation(k, &e) as Data? else { throw Failure("No device key could be made: \(e?.takeRetainedValue().localizedDescription ?? "")") }
        return (Saved(inEnclave: false, key: d), k)
    }

    private static func open(_ s: Saved) throws -> SecKey {
        var e: Unmanaged<CFError>?
        var a = kind.merging([kSecAttrKeyClass: kSecAttrKeyClassPrivate]) { $1 }
        if s.inEnclave { a.merge(enclave) { $1 }; a[token] = s.key }
        guard let k = SecKeyCreateWithData((s.inEnclave ? Data() : s.key) as CFData, a as CFDictionary, &e) else { throw Failure("The device key cannot be opened: \(e?.takeRetainedValue().localizedDescription ?? "")") }
        return k
    }

    private func read<T>(_ f: (Saved) -> T) -> T { lock.lock(); defer { lock.unlock() }; return f(saved) }
    /// Nothing changes unless it was saved.
    private func change(_ f: (inout Saved) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var s = saved
        try f(&s)
        try vault.save(JSONEncoder().encode(s))
        saved = s
    }

    var inEnclave: Bool { read { $0.inEnclave } }
    var viewers: [Device] { read { $0.viewers } }
    var hosts: [Device] { read { $0.hosts } }
    func viewer(_ key: Data) -> Device? { read { $0.viewers.first { $0.key == key } } }
    func add(viewer d: Device) throws { try change { $0.viewers.removeAll { $0.key == d.key }; $0.viewers.append(d) } }
    func add(host d: Device) throws { try change { $0.hosts.removeAll { $0.key == d.key }; $0.hosts.append(d) } }
    /// Whether this viewer approved others that are still here, directly or indirectly.
    func approved(by id: String) -> [Device] { viewers.filter { $0.vouchedBy?.contains(id) == true } }
    /// Returns the keys that were removed.
    @discardableResult func removeViewer(_ key: Data, withApproved: Bool = false) throws -> [Data] {
        let id = deviceID(key)
        var gone: [Data] = []
        try change { s in
            let out = { (d: Device) in d.key == key || (withApproved && d.vouchedBy?.contains(id) == true) }
            gone = s.viewers.filter(out).map(\.key)
            s.viewers.removeAll(where: out)
        }
        return gone
    }
    /// Adds the viewer that a signed statement names, if a viewer in this list signed it. Throws a `Refusal` with the reason.
    func approve(_ jws: String, now: UInt64) throws -> (new: Device, approver: String) {
        var out: (Device, String)?
        try change { s in
            guard let (v, key) = Statement.read(jws, host: identity.id, now: now, approver: { id in s.viewers.first { $0.id == id }?.key }) else { throw Refusal(code: "bad_statement") }
            var used = (s.usedApprovals ?? [:]).filter { $0.value > now }
            guard used[v.jti] == nil else { throw Refusal(code: "bad_statement") }
            used[v.jti] = v.exp
            s.usedApprovals = used
            let by = s.viewers.first { $0.id == v.iss }!
            if let old = s.viewers.first(where: { $0.key == key }) {
                // Already trusted, perhaps with a code. That must not start to depend on the approver.
                out = (old, by.name)
            } else {
                let d = Device(key: key, name: cleanName(v.name), vouchedBy: [by.id] + (by.vouchedBy ?? []))
                s.viewers.append(d)
                out = (d, by.name)
            }
        }
        return (out!.0, out!.1)
    }
    /// Takes effect even if it cannot be saved. The service repeats the list at each connection. Returns the keys that were removed.
    /// For those also in `withApproved`, everything they approved goes too.
    func revoke(_ ids: [String], withApproved: [String] = []) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        let gone = Set(ids), roots = Set(withApproved).intersection(gone), old = saved
        saved.viewers.removeAll { gone.contains($0.id) || !roots.isDisjoint(with: $0.vouchedBy ?? []) }
        saved.hosts.removeAll { gone.contains($0.id) }
        let left = Set((saved.viewers + saved.hosts).map(\.key))
        var keys = (old.viewers + old.hosts).map(\.key).filter { !left.contains($0) }
        // One that stays in the other list still loses its session.
        keys += old.viewers.map(\.key).filter { k in left.contains(k) && !saved.viewers.contains { $0.key == k } }
        if !keys.isEmpty, let d = try? JSONEncoder().encode(saved) { try? vault.save(d) }
        return keys
    }
    func removeHost(_ key: Data) throws { try change { $0.hosts.removeAll { $0.key == key } } }
}

/// The key in the other side's certificate.
private func leafKey(_ c: SecCertificate) -> Data? {
    SecCertificateCopyKey(c).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? }
}

/// TLS 1.3. Each side proves its device key, and the connection opens only if `allowed` accepts the other one.
func trustedParameters(_ identity: Identity, allowed: @escaping (Data) -> Bool) -> NWParameters {
    let tls = NWProtocolTLS.Options(), o = tls.securityProtocolOptions
    sec_protocol_options_set_local_identity(o, identity.tls)
    sec_protocol_options_set_min_tls_protocol_version(o, .TLSv13)
    sec_protocol_options_set_max_tls_protocol_version(o, .TLSv13)
    sec_protocol_options_set_peer_authentication_required(o, true)
    // A resumed session would skip the check below, so a removed Mac could come back.
    sec_protocol_options_set_tls_resumption_enabled(o, false)
    sec_protocol_options_set_tls_tickets_enabled(o, false)
    sec_protocol_options_set_verify_block(o, { _, trust, done in
        let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
        done(chain?.first.flatMap(leafKey).map(allowed) ?? false)
    }, DispatchQueue(label: "blood.remote.verify", qos: .userInitiated))
    return parameters(tls)
}

/// The proven key of the other side, once a connection is ready.
func provenKey(_ c: NWConnection) -> Data? {
    guard let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
    var first: SecCertificate?
    sec_protocol_metadata_access_peer_certificate_chain(m.securityProtocolMetadata) { if first == nil { first = sec_certificate_copy_ref($0).takeRetainedValue() } }
    return first.flatMap(leafKey)
}

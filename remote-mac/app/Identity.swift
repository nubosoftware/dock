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

/// A short form of the key, to compare on two screens: 64 bits of the same hash as the device ID.
func shortKey(_ publicKey: Data) -> String {
    let h = SHA256.hash(data: spkiPrefix + publicKey).prefix(8).map { String(format: "%02X", $0) }
    return stride(from: 0, to: 8, by: 2).map { h[$0] + h[$0 + 1] }.joined(separator: " ")
}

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
        let name = der(0x30, der(0x31, der(0x30, Data([0x06, 0x03, 0x55, 0x04, 0x03]), der(0x0c, Data("Nubo Dock".utf8)))))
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
    /// When this Mac last connected to it.
    var used: Date?
    /// Whether that Mac allows this one, as last heard. Nil when it was paired by an older version.
    var allows: Bool?
    var isUsed: Bool { used != nil || address != nil }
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
}

let appID = Bundle.main.bundleIdentifier ?? "com.nubosoftware.dock"

protocol Vault { func load() throws -> Data?; func save(_ d: Data) throws }

/// One item in the login keychain. macOS lets only this app read it, also after an update signed with the same certificate.
///
/// Limit: another program of the same user can overwrite the item, though not read it. That gives this Mac a new
/// key, so every other Mac refuses it, but the program could then list a viewer of its own. Preventing this needs
/// the data protection keychain, which needs an Apple Developer ID.
struct KeychainVault: Vault {
    /// Another bundle identifier is another app, such as a test build, and must not open this one's key.
    static func service(for app: String) -> String { app }
    private let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service(for: appID), kSecAttrAccount: "device"]
    private func text(_ r: OSStatus) -> String { SecCopyErrorMessageString(r, nil) as String? ?? "error \(r)" }
    func load() throws -> Data? {
        var out: CFTypeRef?
        let r = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        if r == errSecItemNotFound { return nil }
        // Never make a new key instead: every other Mac would have to allow this one again.
        guard r == errSecSuccess, let d = out as? Data else { throw Failure("The device key in the keychain cannot be read: \(text(r))") }
        return d
    }
    func save(_ d: Data) throws {
        var r = SecItemUpdate(item as CFDictionary, [kSecValueData: d] as CFDictionary)
        if r == errSecItemNotFound { r = SecItemAdd(item.merging([kSecValueData: d, kSecAttrLabel: "Nubo Dock device key"]) { $1 } as CFDictionary, nil) }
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

    /// Starts over with a new key and nobody trusted, after this Mac was removed from an account.
    static func renewed(vault: Vault) throws -> Trust {
        let (s, _) = try make()
        try vault.save(JSONEncoder().encode(s))
        return try Trust(vault: vault)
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
    func removeViewer(_ key: Data) throws { try change { $0.viewers.removeAll { $0.key == key } } }
    /// The Macs that allow this one, as last heard, so that they can be reached on this network without the server. One that was
    /// used keeps its name and stays known when it no longer allows this one, so that a false one under its name stands out.
    func heard(hosts now: [Device]) {
        let old = hosts, allowing = Set(now.map(\.key))
        var next = old.filter { $0.isUsed || allowing.contains($0.key) }.map { d -> Device in
            var d = d
            d.allows = allowing.contains(d.key)
            if !d.isUsed, let n = now.first(where: { $0.key == d.key }) { d.name = n.name }
            return d
        }
        next += now.filter { n in !old.contains { $0.key == n.key } }
        if next != old { try? change { $0.hosts = next } }
    }
    func used(_ key: Data) { try? change { s in for i in s.hosts.indices where s.hosts[i].key == key { s.hosts[i].used = Date() } } }
    func revoke(_ ids: [String]) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        let gone = Set(ids), old = saved
        saved.viewers.removeAll { gone.contains($0.id) }
        saved.hosts.removeAll { gone.contains($0.id) }
        let left = Set((saved.viewers + saved.hosts).map(\.key))
        var keys = (old.viewers + old.hosts).map(\.key).filter { !left.contains($0) }
        // One that stays in the other list still loses its session.
        keys += old.viewers.map(\.key).filter { k in left.contains(k) && !saved.viewers.contains { $0.key == k } }
        if !keys.isEmpty, let d = try? JSONEncoder().encode(saved) { try? vault.save(d) }
        return keys
    }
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
    }, DispatchQueue(label: "com.nubosoftware.dock.verify", qos: .userInitiated))
    return parameters(tls)
}

/// The proven key of the other side, once a connection is ready.
func provenKey(_ c: NWConnection) -> Data? {
    guard let m = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
    var first: SecCertificate?
    sec_protocol_metadata_access_peer_certificate_chain(m.securityProtocolMetadata) { if first == nil { first = sec_certificate_copy_ref($0).takeRetainedValue() } }
    return first.flatMap(leafKey)
}

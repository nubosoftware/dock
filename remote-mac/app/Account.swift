// Sign-in and the control channel, as in the backend's PROTOCOL.md. The service only helps to find computers and
// to take access away. It never decides who is trusted. Everything here runs on the main thread.
import CryptoKit
import Foundation
import Network

func base64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
func fromBase64url(_ s: String) -> Data? {
    let t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
}
func randomToken() -> String { base64url(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) }
func codeChallenge(_ verifier: String) -> String { base64url(Data(SHA256.hash(data: Data(verifier.utf8)))) }

/// `https://host[:port]`, exactly as the service writes it, because signatures contain it. Plain HTTP only on this Mac.
func serverOrigin(_ text: String) -> String? {
    var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.contains("://") { t = "https://" + t }
    guard let u = URLComponents(string: t), let scheme = u.scheme?.lowercased(), let host = u.host?.lowercased(), !host.isEmpty,
          u.user == nil, u.password == nil, u.query == nil, u.fragment == nil, u.path.isEmpty || u.path == "/" else { return nil }
    guard scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host)) else { return nil }
    let usual = scheme == "https" ? 443 : 80
    if let p = u.port, p < 1 || p > 65535 { return nil }
    return "\(scheme)://\(host)" + (u.port.map { $0 == usual ? "" : ":\($0)" } ?? "")
}

/// Another computer on the account.
struct AccountDevice: Identifiable, Hashable {
    let id: String, key: Data, name: String, online: Bool, canHost: Bool, own: Bool
    /// Whether it lets this Mac control it. Nil from a server that does not know. Only for display: that Mac decides itself.
    let allowsMe: Bool?
    /// `ready`, `needs_setup` or `off`.
    let hostState: String?
    /// It waits for this Mac's answer, or this Mac for its answer, or it said no.
    let asksMe: Bool, asked: Bool, declined: Bool

    /// Nil unless the ID belongs to the key.
    init?(_ m: [String: Any]) {
        guard let id = m["device"] as? String, let k = (m["key"] as? String).flatMap(fromBase64url).flatMap(pointFromSPKI), deviceID(k) == id else { return nil }
        self.id = id; key = k
        name = cleanName(m["name"] as? String ?? "")
        online = m["online"] as? Bool ?? false; canHost = m["can_host"] as? Bool ?? false; own = m["own"] as? Bool ?? false
        allowsMe = m["allows_me"] as? Bool; hostState = m["host_state"] as? String
        asksMe = m["asks_me"] as? Bool ?? false; asked = m["asked"] as? Bool ?? false; declined = m["ask_declined"] as? Bool ?? false
    }
}

/// Receives the browser's answer on a loopback port. Only a request with the right `state` counts.
final class CodeCatcher {
    private let listener: NWListener, state: String
    private var open: [ObjectIdentifier: NWConnection] = [:]
    private var done: ((Result<String, Error>) -> Void)?
    private var ready: ((UInt16) -> Void)?

    init(state: String, ready: @escaping (UInt16) -> Void, done: @escaping (Result<String, Error>) -> Void) throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        self.state = state; self.ready = ready; self.done = done
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .ready = s, let port = self.listener.port?.rawValue { self.ready?(port); self.ready = nil }
            if case .failed(let e) = s { self.finish(.failure(e)) }
        }
        listener.start(queue: .main)
    }

    func stop() { done = nil; ready = nil; listener.cancel(); open.values.forEach { $0.cancel() }; open = [:] }

    private func finish(_ r: Result<String, Error>) { let d = done; done = nil; listener.cancel(); d?(r) }

    private func accept(_ c: NWConnection) {
        guard open.count < 16 else { return c.cancel() }
        let id = ObjectIdentifier(c)
        open[id] = c
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.open.removeValue(forKey: id)?.cancel() }
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ before: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] d, _, over, e in
            guard let self, let d, e == nil else { return c.cancel() }
            let all = before + d
            if let end = all.range(of: Data("\r\n".utf8)) { return self.answer(c, String(decoding: all[..<end.lowerBound], as: UTF8.self)) }
            if over || all.count > 8192 { return c.cancel() }
            self.read(c, all)
        }
    }

    private func answer(_ c: NWConnection, _ line: String) {
        let parts = line.split(separator: " ")
        func reply(_ status: String, _ title: String, _ text: String, ok: Bool = false) {
            let html = signInPage(title, text, ok: ok)
            let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
            c.send(content: Data((head + html).utf8), contentContext: .finalMessage, completion: .contentProcessed { _ in })
        }
        guard parts.count == 3, parts[0] == "GET", let u = URLComponents(string: String(parts[1])), u.path == "/callback" else { return reply("404 Not Found", "Nothing here", "Go back to Nubo Dock.") }
        func value(_ n: String) -> String? { let v = (u.queryItems ?? []).filter { $0.name == n }; return v.count == 1 ? v[0].value : nil }
        guard done != nil, value("state") == state else { return reply("400 Bad Request", "Sign-in expired", "This sign-in is no longer active. Go back to Nubo Dock and try again.") }
        if let code = value("code"), !code.isEmpty {
            reply("200 OK", "You're signed in", "Go back to Nubo Dock. You can close this tab.", ok: true)
            finish(.success(code))
        } else {
            reply("200 OK", "Sign-in cancelled", "Go back to Nubo Dock to try again.")
            finish(.failure(Failure("Sign-in was cancelled.")))
        }
    }
}

/// What the service answered, as its own code.
struct Refusal: Error { let code: String }

/// The address, if it is safe to show.
func shownEmail(_ s: String?) -> String? {
    guard let s, s.utf8.count <= 254, s.split(separator: "@", omittingEmptySubsequences: false).filter({ !$0.isEmpty }).count == 2, s.filter({ $0 == "@" }).count == 1 else { return nil }
    let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .unassigned, .privateUse, .surrogate]
    return s.unicodeScalars.contains { hidden.contains($0.properties.generalCategory) } ? nil : s
}
/// Neither is known after signing in with an older app, and the email not with an older server.
func signedInLine(email: String?, provider: String?) -> String {
    let p = ["google": "Google", "microsoft": "Microsoft"][provider ?? ""]
    if let email { return "Signed in as \(email)" + (p.map { " (\($0))" } ?? "") }
    return "Signed in" + (p.map { " with \($0)" } ?? "")
}

final class Account: NSObject, URLSessionWebSocketDelegate {
    enum State: Equatable {
        case signedOut, signingIn, connecting, online
        /// Trying again by itself.
        case waiting
        /// Not trying again until the user acts.
        case stopped
    }
    let origin: String
    private let trust: Trust
    private(set) var state = State.signedOut
    /// Why it is not online, in words for the user.
    private(set) var problem = ""
    private(set) var devices: [AccountDevice] = []
    /// `devices` came from the server on this connection.
    private(set) var listed = false
    var onChange: () -> Void = {}
    /// Devices that the account removed. Drop them from the trusted lists.
    var onRevoked: ([String]) -> Void = { _ in }
    /// The server takes no sign-in with this Mac's key any more: it was removed, or belongs to another user. Gets the provider
    /// when that came out while signing in.
    var onKeyRefused: (_ provider: String?) -> Void = { _ in }
    /// Whether this Mac is registered. Kept between launches.
    var onSignedIn: (Bool) -> Void = { _ in }
    /// Which account it was, to show to the user.
    var onEnrolled: (_ provider: String, _ email: String?) -> Void = { _, _ in }
    /// Session offers and refusals.
    var onPush: ([String: Any]) -> Void = { _ in }

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false; c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 15
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()
    private var catcher: CodeCatcher?, attempt = 0
    private var socket: URLSessionWebSocketTask?
    private var retry = rd_Retry(), again: DispatchWorkItem?, alive: Timer?, answered = true
    private var next = 0, calls: [Int: (Result<[String: Any], Refusal>) -> Void] = [:]
    private var listing = false, listAgain = false, leaving = false
    private var network: NWPathMonitor?, hadNetwork = true, path: [String]?

    init(origin: String, trust: Trust) {
        self.origin = origin; self.trust = trust
        super.init()
        rd_retry_start(&retry)
    }

    private func set(_ s: State, _ why: String = "") { state = s; problem = why; if s != .online { devices = []; listed = false }; onChange() }

    // Signing in

    /// `open` shows a page in the browser.
    func signIn(provider: String, timeout: Double = 300, open: @escaping (URL) -> Void) {
        disconnect()
        attempt += 1
        let mine = attempt, verifier = randomToken(), state = randomToken()
        func fail(_ why: String) { if mine == attempt { stopCatching(); set(.signedOut, why) } }
        set(.signingIn)
        do {
            catcher = try CodeCatcher(state: state, ready: { [weak self] port in
                guard let self, mine == self.attempt, var u = URLComponents(string: self.origin + "/v1/auth/start") else { return }
                u.queryItems = [.init(name: "provider", value: provider), .init(name: "code_challenge", value: codeChallenge(verifier)), .init(name: "state", value: state), .init(name: "redirect_uri", value: "http://127.0.0.1:\(port)/callback")]
                if let url = u.url { open(url) }
            }, done: { [weak self] r in
                guard let self, mine == self.attempt else { return }
                switch r {
                case .failure(let e): fail(e.localizedDescription)
                case .success(let code): self.enroll(code, verifier) { why, code, email in
                    guard mine == self.attempt else { return }
                    if let why {
                        fail(why)
                        if code == "revoked" || code == "key_in_use" { self.onKeyRefused(provider) }
                        return
                    }
                    self.stopCatching()
                    self.onEnrolled(provider, email)
                    self.onSignedIn(true)
                    self.connect()
                }
                }
            })
        } catch { return fail("Sign-in could not start: \(error.localizedDescription)") }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in if self?.state == .signingIn { fail("Sign-in took too long. Try again.") } }
    }

    func cancelSignIn() { if state == .signingIn { attempt += 1; stopCatching(); set(.signedOut) } }
    /// The browser may still be reading its page.
    private func stopCatching() { let c = catcher; catcher = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 2) { c?.stop() } }

    private func enroll(_ code: String, _ verifier: String, done: @escaping (_ why: String?, _ code: String?, _ email: String?) -> Void) {
        var name = computerName()
        while name.utf16.count > 64 { name.removeLast() }
        var r = URLRequest(url: URL(string: origin + "/v1/devices")!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let sig = try trust.identity.sign("rd-enroll-v1\0\(origin)\0\(code)")
            r.httpBody = try JSONSerialization.data(withJSONObject: ["code": code, "code_verifier": verifier, "public_key": base64url(trust.identity.spki), "name": name, "platform": "macos", "can_host": true, "sig": base64url(sig)] as [String: Any])
        } catch { return done(error.localizedDescription, nil, nil) }
        let id = trust.identity.id
        session.dataTask(with: r) { d, response, e in
            if let e { return done("The server did not answer: \(e.localizedDescription)", nil, nil) }
            let m = d.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if (response as? HTTPURLResponse)?.statusCode == 200, m?["device"] as? String == id { return done(nil, nil, shownEmail(m?["email"] as? String)) }
            let code = m?["error"] as? String ?? "http \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            done(Self.explain(code), code, nil)
        }.resume()
    }

    static func explain(_ code: String) -> String {
        switch code {
        case "revoked": return "This Mac was removed from an account on this server, and its key can't be used there again."
        case "key_in_use": return "This Mac is already registered to another account on this server."
        case "too_many_devices": return "The account has too many devices."
        case "rate_limited": return "Too many tries. Wait a minute and try again."
        case "not_found": return "The server does not know that device."
        case "no_server": return "This Mac is not connected to the server."
        case "no_answer": return "The server did not answer."
        default: return "The server refused (\(code.prefix(40)))."
        }
    }

    // The control channel

    func connect() {
        again?.cancel(); again = nil
        socket?.cancel(); socket = nil
        watchNetwork()
        set(.connecting)
        let t = session.webSocketTask(with: URL(string: "ws" + origin.dropFirst(4) + "/v1/ws")!)
        t.maximumMessageSize = 1 << 20
        socket = t
        t.resume()
        receive(t)
        // The service must finish greeting soon.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak t] in if let self, let t, self.socket === t, self.state == .connecting { self.ended(t, 0) } }
    }

    /// Takes this Mac out of the lists, without removing it for good, and stops.
    func signOut(done: @escaping () -> Void) {
        guard state == .online else { disconnect(); return done() }
        var over = false
        leaving = true
        let end = { [weak self] in if !over { over = true; self?.disconnect(); done() } }
        call("device.leave") { _ in end() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: end)
    }

    /// Stops until `connect` or `signIn`. Direct connections are not affected.
    func disconnect() {
        attempt += 1
        leaving = false
        stopCatching()
        again?.cancel(); again = nil
        alive?.invalidate(); alive = nil
        network?.cancel(); network = nil
        let s = socket; socket = nil
        s?.cancel(with: .goingAway, reason: nil)
        failCalls()
        set(.signedOut)
    }

    private func failCalls() { let c = calls; calls = [:]; listing = false; listAgain = false; c.values.forEach { $0(.failure(Refusal(code: "no_server"))) } }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self, weak t] r in
            guard let self, let t, self.socket === t else { return }
            switch r {
            case .failure: self.ended(t, t.closeCode.rawValue)
            case .success(.string(let s)):
                guard let m = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return self.ended(t, 0) }
                self.handle(t, m)
                self.receive(t)
            case .success: self.ended(t, 0)
            }
        }
    }

    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didCloseWith c: URLSessionWebSocketTask.CloseCode, reason: Data?) { ended(t, c.rawValue) }
    /// An address that signatures are made for must not send them elsewhere.
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    private func ended(_ t: URLSessionWebSocketTask, _ code: Int) {
        guard socket === t else { return }
        socket = nil
        t.cancel()
        alive?.invalidate(); alive = nil
        failCalls()
        // The server's goodbye after signing out.
        if leaving { return disconnect() }
        let ms = rd_retry_closed(&retry, UInt32(clamping: code), nowUs(), UInt32.random(in: 0...UInt32.max))
        guard ms > 0 else {
            network?.cancel(); network = nil
            switch code {
            case 4000: return set(.stopped, "Another copy of the app with this Mac's key took over the server connection.")
            case 4003:
                onSignedIn(false)
                set(.signedOut, "This Mac was removed from the account. Sign in to add it again.")
                return onKeyRefused(nil)
            default: onSignedIn(false); return set(.signedOut, "The server does not know this Mac. Sign in again.")
            }
        }
        set(.waiting, "The server cannot be reached. Trying again by itself.")
        let w = DispatchWorkItem { [weak self] in self?.connect() }
        again = w
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(ms)), execute: w)
    }

    /// The connection may be dead without notice, such as after sleep or a change of network.
    func refresh() { if [.online, .waiting, .connecting].contains(state) { connect() } }

    /// Connects at once when the network comes back or is another one.
    private func watchNetwork() {
        if network != nil { return }
        let n = NWPathMonitor()
        n.pathUpdateHandler = { [weak self] p in
            guard let self else { return }
            let has = p.status == .satisfied
            let now = has ? p.availableInterfaces.prefix(1).map(\.name) + p.gateways.map { "\($0)" } : []
            if has && self.path != now && (self.path != nil || !self.hadNetwork) { self.refresh() }
            if has { self.path = now }
            self.hadNetwork = has
        }
        n.start(queue: .main)
        network = n
    }

    private func write(_ m: [String: Any]) {
        guard let socket, let d = try? JSONSerialization.data(withJSONObject: m) else { return }
        socket.send(.string(String(decoding: d, as: UTF8.self))) { _ in }
    }

    private func handle(_ t: URLSessionWebSocketTask, _ m: [String: Any]) {
        let type = m["type"] as? String
        if state == .connecting {
            if type == "challenge", let nonce = m["nonce"] as? String, (16...128).contains(nonce.utf8.count), fromBase64url(nonce) != nil {
                guard let sig = try? trust.identity.sign("rd-ws-auth-v1\0\(origin)\0\(nonce)") else { return ended(t, 0) }
                return write(["type": "auth", "device": trust.identity.id, "sig": base64url(sig)])
            }
            guard type == "ready", m["device"] as? String == trust.identity.id else { return ended(t, 0) }
            rd_retry_ready(&retry, nowUs())
            onRevoked(m["revoked"] as? [String] ?? [])
            set(.online)
            keepAlive(t)
            return list()
        }
        switch type {
        case "ok", "error":
            guard let id = m["id"] as? Int, let f = calls.removeValue(forKey: id) else { return }
            f(type == "ok" ? .success(m) : .failure(Refusal(code: m["error"] as? String ?? "internal")))
        case "devices.changed": list()
        case "device.revoked": if let d = m["device"] as? String { onRevoked([d]) }
        default: onPush(m)
        }
    }

    /// Notices a dead connection, such as after sleep.
    private func keepAlive(_ t: URLSessionWebSocketTask) {
        answered = true
        alive?.invalidate()
        alive = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self, weak t] _ in
            guard let self, let t, self.socket === t else { return }
            guard self.answered else { return self.ended(t, 0) }
            self.answered = false
            t.sendPing { [weak self, weak t] e in DispatchQueue.main.async { if let self, let t, self.socket === t, e == nil { self.answered = true } } }
        }
        alive?.tolerance = 3
    }

    func request(_ type: String, _ fields: [String: Any] = [:], done: @escaping (Result<[String: Any], Error>) -> Void) {
        call(type, fields) { r in done(r.mapError { Failure(Self.explain($0.code)) }) }
    }

    func call(_ type: String, _ fields: [String: Any] = [:], done: @escaping (Result<[String: Any], Refusal>) -> Void) {
        guard state == .online else { return done(.failure(Refusal(code: "no_server"))) }
        next += 1
        let id = next
        calls[id] = done
        write(fields.merging(["id": id, "type": type]) { $1 })
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.calls.removeValue(forKey: id)?(.failure(Refusal(code: "no_answer"))) }
    }

    /// Changes that come while a list is on its way cause one more, not many.
    func list() {
        guard state == .online else { return }
        if listing { listAgain = true; return }
        listing = true
        request("devices.list") { [weak self] r in
            guard let self else { return }
            self.listing = false
            if case .success(let m) = r {
                self.devices = (m["devices"] as? [[String: Any]] ?? []).compactMap(AccountDevice.init).filter { $0.id != self.trust.identity.id }
                self.listed = true
                self.onChange()
            }
            if self.listAgain { self.listAgain = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in if self?.state == .online { self?.list() } } }
        }
    }

    func revoke(_ device: String, done: @escaping (String?) -> Void) {
        request("device.revoke", ["device": device]) { r in if case .failure(let e) = r { done(e.localizedDescription) } else { done(nil) } }
    }
}

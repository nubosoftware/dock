// Who may control whom among the Macs of one account. This Mac's own list of keys decides who may control it. What the server
// says about the others is only shown: they decide for themselves. On the main thread.
import Foundation

final class Access {
    struct Row: Identifiable, Equatable {
        enum Action: Equatable { case connect, setupThere, ask, asked, declined, none }
        let id: String, key: Data, name: String
        /// Reachable through the server, or on this network.
        var online: Bool, nearby: Bool
        /// It may control this Mac.
        var allowed: Bool
        /// Waits for an answer here.
        var asksMe: Bool
        /// For this Mac to control it.
        var action: Action
        /// Neither allowed nor used before. A hacked server could show a false Mac under a known name, and this makes it stand out.
        var isNew: Bool
        /// In the account now. Otherwise it is only in this Mac's own list.
        var listed: Bool
    }
    typealias Send = (_ type: String, _ fields: [String: Any], _ done: @escaping (Result<[String: Any], Refusal>) -> Void) -> Void

    private let trust: Trust, send: Send
    private(set) var rows: [Row] = []
    /// The server cannot pass on questions or tell who allows whom.
    private(set) var oldServer = false
    private(set) var problem = ""
    private var devices: [AccountDevice]?, nearby = Set<String>(), state = "off", published: String?
    /// Said no when this Mac connected, although the server shows that they allow it.
    private var refused = Set<String>(), again: Timer?
    /// The user signed out on this Mac: no other Mac is shown or let in until signing in again. The switches are kept.
    /// Not for a server that is away or forgot this Mac, because it must not be able to cut off a Mac that nobody is at.
    var signedOut = false { didSet { if signedOut != oldValue { build() } } }
    /// Whether other Macs may connect to this one now.
    var shares: Bool { !signedOut && !trust.viewers.isEmpty }
    /// The rows changed, or the list of who may control this Mac.
    var onChange: () -> Void = {}
    /// Ask the server for the list again.
    var onStale: () -> Void = {}
    /// End the sessions of these keys.
    var onRemoved: ([Data]) -> Void = { _ in }

    init(trust: Trust, send: @escaping Send) { self.trust = trust; self.send = send; build() }

    // What is known

    /// The account's list, or nil while the server is not connected.
    func heard(_ list: [AccountDevice]?) {
        if list == nil { published = nil }
        var seen = Set<String>()
        devices = list?.filter { $0.own && seen.insert($0.id).inserted }
        if let devices, !devices.isEmpty {
            oldServer = devices.allSatisfy { $0.allowsMe == nil }
            // An older server does not say who allows this Mac, so the ones known before stay.
            if !oldServer { trust.heard(hosts: devices.filter { $0.allowsMe == true }.map { Device(key: $0.key, name: $0.name, allows: true) }) }
        }
        // Until it takes back what the server shows, or answers the question.
        for d in devices ?? [] where d.allowsMe != true || (!d.asked && rows.contains { $0.id == d.id && $0.action == .asked }) { refused.remove(d.id) }
        build()
        publish()
    }
    /// It answered that it does not allow this Mac. Offers to ask.
    func wasRefused(_ id: String) { refused.insert(id); build() }
    func found(_ ids: Set<String>) { if ids != nearby { nearby = ids; build() } }

    private func build() {
        let hosts = Set(trust.hosts.filter { $0.allows != false }.map(\.id)), viewers = Set(trust.viewers.map(\.id))
        // The name stored with a key, not what the server calls it now.
        let known = Dictionary((trust.viewers + trust.hosts.filter(\.isUsed)).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        var out = (devices ?? []).map { d -> Row in
            let allows = (d.allowsMe ?? hosts.contains(d.id)) && !refused.contains(d.id)
            let action: Row.Action = allows ? (d.hostState == "needs_setup" ? .setupThere : .connect) : !d.canHost || d.allowsMe == nil ? .none : d.asked ? .asked : d.declined ? .declined : .ask
            return Row(id: d.id, key: d.key, name: known[d.id] ?? d.name, online: d.online, nearby: nearby.contains(d.id), allowed: viewers.contains(d.id), asksMe: d.asksMe && !viewers.contains(d.id), action: action, isNew: known[d.id] == nil, listed: true)
        }
        // Whoever may control this Mac is always shown, also when it signed out or the server is away. Hosts only while the server is away.
        for d in trust.viewers + (devices == nil ? trust.hosts.filter { $0.allows != false } : []) where !out.contains(where: { $0.id == d.id }) {
            out.append(Row(id: d.id, key: d.key, name: d.name, online: false, nearby: nearby.contains(d.id), allowed: viewers.contains(d.id), asksMe: false, action: devices == nil && hosts.contains(d.id) ? .connect : .none, isNew: false, listed: false))
        }
        if signedOut { out = [] }
        out.sort { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        if out != rows { rows = out }
        // The server says nothing when a no runs out after 10 minutes, or a question after 7 days.
        again?.invalidate(); again = nil
        let wait = out.contains { $0.action == .declined } ? 60.0 : out.contains { $0.action == .asked || $0.asksMe } ? 3600 : 0
        if devices != nil && wait > 0 { again = Timer.scheduledTimer(withTimeInterval: wait, repeats: true) { [weak self] _ in self?.onStale() }; again?.tolerance = wait / 10 }
        onChange()
    }

    // Who may control this Mac

    /// The user's click on this Mac is what gives access. The key was checked against the device ID when the list came.
    func allow(_ id: String, _ on: Bool) {
        guard let r = rows.first(where: { $0.id == id }) else { return }
        problem = ""
        do {
            if on { if trust.viewer(r.key) == nil { try trust.add(viewer: Device(key: r.key, name: r.name)) } } else { try trust.removeViewer(r.key); onRemoved([r.key]) }
        } catch { problem = error.localizedDescription }
        build()
        publish()
    }

    /// The account removed these.
    func revoked(_ ids: [String]) {
        let keys = trust.revoke(ids)
        if keys.isEmpty { return }
        onRemoved(keys)
        build()
    }

    /// `ready`, `needs_setup` or `off`.
    func setState(_ s: String) { state = s; publish() }

    /// Tells the others what they may expect, once per connection and at each change.
    func publish() {
        guard let devices else { return }
        // The server drops those that are signed out, so when one comes back this is different and goes out again.
        let ids = trust.viewers.map(\.id).filter { id in devices.contains { $0.id == id } }.sorted(), now = state + ids.joined()
        guard now != published else { return }
        published = now
        send("access.publish", ["state": state, "viewers": ids]) { [weak self] r in
            // Too many changes at once, or no answer. An older server says `bad_request`, and asking again would not help.
            // This Mac gets no notice of its own change, which may have answered a question.
            if case .success = r { self?.onStale() }
            if let self, case .failure(let e) = r, e.code != "bad_request", self.published == now {
                self.published = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.publish() }
            }
        }
    }

    // Asking

    func ask(_ id: String) { request("access.ask", ["host": id]) }
    func cancel(_ id: String) { request("access.cancel", ["host": id]) }
    func decline(_ id: String) { request("access.decline", ["device": id]) }
    /// The server's new list shows the result.
    private func request(_ type: String, _ f: [String: Any]) {
        problem = ""
        send(type, f) { [weak self] r in
            guard let self, case .failure(let e) = r else { return }
            self.problem = e.code == "rate_limited" ? "It said no a moment ago. Ask again later." : Account.explain(e.code)
            self.onChange()
        }
        onChange()
    }
}

// The app: what the window shows, sharing this Mac, and controlling another one.
import AppKit
import ApplicationServices
import Network
import SwiftUI

struct Found: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    /// The device ID a sharing Mac announces. Only a hint: the connection checks the key.
    let device: String?
    var id: String { "\(name) \(endpoint)" }
}

/// What macOS must allow before this Mac can be controlled.
enum Permission: String {
    case screen = "Screen & System Audio Recording", control = "Accessibility"
    var given: Bool { self == .screen ? CGPreflightScreenCaptureAccess() : AXIsProcessTrusted() }
    static var missing: [Permission] { [.screen, .control].filter { !$0.given } }
}

final class Model: ObservableObject {
    let name = computerName()
    @Published var rows: [Access.Row] = []
    @Published var needs: [Permission] = []
    @Published var askedForScreen = false
    @Published var advanced = false
    @Published var sharing = false
    @Published var hostStatus = ""
    @Published var nearby: [Found] = [] { didSet { access?.found(Set(nearby.compactMap(\.device))) } }
    @Published var viewStatus = ""
    @Published var viewFailed = false
    @Published var connecting = false
    /// Waiting for the user to confirm.
    @Published var removing: Access.Row?
    /// `build.sh` can set the first one.
    @Published var server = UserDefaults.standard.string(forKey: "server") ?? builtInServer
    static let builtInServer = Bundle.main.object(forInfoDictionaryKey: "NuboDockServer") as? String ?? ""
    @Published var accountState = Account.State.signedOut
    @Published var accountStatus = ""
    /// Which account this Mac is signed in with, kept between launches because the server does not know the email.
    @Published private var accountEmail = UserDefaults.standard.string(forKey: "accountEmail")
    @Published private var accountProvider = UserDefaults.standard.string(forKey: "accountProvider")
    @Published private var accessProblem = ""
    private var account: Account?, access: Access?
    /// The Mac on screen.
    private var viewing: Data?
    private(set) var trust: Trust?
    private var host: Host?
    private var browsers: [NWBrowser] = []
    @Published var alwaysRelay = UserDefaults.standard.bool(forKey: "alwaysRelay") { didSet { UserDefaults.standard.set(alwaysRelay, forKey: "alwaysRelay") } }
    private var relayHost: RelayHost?
    @Published private var connector: Connector?
    @Published var clipNote = ""
    /// Files being copied, on the way in or out.
    @Published var fileProgress: String?
    private weak var shownViewer: Viewer?
    func stopFiles() { host?.stopFiles(); shownViewer?.stopFiles() }
    /// Opens at login and stays awake on power, so that this Mac can be reached when nobody is there.
    @Published var unattended = UserDefaults.standard.bool(forKey: "unattended")
    @Published var unattendedStatus = ""
    @Published var connectedViewer: String?
    private let awake = Awake()
    private var window: NSWindow?
    private var closer: WindowCloser?, route = ""
    private var permissionCheck: Timer?, asking = Set<String>(), renewed = false
    /// Another Mac asks for access.
    var onAsk: () -> Void = {}

    func open() {
        if trust != nil { return }
        do { use(try Trust(vault: KeychainVault())) } catch { return fail(error.localizedDescription) }
        browse(serviceType) { [weak self] in self?.nearby = $0 }
        if UserDefaults.standard.bool(forKey: "signedIn"), let a = makeAccount() { a.connect() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.account?.refresh() }
        if unattended && !LoginItem.on { unattendedStatus = LoginItem.waits ? "Allow Nubo Dock under General > Login Items & Extensions." : "It no longer opens at login. Turn this off and on again." }
    }

    private func use(_ t: Trust) {
        trust = t
        relayHost = RelayHost(trust: t)
        relayHost?.host = { [weak self] in self?.host }
        let a = Access(trust: t) { [weak self] type, fields, done in
            guard let account = self?.account else { return done(.failure(Refusal(code: "no_server"))) }
            account.call(type, fields, done: done)
        }
        a.onChange = { [weak self] in self?.changed() }
        a.onRemoved = { [weak self] in $0.forEach { self?.host?.dismiss($0) } }
        a.onStale = { [weak self] in self?.account?.list() }
        access = a
        changed()
    }

    private func changed() {
        guard let access else { return }
        rows = access.rows; accessProblem = access.problem
        let now = Set(rows.filter(\.asksMe).map(\.id)), new = !now.subtracting(asking).isEmpty
        asking = now
        if new { onAsk() }
        share()
    }

    // What the window says

    var myKey: String { trust.map { shortKey($0.identity.publicKey) } ?? "" }
    var signedOut: Bool { accountState == .signedOut || accountState == .signingIn }
    /// Without one built in, the first sign-in has to name it.
    var asksServer: Bool { Self.builtInServer.isEmpty && UserDefaults.standard.string(forKey: "server") == nil }
    var serverLine: String {
        switch accountState {
        case .signedOut, .signingIn: return "Not signed in"
        case .connecting: return "Connecting…"
        case .online: return signedInLine(email: accountEmail, provider: accountProvider)
        case .waiting, .stopped: return "Not connected to the server"
        }
    }
    var notes: [String] {
        [accountStatus, accessProblem, access?.oldServer == true ? "The server has to be updated before Macs can ask each other for access." : "",
         sharing || needs.isEmpty && access?.rows.contains(where: \.allowed) != true ? "" : hostStatus, clipNote,
         sharing || connector != nil ? clipboardProblem() ?? "" : ""].filter { !$0.isEmpty }
    }
    func detail(_ r: Access.Row) -> String {
        let place = r.online ? "Online" : r.nearby ? "On this network" : r.listed ? "Offline" : accountState == .online ? "Signed out" : "Not found"
        let more: String?
        switch r.action {
        case .setupThere: more = "Needs setup there"
        case .asked: more = "Asked"
        case .declined: more = "Said no"
        case .connect, .ask, .none: more = nil
        }
        return [r.isNew ? "New" : nil, place, more].compactMap { $0 }.joined(separator: " · ")
    }
    /// Without the server, a direct connection is worth a try.
    func reachable(_ r: Access.Row) -> Bool { r.online || r.nearby || accountState != .online }

    // Who may control whom

    func allow(_ r: Access.Row, _ on: Bool) { access?.allow(r.id, on) }
    func decline(_ r: Access.Row) { access?.decline(r.id) }
    func ask(_ r: Access.Row) { access?.ask(r.id) }
    func cancelAsk(_ r: Access.Row) { access?.cancel(r.id) }
    func remove(_ r: Access.Row) { account?.revoke(r.id) { [weak self] why in if let why { self?.accountStatus = why } } }

    private func browse(_ type: String, _ update: @escaping ([Found]) -> Void) {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { results, _ in
            update(results.compactMap { r -> Found? in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                var device: String?
                if case .bonjour(let text) = r.metadata { device = text["id"] }
                return Found(name: name, endpoint: r.endpoint, device: device)
            }.sorted { $0.name < $1.name })
        }
        b.start(queue: .main)
        browsers.append(b)
    }

    // The account

    private func makeAccount() -> Account? {
        guard let trust else { return nil }
        guard let origin = serverOrigin(server) else { accountStatus = "Write the server as https://remote.example.com."; return nil }
        if let account, account.origin == origin { return account }
        account?.onChange = {}; account?.disconnect()
        if let old = UserDefaults.standard.string(forKey: "server"), old != origin { UserDefaults.standard.set(false, forKey: "newKey") }
        UserDefaults.standard.set(origin, forKey: "server")
        server = origin
        let a = Account(origin: origin, trust: trust)
        a.onChange = { [weak self, weak a] in
            guard let self, let a, self.account === a else { return }
            self.accountState = a.state; self.accountStatus = a.problem
            self.access?.heard(a.listed ? a.devices : nil)
        }
        a.onSignedIn = { [weak self] on in
            UserDefaults.standard.set(on, forKey: "signedIn")
            if !on { self?.remember(nil, nil) }
        }
        a.onEnrolled = { [weak self] in self?.remember($0, $1) }
        a.onRevoked = { [weak self] ids in
            guard let self else { return }
            self.access?.revoked(ids)
            if let viewing = self.viewing, ids.contains(deviceID(viewing)) { self.connector?.cancel() }
        }
        a.onKeyRefused = { [weak self] provider in
            UserDefaults.standard.set(true, forKey: "newKey")
            // Once for each click, so that a strange server cannot keep it going.
            if let self, let provider, !self.renewed { DispatchQueue.main.async { self.startSignIn(provider) } }
        }
        a.onPush = { [weak self, weak a] m in
            guard let self, let a else { return }
            switch m["type"] as? String {
            case "session.offer": self.relayHost?.offer(m, account: a)
            case "session.rejected": self.connector?.rejected(m)
            // Each ignores the sessions it does not know.
            case "session.signal": self.connector?.signal(m); self.relayHost?.signal(m)
            default: break
            }
        }
        account = a
        return a
    }

    private func remember(_ provider: String?, _ email: String?) {
        accountProvider = provider; accountEmail = email
        UserDefaults.standard.set(provider, forKey: "accountProvider"); UserDefaults.standard.set(email, forKey: "accountEmail")
    }

    func signIn(_ provider: String) { renewed = false; startSignIn(provider) }
    private func startSignIn(_ provider: String) {
        // The server never takes back a key that was removed. Only a click on signing in gets here.
        if UserDefaults.standard.bool(forKey: "newKey") {
            do { try newKey() } catch { return accountStatus = error.localizedDescription }
        }
        makeAccount()?.signIn(provider: provider) { NSWorkspace.shared.open($0) }
    }
    private func newKey() throws {
        let t = try Trust.renewed(vault: KeychainVault())
        renewed = true
        UserDefaults.standard.set(false, forKey: "newKey")
        connector?.cancel()
        account?.onChange = {}; account?.disconnect(); account = nil
        stopSharing()
        use(t)
    }
    func cancelSignIn() { account?.cancelSignIn() }
    func reconnect() { account?.connect() }
    func signOut() {
        UserDefaults.standard.set(false, forKey: "signedIn")
        account?.signOut { [weak self] in self?.remember(nil, nil); self?.accountStatus = "Signed out. Macs that are switched on can still control this one on the same network." }
    }

    // Sharing this Mac: always while another Mac may control it

    private func share() {
        guard let trust, let access else { return }
        needs = trust.viewers.isEmpty ? [] : Permission.missing
        if trust.viewers.isEmpty { stopSharing() } else if needs.isEmpty && host == nil { startSharing(trust) }
        access.setState(host != nil ? "ready" : needs.isEmpty ? "off" : "needs_setup")
        if needs.isEmpty { permissionCheck?.invalidate(); permissionCheck = nil } else if permissionCheck == nil {
            permissionCheck = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in if let self, Permission.missing != self.needs { self.share() } }
            permissionCheck?.tolerance = 1
        }
    }

    func allowInSettings(_ p: Permission) {
        // Asking puts the app on the list there.
        if p == .screen { CGRequestScreenCaptureAccess(); askedForScreen = true } else { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary) }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(p == .screen ? "ScreenCapture" : "Accessibility")")!)
    }
    /// macOS tells a running app about Screen Recording only after a restart.
    func reopen() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$1\"", "\(getpid())", Bundle.main.bundlePath]
        do { try p.run(); NSApp.terminate(nil) } catch { fail(error.localizedDescription) }
    }

    private func startSharing(_ trust: Trust) {
        var o = Host.Options(identity: trust.identity, trusted: { trust.viewer($0)?.name }, port: sharingPort)
        o.clipboard = .general
        let h = Host(o)
        h.onFiles = { [weak self] s in DispatchQueue.main.async { self?.fileProgress = s } }
        h.onClipSkip = { [weak self] s in DispatchQueue.main.async { self?.clipNote = s } }
        h.onStatus = { [weak self, weak h] s in DispatchQueue.main.async { if let self, self.host === h { self.hostStatus = s } } }
        h.onViewer = { [weak self] name in
            DispatchQueue.main.async {
                self?.connectedViewer = name
                self?.awake.session(name != nil)
            }
        }
        do { try h.start(); host = h; sharing = true; awake.stayAwake(unattended) } catch { hostStatus = "Other Macs cannot connect: \(error.localizedDescription)" }
    }

    func setUnattended(_ on: Bool) {
        do {
            try LoginItem.set(on)
            unattended = on
            UserDefaults.standard.set(on, forKey: "unattended")
            unattendedStatus = on && LoginItem.waits ? "Allow Nubo Dock under General > Login Items & Extensions." : ""
        } catch { unattendedStatus = "macOS did not change it: \(error.localizedDescription)" }
        awake.stayAwake(unattended && sharing)
    }

    func disconnectViewer() { host?.disconnect() }

    private func stopSharing() {
        guard host != nil else { return }
        awake.stayAwake(false)
        relayHost?.stop()
        host?.stop(); host = nil
        sharing = false; hostStatus = ""
    }

    // Controlling another Mac

    private func fail(_ why: String) { viewStatus = why; viewFailed = !why.isEmpty }

    func connect(_ r: Access.Row) { connect(trust?.hosts.first { $0.key == r.key } ?? Device(key: r.key, name: r.name)) }
    private func connect(_ d: Device) {
        connector?.onEnd = { _ in }; connector?.cancel(); connector = nil
        window?.delegate = nil; window?.close(); window = nil
        guard let trust else { return }
        connecting = true; viewFailed = false
        let direct = { [weak self] () -> NWEndpoint? in
            if let e = self?.nearby.first(where: { $0.device == d.id })?.endpoint { return e }
            guard let a = d.address, let port = NWEndpoint.Port(rawValue: d.port ?? sharingPort) else { return nil }
            return .hostPort(host: NWEndpoint.Host(a), port: port)
        }
        let c = Connector(to: d, direct: direct, trust: trust, account: account, alwaysRelay: alwaysRelay)
        connector = c; viewing = d.key
        // `shown` stays on screen, dimmed, until a new view is connected. Racing paths each have a view in `views`.
        var views: [RemoteView] = [], shown: RemoteView?
        let board = NSPasteboard.general
        clipNote = ""
        c.prepare = { [weak self] v in
            v.board = board
            if let old = shown?.viewer { v.clipSeen = old.lastClipSeen() }
            v.onFiles = { [weak v] s in DispatchQueue.main.async { if let self, let v, self.shownViewer === v { self.fileProgress = s; self.window?.subtitle = s ?? self.route } } }
            v.onClipSkip = { s in DispatchQueue.main.async { self?.clipSkipped(s) } }
            views = Array(views.suffix(2)) + [RemoteView(viewer: v)]
        }
        c.onLost = { [weak self] why in shown?.lost(); self?.viewStatus = "\(why) Reconnecting…" }
        c.onStatus = { [weak self] in self?.viewStatus = $0 }
        c.onConnected = { [weak self, weak c] v, route in
            guard let self, let c, self.connector === c, let view = views.first(where: { $0.viewer === v }) else { return }
            views = []
            self.trust?.used(d.key); shown = view; self.show(view, d.name, route)
        }
        c.onEnd = { [weak self, weak c] why in
            guard let self, let c, self.connector === c else { return }
            self.connecting = false
            self.fail(why)
            if c.notAllowed { self.access?.wasRefused(d.id) }
            self.connector = nil; self.viewing = nil
            views = []; shown = nil
            self.window?.delegate = nil
            self.window?.close()
            self.window = nil
        }
        c.start()
    }

    /// Also for a moment in the title of the remote window, because the main window may be behind it.
    private func clipSkipped(_ why: String) {
        clipNote = why
        guard let w = window else { return }
        w.subtitle = why
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak w] in if let w, w.subtitle == why { w.subtitle = self?.route ?? "" } }
    }

    private func show(_ view: RemoteView, _ name: String, _ route: Route) {
        connecting = false
        viewStatus = "Connected to \(name) (\(route.rawValue))"
        let old = window
        let w = old ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = name
        w.subtitle = route.rawValue
        self.route = route.rawValue
        shownViewer = view.viewer
        w.contentView = view
        let c = WindowCloser(closed: { [weak self] in self?.connector?.cancel() }, focused: { [weak view] in view?.viewer.focus(true) }, blurred: { [weak view] in view?.releaseAll(); view?.viewer.focus(false) })
        w.delegate = c
        closer = c
        window = w
        if old == nil {
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.fullScreenPrimary]
            w.center()
            w.makeKeyAndOrderFront(nil)
        }
        w.makeFirstResponder(view)
        // After reconnecting, the window has the focus already.
        if w.isKeyWindow { view.viewer.focus(true) }
    }
}

final class WindowCloser: NSObject, NSWindowDelegate {
    let closed: () -> Void, focused: () -> Void, blurred: () -> Void
    init(closed: @escaping () -> Void, focused: @escaping () -> Void, blurred: @escaping () -> Void) { self.closed = closed; self.focused = focused; self.blurred = blurred }
    func windowDidBecomeKey(_ n: Notification) { focused() }
    func windowWillClose(_ n: Notification) { closed() }
    func windowDidResignKey(_ n: Notification) { blurred() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var window: NSWindow?, status: StatusItem?

    func applicationDidFinishLaunching(_ n: Notification) {
        let atLogin = LoginItem.launchedNow
        let menu = NSMenu(), app = NSMenuItem(), edit = NSMenuItem(), win = NSMenuItem()
        app.submenu = NSMenu()
        app.submenu?.addItem(withTitle: "Quit Nubo Dock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        edit.submenu = NSMenu(title: "Edit")
        edit.submenu?.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.submenu?.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        win.submenu = NSMenu(title: "Window")
        win.submenu?.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(app); menu.addItem(edit); menu.addItem(win)
        NSApp.mainMenu = menu
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Nubo Dock"
        w.isReleasedWhenClosed = false
        // The window is as high as what it shows.
        let content = NSHostingController(rootView: MainView(m: model))
        content.sizingOptions = [.preferredContentSize]
        w.contentViewController = content
        w.center()
        window = w
        status = StatusItem(model) { [weak self] in self?.show() }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in DispatchQueue.main.async { self?.hideFromDock() } }
        model.onAsk = { [weak self] in self?.window?.orderFrontRegardless(); NSApp.requestUserAttention(.informationalRequest) }
        model.open()
        // At login it stays in the background, unless something needs the user.
        if atLogin && model.sharing { NSApp.setActivationPolicy(.accessory) } else { show() }
    }

    private func show() {
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Without windows, only the menu bar item is left.
    private func hideFromDock() {
        if model.sharing && !NSApp.windows.contains(where: { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }) { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationWillTerminate(_ n: Notification) { FileFetch.quit() }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { !model.sharing }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool { if !v { show() }; return true }
}

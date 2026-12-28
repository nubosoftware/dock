// The window: share this Mac, or connect to another one.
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

/// Reads 192.168.1.20 or 192.168.1.20:5000. A colon or comma typed for a dot is understood when the result is a whole IPv4 address.
func parseAddress(_ text: String, defaultPort: UInt16) -> NWEndpoint? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    func host(_ name: String) -> NWEndpoint.Host? {
        let dotted = name.map { $0 == ":" || $0 == "," ? "." : String($0) }.joined()
        if dotted.split(separator: ".", omittingEmptySubsequences: false).count == 4, let ip = IPv4Address(dotted) { return .ipv4(ip) }
        guard name.contains(where: \.isLetter), name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        return .name(name, nil)
    }
    if let colon = t.lastIndex(of: ":"), let n = UInt16(t[t.index(after: colon)...]), n > 0, let h = host(String(t[..<colon])) { return .hostPort(host: h, port: NWEndpoint.Port(rawValue: n)!) }
    return host(t).map { .hostPort(host: $0, port: NWEndpoint.Port(rawValue: defaultPort)!) }
}

enum Removal { case viewer(Device), host(Device), fromAccount(AccountDevice)
    var name: String { switch self { case .viewer(let d), .host(let d): return d.name; case .fromAccount(let d): return d.name } }
}

final class Model: ObservableObject {
    @Published var sharing = false
    @Published var allowControl = UserDefaults.standard.object(forKey: "allowControl") as? Bool ?? true
    @Published var hostStatus = ""
    /// Shown while a new Mac may pair.
    @Published var code = ""
    @Published var pairStatus = ""
    @Published var viewers: [Device] = []
    @Published var hosts: [Device] = []
    @Published var sharingNow: [Found] = []
    @Published var pairingNow: [Found] = []
    @Published var chosen = ""
    @Published var address = ""
    @Published var enteredCode = ""
    @Published var viewStatus = ""
    @Published var viewFailed = false
    @Published var connecting = false
    /// Waiting for the user to confirm.
    @Published var removing: Removal?
    @Published var server = UserDefaults.standard.string(forKey: "server") ?? ""
    @Published var accountState = Account.State.signedOut
    @Published var accountStatus = ""
    @Published var accountDevices: [AccountDevice] = []
    private var account: Account?
    /// The Mac on screen.
    private var viewing: Data?
    private(set) var trust: Trust?
    private var host: Host?, pairing: PairingHost?
    private var browsers: [NWBrowser] = []
    /// For testing the relay on a network where a direct connection works.
    @Published var alwaysRelay = UserDefaults.standard.bool(forKey: "alwaysRelay") { didSet { UserDefaults.standard.set(alwaysRelay, forKey: "alwaysRelay") } }
    private var relayHost: RelayHost?
    @Published private var connector: Connector?
    /// Copy and paste, both as the viewer and as the host. Fixed while either is in use.
    @Published var shareClipboard = UserDefaults.standard.object(forKey: "clipboard") as? Bool ?? true { didSet { UserDefaults.standard.set(shareClipboard, forKey: "clipboard") } }
    @Published var clipNote = ""
    var clipboardFixed: Bool { sharing || connector != nil }
    /// Opens at login and stays awake on power, so that this Mac can be reached when nobody is there.
    @Published var unattended = UserDefaults.standard.bool(forKey: "unattended")
    @Published var unattendedStatus = ""
    @Published var connectedViewer: String?
    private let awake = Awake()
    private var window: NSWindow?
    private var closer: WindowCloser?, route = ""

    func open() {
        if trust != nil { return }
        do { trust = try Trust(vault: KeychainVault()) } catch { hostStatus = error.localizedDescription; return fail(error.localizedDescription) }
        relayHost = RelayHost(trust: trust!)
        relayHost?.host = { [weak self] in self?.host }
        refresh()
        browse(serviceType) { [weak self] in self?.sharingNow = $0 }
        browse(pairingType) { [weak self] list in
            guard let self else { return }
            self.pairingNow = list
            if !list.contains(where: { $0.id == self.chosen }) { self.chosen = list.first?.id ?? "" }
        }
        if UserDefaults.standard.bool(forKey: "signedIn"), let a = makeAccount() { a.connect() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.account?.refresh() }
        if unattended && !LoginItem.on { unattendedStatus = LoginItem.waits ? "Allow Blood Remote under General > Login Items & Extensions." : "It no longer opens at login. Turn this off and on again." }
        // As it was when the app was last open.
        if UserDefaults.standard.bool(forKey: "sharing") { startSharing() }
    }

    private func refresh() { viewers = trust?.viewers ?? []; hosts = trust?.hosts ?? [] }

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
        UserDefaults.standard.set(origin, forKey: "server")
        server = origin
        let a = Account(origin: origin, trust: trust)
        a.onChange = { [weak self, weak a] in
            guard let self, let a else { return }
            self.accountState = a.state; self.accountStatus = a.problem; self.accountDevices = a.devices
        }
        a.onSignedIn = { UserDefaults.standard.set($0, forKey: "signedIn") }
        a.onRevoked = { [weak self] in self?.revoked($0) }
        a.onPush = { [weak self, weak a] m in
            guard let self, let a else { return }
            switch m["type"] as? String {
            case "session.offer": self.relayHost?.offer(m, account: a)
            case "session.rejected": self.connector?.rejected(m)
            default: break
            }
        }
        account = a
        return a
    }

    func signIn(_ provider: String) { makeAccount()?.signIn(provider: provider) { NSWorkspace.shared.open($0) } }
    func cancelSignIn() { account?.cancelSignIn() }
    func reconnect() { account?.connect() }
    func signOut() {
        account?.disconnect()
        UserDefaults.standard.set(false, forKey: "signedIn")
        accountStatus = "Signed out here. This Mac stays listed on the account until it is removed from another Mac."
    }

    /// The account took these devices away. Ends their sessions in both directions.
    private func revoked(_ ids: [String]) {
        guard let keys = trust?.revoke(ids), !keys.isEmpty else { return }
        keys.forEach { host?.dismiss($0) }
        if let viewing, keys.contains(viewing) { connector?.cancel() }
        refresh()
    }

    func removeFromAccount(_ d: AccountDevice) {
        account?.revoke(d.id) { [weak self] why in if let why { self?.accountStatus = why } }
    }

    // Sharing this Mac

    func startSharing() {
        guard let trust, host == nil else { return }
        UserDefaults.standard.set(true, forKey: "sharing")
        UserDefaults.standard.set(allowControl, forKey: "allowControl")
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            hostStatus = "Allow Blood Remote under Privacy & Security > Screen & System Audio Recording, then open it again."
            return
        }
        if allowControl && !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            hostStatus = "To allow control, turn on Blood Remote under Privacy & Security > Accessibility, then share again. Or turn control off."
            return
        }
        var o = Host.Options(identity: trust.identity, trusted: { trust.viewer($0)?.name }, port: sharingPort, allowControl: allowControl)
        o.clipboard = shareClipboard ? .general : nil
        let h = Host(o)
        h.onClipSkip = { [weak self] s in DispatchQueue.main.async { self?.clipNote = s } }
        h.onStatus = { [weak self] s in DispatchQueue.main.async { self?.hostStatus = s } }
        h.onOpen = { [weak self, weak h] port in
            DispatchQueue.main.async {
                guard let self, let h, self.host === h, self.viewers.isEmpty, self.pairing == nil else { return }
                self.showCode(port)
            }
        }
        h.onViewer = { [weak self] name in
            DispatchQueue.main.async {
                self?.connectedViewer = name
                self?.awake.session(name != nil)
            }
        }
        do { try h.start(); host = h; sharing = true; awake.stayAwake(unattended) } catch { hostStatus = "Cannot share: \(error.localizedDescription)" }
    }

    func setUnattended(_ on: Bool) {
        do {
            try LoginItem.set(on)
            unattended = on
            UserDefaults.standard.set(on, forKey: "unattended")
            unattendedStatus = on && LoginItem.waits ? "Allow Blood Remote under General > Login Items & Extensions." : ""
        } catch { unattendedStatus = "macOS did not change it: \(error.localizedDescription)" }
        awake.stayAwake(unattended && sharing)
    }

    func disconnectViewer() { host?.disconnect() }

    func stopSharing() {
        awake.stayAwake(false)
        UserDefaults.standard.set(false, forKey: "sharing")
        hideCode()
        relayHost?.stop()
        host?.stop(); host = nil
        sharing = false; hostStatus = ""; pairStatus = ""
    }

    func showCode() { if let host { host.queue.async { let port = host.port; DispatchQueue.main.async { self.showCode(port) } } } }

    private func showCode(_ port: UInt16) {
        guard let trust, host != nil else { return }
        hideCode()
        pairStatus = ""
        var mine: PairingHost?
        let p = PairingHost(trust: trust, sharingPort: port) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.pairing === mine else { return }
                self.pairing = nil; self.code = ""; mine = nil
                switch result {
                case .success(let d): self.pairStatus = "Paired with \(d.name)."
                case .failure(let e): self.pairStatus = e.localizedDescription
                case nil: self.pairStatus = "The code ran out."
                }
                self.refresh()
            }
        }
        mine = p
        do { try p.start(); pairing = p; code = p.code } catch { pairStatus = "Cannot pair: \(error.localizedDescription)" }
    }

    func hideCode() { let p = pairing; pairing = nil; code = ""; p?.stop() }

    func remove(viewer d: Device) {
        do { try trust?.removeViewer(d.key); host?.dismiss(d.key) } catch { pairStatus = error.localizedDescription }
        refresh()
    }

    // Controlling another Mac

    private func fail(_ why: String) { viewStatus = why; viewFailed = !why.isEmpty }

    func remove(host d: Device) {
        do { try trust?.removeHost(d.key) } catch { fail(error.localizedDescription) }
        refresh()
    }

    func whereabouts(_ d: Device) -> String {
        if sharingNow.contains(where: { $0.device == d.id }) { return "Sharing now" }
        return accountDevices.contains { $0.id == d.id && $0.online } ? "Online, reachable through the relay when sharing" : "Not found"
    }
    /// Computers of the account that this Mac has not paired with. The account alone gives no access.
    var unpaired: [AccountDevice] { accountDevices.filter { d in d.canHost && !hosts.contains { $0.key == d.key } } }

    func pairWithEntered() {
        guard let trust, let c = PairingCode.normalize(enteredCode) else { return fail("Enter the 20 characters shown on the other Mac.") }
        var target = pairingNow.first { $0.id == chosen }?.endpoint
        if !address.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let a = parseAddress(address, defaultPort: pairingPort) else { return fail("Write the address as 192.168.1.20, or clear it and choose a Mac.") }
            target = a
        }
        guard let target else { return fail("No Mac is showing a code. Turn on sharing there, or enter its address.") }
        connecting = true
        viewStatus = "Pairing…"; viewFailed = false
        pair(with: target, code: c, trust: trust) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.connecting = false
                self.refresh()
                switch result {
                case .success(let d): self.enteredCode = ""; self.address = ""; self.connect(d)
                case .failure(let e): self.fail(e.localizedDescription)
                }
            }
        }
    }

    func connect(_ d: Device) {
        connector?.onEnd = { _ in }; connector?.cancel(); connector = nil
        window?.delegate = nil; window?.close(); window = nil
        guard let trust else { return }
        connecting = true; viewFailed = false
        let direct = { [weak self] () -> NWEndpoint? in
            if let e = self?.sharingNow.first(where: { $0.device == d.id })?.endpoint { return e }
            guard let a = d.address, let port = NWEndpoint.Port(rawValue: d.port ?? sharingPort) else { return nil }
            return .hostPort(host: NWEndpoint.Host(a), port: port)
        }
        let c = Connector(to: d, direct: direct, trust: trust, account: account, alwaysRelay: alwaysRelay)
        connector = c; viewing = d.key
        // `shown` stays on screen, dimmed, until a new view is connected.
        var view: RemoteView?, shown: RemoteView?
        let board: NSPasteboard? = shareClipboard ? .general : nil
        clipNote = ""
        c.prepare = { [weak self] v in
            v.board = board
            if let old = shown?.viewer { v.clipSeen = old.lastClipSeen() }
            v.onClipSkip = { s in DispatchQueue.main.async { self?.clipSkipped(s) } }
            view = RemoteView(viewer: v)
        }
        c.onLost = { [weak self] why in shown?.lost(); self?.viewStatus = "\(why) Reconnecting…" }
        c.onStatus = { [weak self] in self?.viewStatus = $0 }
        c.onConnected = { [weak self, weak c] v, route in if let self, let c, self.connector === c, let view { shown = view; self.show(view, d.name, route) } }
        c.onEnd = { [weak self, weak c] why in
            guard let self, let c, self.connector === c else { return }
            self.connecting = false
            self.fail(why)
            self.connector = nil; self.viewing = nil
            view = nil; shown = nil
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

struct MainView: View {
    @ObservedObject var m: Model

    var body: some View {
        Form {
            Section("Share this Mac") {
                Toggle("Let paired Macs see this screen", isOn: Binding(get: { m.sharing }, set: { $0 ? m.startSharing() : m.stopSharing() }))
                Toggle("Also allow mouse and keyboard control", isOn: $m.allowControl).disabled(m.sharing)
                Toggle(isOn: Binding(get: { m.unattended }, set: { m.setUnattended($0) })) {
                    Text("Unattended access")
                    Text("Opens at login, and keeps this Mac awake while it shares and has power. Sharing continues when this window is closed.").font(.callout).foregroundStyle(.secondary)
                }
                if !m.unattendedStatus.isEmpty { Text(m.unattendedStatus).foregroundStyle(.red) }
                if !m.hostStatus.isEmpty { Text(m.hostStatus).foregroundStyle(.secondary) }
                ForEach(m.viewers) { d in
                    HStack {
                        Label(d.name, systemImage: "laptopcomputer")
                        Spacer()
                        Button("Remove") { m.removing = .viewer(d) }
                    }
                }
                if m.sharing {
                    if m.code.isEmpty { Button("Pair another Mac…") { m.showCode() } } else {
                        HStack {
                            Text(m.code).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                            Spacer()
                            Button("Copy") { copySecret(m.code) }
                            Button("Cancel") { m.hideCode() }
                        }
                        Text("Enter this code on the other Mac. It works once, for 10 minutes. That Mac can then connect whenever this one is sharing.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if !m.pairStatus.isEmpty { Text(m.pairStatus).foregroundStyle(.secondary) }
            }
            Section("Copy and paste") {
                Toggle(isOn: $m.shareClipboard) {
                    Text("Share the clipboard")
                    Text("Text and pictures copied on one Mac can be pasted on the other during a session with control. To change it, stop sharing and close the remote window.").font(.callout).foregroundStyle(.secondary)
                }.disabled(m.clipboardFixed)
                if m.shareClipboard, let why = clipboardProblem() { Text(why).foregroundStyle(.red) }
                if !m.clipNote.isEmpty { Text(m.clipNote).foregroundStyle(.secondary) }
            }
            Section("My Macs") {
                if m.hosts.isEmpty { Text("Pair with a Mac below to control it from here.").foregroundStyle(.secondary) }
                ForEach(m.hosts) { d in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(d.name)
                            Text([m.whereabouts(d), d.address].compactMap { $0 }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") { m.removing = .host(d) }
                        Button("Connect") { m.connect(d) }.buttonStyle(.borderedProminent).disabled(m.connecting)
                    }
                }
                ForEach(m.unpaired) { d in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(d.name)
                            Text("\(d.online ? "Online" : "Offline") · Pair first to connect").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if d.own { Button("Remove from Account") { m.removing = .fromAccount(d) } }
                    }
                }
                if !m.viewStatus.isEmpty { Text(m.viewStatus).foregroundStyle(m.viewFailed ? Color.red : Color.secondary) }
            }
            Section("Add a Mac") {
                if m.pairingNow.isEmpty { Text("Looking for Macs that show a pairing code…").foregroundStyle(.secondary) }
                else { Picker("Mac", selection: $m.chosen) { ForEach(m.pairingNow) { Text($0.name).tag($0.id) } } }
                TextField("Or address", text: $m.address, prompt: Text("192.168.1.20"))
                TextField("Pairing code", text: $m.enteredCode).onSubmit { m.pairWithEntered() }
                HStack { Spacer(); Button("Pair and Connect") { m.pairWithEntered() }.disabled(m.connecting || m.enteredCode.isEmpty) }
            }
            Section("Account (optional)") {
                switch m.accountState {
                case .signedOut:
                    TextField("Server", text: $m.server, prompt: Text(verbatim: "https://remote.example.com"))
                    HStack {
                        Spacer()
                        Button("Sign in with Google") { m.signIn("google") }
                        Button("Sign in with Microsoft") { m.signIn("microsoft") }
                    }.disabled(m.server.isEmpty)
                case .signingIn:
                    HStack { Text("Finish signing in in your browser."); Spacer(); Button("Cancel") { m.cancelSignIn() } }
                default:
                    HStack {
                        VStack(alignment: .leading) {
                            Text(m.server)
                            Text(m.accountState == .online ? "Connected" : m.accountState == .connecting ? "Connecting…" : "Not connected").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if m.accountState == .stopped { Button("Reconnect") { m.reconnect() } }
                        Button("Sign Out") { m.signOut() }
                    }
                    Toggle("Always use relay (for testing)", isOn: $m.alwaysRelay)
                }
                if !m.accountStatus.isEmpty { Text(m.accountStatus).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 730)
        .alert("Remove \(m.removing?.name ?? "")?", isPresented: Binding(get: { m.removing != nil }, set: { if !$0 { m.removing = nil } }), presenting: m.removing) { r in
            Button("Remove", role: .destructive) {
                switch r {
                case .viewer(let d): m.remove(viewer: d)
                case .host(let d): m.remove(host: d)
                case .fromAccount(let d): m.removeFromAccount(d)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            switch r {
            case .viewer: Text("It can no longer see or control this Mac. To connect again, it has to pair with a new code.")
            case .host: Text("It disappears from this list. To stop this Mac from controlling it, also remove this Mac there.")
            case .fromAccount: Text("Your other Macs will stop trusting it and end its sessions. It cannot sign in to this server again with its present key.")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var window: NSWindow?, status: StatusItem?

    func applicationDidFinishLaunching(_ n: Notification) {
        let atLogin = LoginItem.launchedNow
        let menu = NSMenu(), app = NSMenuItem(), edit = NSMenuItem(), win = NSMenuItem()
        app.submenu = NSMenu()
        app.submenu?.addItem(withTitle: "Quit Blood Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        edit.submenu = NSMenu(title: "Edit")
        edit.submenu?.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.submenu?.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        win.submenu = NSMenu(title: "Window")
        win.submenu?.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(app); menu.addItem(edit); menu.addItem(win)
        NSApp.mainMenu = menu
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Blood Remote"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: MainView(m: model))
        w.setContentSize(NSSize(width: 520, height: 780))
        w.center()
        window = w
        status = StatusItem(model) { [weak self] in self?.show() }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in DispatchQueue.main.async { self?.hideFromDock() } }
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

    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { !model.sharing }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool { if !v { show() }; return true }
}

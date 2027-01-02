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
    @Published var signingOut = false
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
    /// Command-Tab and other shortcuts of macOS go to the other Mac while its window has the focus.
    @Published var sendShortcuts = UserDefaults.standard.object(forKey: "sendShortcuts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sendShortcuts, forKey: "sendShortcuts"); checkShortcuts(); if sendShortcuts { startGrab() } else { grab?.stop() } }
    }
    /// They need Accessibility on this Mac too.
    @Published var shortcutsNeed = false
    private var grab: KeyGrab? { didSet { oldValue?.stop() } }
    func stopFiles() { host?.stopFiles(); shownViewer?.stopFiles() }
    /// Opens at login and stays awake on power, so that this Mac can be reached when nobody is there.
    @Published var unattended = UserDefaults.standard.bool(forKey: "unattended")
    @Published var unattendedStatus = ""
    /// The tests replace these two.
    var vault: Vault = KeychainVault()
    var loginItem: (on: () -> Bool, waits: () -> Bool, set: (Bool) throws -> Void) = ({ LoginItem.on }, { LoginItem.waits }, { try LoginItem.set($0) })
    /// Wanted here, and macOS will do it: it can also be switched off in System Settings.
    var opensAtLogin: Bool { unattended && loginItem.on() }
    @Published var connectedViewer: String?
    private let awake = Awake()
    let updates = Updates()
    private var window: NSWindow?
    private var closer: WindowCloser?, route = "", coverButton: TitleButton?, unlockButton: TitleButton?, fitButton: TitleButton?
    /// The other Mac's screen should fit the window, also after connecting again. `fitted` is the last size sent.
    private var fits = false, fitted: CGSize?, fitTimer: Timer?
    /// Macs whose screen fits the window from the start, by device ID. The button changes it.
    private var startsFitted = Set(UserDefaults.standard.stringArray(forKey: "startsFitted") ?? []) { didSet { UserDefaults.standard.set(startsFitted.sorted(), forKey: "startsFitted") } }
    /// The user clicked for a black screen. Remembered once the screen is black.
    private var blackClicked = false
    /// The Mac that `window` shows.
    private var windowID = ""
    /// Macs whose screens turn black as soon as this one connects, by device ID. The button changes it too.
    @Published var startsBlack = Set(UserDefaults.standard.stringArray(forKey: "startsBlack") ?? []) { didSet { UserDefaults.standard.set(startsBlack.sorted(), forKey: "startsBlack") } }
    /// Those that this Mac may control.
    var controlled: [Access.Row] { rows.filter { r in r.action == .connect || trust?.hosts.contains { $0.id == r.id && $0.isUsed } == true } }
    private let passwords = PasswordVault()
    /// Macs whose password is in the keychain. Looked up when Advanced opens.
    @Published var savedPasswords = Set<String>()
    func findPasswords() { savedPasswords = Set((trust?.hosts ?? []).map(\.id).filter(passwords.has)) }
    func forgetPassword(_ id: String) { passwords.forget(id); findPasswords() }
    private var permissionCheck: Timer?, asking = Set<String>(), renewed = false
    /// Another Mac asks for access.
    var onAsk: () -> Void = {}

    func open() {
        if trust != nil { return }
        // First, so that a version that cannot open its key can still be replaced.
        updates.busy = { [weak self] in self.map { $0.connector != nil || $0.connectedViewer != nil || $0.accountState == .signingIn || $0.host?.isIdle == false } ?? false }
        updates.close = { [weak self] in self?.connector == nil && self?.host?.closeIfIdle() != false }
        updates.reopen = { [weak self] in if self?.host != nil { self?.stopSharing(); self?.share() } }
        updates.onChange = { [weak self] in self?.objectWillChange.send() }
        do { use(try Trust(vault: vault)) } catch { return fail(error.localizedDescription) }
        browse(serviceType) { [weak self] in self?.nearby = $0 }
        if UserDefaults.standard.bool(forKey: "signedIn"), let a = makeAccount() { a.connect() }
        // The user may come back from System Settings.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.checkShortcuts() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.account?.refresh() }
        if unattended && !loginItem.on() { unattendedStatus = loginItem.waits() ? "Allow Nubo Dock under General > Login Items & Extensions." : "It no longer opens at login. Turn this off and on again." }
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
        a.signedOut = UserDefaults.standard.bool(forKey: "signedOut")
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
        checkShortcuts()
    }

    /// Asks only on a Mac that has controlled another one, and only once if sharing this Mac asks for the same.
    private func checkShortcuts() {
        let need = sendShortcuts && !Permission.control.given && !needs.contains(.control) && access?.signedOut == false && trust?.hosts.contains(where: \.isUsed) == true
        if need != shortcutsNeed { shortcutsNeed = need }
    }
    private func startGrab(on: Bool = true) { if sendShortcuts, window?.isKeyWindow == true { grab?.start(on: on) } }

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
            if on { self?.setSignedOut(false) } else { self?.remember(nil, nil) }
        }
        a.onEnrolled = { [weak self] in self?.remember($0, $1) }
        a.onRevoked = { [weak self] ids in
            guard let self else { return }
            self.access?.revoked(ids)
            ids.forEach(self.passwords.forget)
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
    /// Signing out here closes this Mac for the others, so somebody who controls it from far away could not come back.
    func askSignOut() { if access?.shares == true { signingOut = true } else { signOut() } }
    /// Ends every session in both directions, and stays that way after opening the app again.
    func signOut() {
        UserDefaults.standard.set(false, forKey: "signedIn")
        connector?.cancel()
        setSignedOut(true)
        account?.signOut { [weak self] in self?.remember(nil, nil); self?.accountStatus = "Signed out. Your other Macs and their switches come back when you sign in again with the same account." }
    }
    private func setSignedOut(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "signedOut")
        access?.signedOut = on
    }

    // Sharing this Mac: always while another Mac may control it, except after signing out

    private func share() {
        guard let trust, let access else { return }
        needs = access.shares ? Permission.missing : []
        if !access.shares { stopSharing() } else if needs.isEmpty && host == nil { startSharing(trust) }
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
                self?.updates.touch()
                self?.awake.session(name != nil)
            }
        }
        do { try h.start(); host = h; sharing = true; awake.stayAwake(unattended) } catch { hostStatus = "Other Macs cannot connect: \(error.localizedDescription)" }
    }

    func setUnattended(_ on: Bool) {
        do {
            try loginItem.set(on)
            unattended = on
            UserDefaults.standard.set(on, forKey: "unattended")
            unattendedStatus = on && loginItem.waits() ? "Allow Nubo Dock under General > Login Items & Extensions." : ""
        } catch { unattendedStatus = "macOS did not change it: \(error.localizedDescription)" }
        awake.stayAwake(unattended && sharing)
    }

    /// Whether the app starts with only the menu bar item. After an update it comes back as it was, because nobody may be there
    /// to close a window. The window still comes up if something needs the user.
    func startsHidden(atLogin: Bool, updated: Bool) -> Bool {
        (updated || atLogin && !signedOut) && needs.isEmpty && !viewFailed && (sharing || access?.shares != true)
    }

    func disconnectViewer() { host?.disconnect() }

    /// An open sheet would keep the app from quitting.
    func closeSheets() { advanced = false; removing = nil; signingOut = false }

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
        if updates.installing { return fail("Nubo Dock is being updated. Try again in a minute.") }
        updates.touch()
        connector?.onEnd = { _ in }; connector?.cancel(); connector = nil
        grab = nil; fits = startsFitted.contains(d.id); blackClicked = false
        closeWindow()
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
        let board = NSPasteboard.general, unlock = UnlockFlow(), passwords = passwords
        unlock.load = { passwords.load(d.id) }; unlock.save = { passwords.save(d.id, $0) }; unlock.forget = { passwords.forget(d.id) }
        unlock.send = { [weak self] in self?.shownViewer?.unlock($0) }
        unlock.offer = { [weak self] in self?.unlockButton?.isHidden = !$0 }
        unlock.say = { [weak self] in self?.say($0) }
        unlock.ask = { [weak self, weak unlock] problem in if let w = self?.window { PasswordSheet.ask(d.name, problem, in: w) { unlock?.entered($0, keep: $1) } } }
        clipNote = ""
        c.prepare = { [weak self] v in
            v.board = board
            if let old = shown?.viewer { v.clipSeen = old.lastClipSeen() }
            v.onFiles = { [weak v] s in DispatchQueue.main.async { if let self, let v, self.shownViewer === v { self.fileProgress = s; self.window?.subtitle = s ?? self.route } } }
            v.onClipSkip = { s in DispatchQueue.main.async { self?.clipSkipped(s) } }
            views = Array(views.suffix(2)) + [RemoteView(viewer: v)]
        }
        c.onLost = { [weak self] why in shown?.lost(); self?.hideButtons(); unlock.lost(); self?.viewStatus = "\(why) Reconnecting…" }
        c.onStatus = { [weak self] in self?.viewStatus = $0 }
        c.onConnected = { [weak self, weak c] v, route in
            guard let self, let c, self.connector === c, let view = views.first(where: { $0.viewer === v }) else { return }
            views = []
            // Without a loss before, the session moved from the relay to a better path.
            let old = shown?.live == true ? shown : nil
            self.trust?.used(d.key); shown = view; self.show(view, d.name, route, d.id, unlock, from: old); self.checkShortcuts()
        }
        c.onEnd = { [weak self, weak c] why in
            guard let self, let c, self.connector === c else { return }
            self.connecting = false
            self.updates.touch()
            self.fail(why)
            if c.notAllowed { self.access?.wasRefused(d.id) }
            self.connector = nil; self.viewing = nil; self.grab = nil
            views = []; shown = nil
            self.closeWindow()
        }
        c.start()
    }

    /// Called when the app quits.
    func quits() { keepFrame(); host?.lockIfCovered() }

    private func keepFrame() { if let window { RemoteFrame.keep(window, windowID) } }
    private func closeWindow() { keepFrame(); window?.delegate = nil; window?.close(); window = nil }

    /// Also for a moment in the title of the remote window, because the main window may be behind it.
    private func clipSkipped(_ why: String) {
        clipNote = why
        say(why)
    }
    private func say(_ why: String) {
        guard let w = window else { return }
        w.subtitle = why
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak w] in if let w, w.subtitle == why { w.subtitle = self?.route ?? "" } }
    }

    private func show(_ view: RemoteView, _ name: String, _ route: Route, _ id: String, _ unlock: UnlockFlow, from: RemoteView? = nil) {
        connecting = false
        viewStatus = "Connected to \(name) (\(route.rawValue))"
        let old = window, keysHere = from != nil && grab?.on == false
        let w = old ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = name
        w.subtitle = keysHere ? Self.grabOff : route.rawValue
        self.route = route.rawValue
        shownViewer = view.viewer
        windowID = id
        if old == nil {
            w.center()
            // The first time, the window gets the shape of the other Mac's screen.
            if !RemoteFrame.restore(w, id) && !fits { view.onFirstPicture = { [weak w] size in DispatchQueue.main.async { if let w { RemoteFrame.shape(w, size) } } } }
        }
        w.contentView = view
        if let from { view.goesOn(from: from) }
        let c = WindowCloser(closed: { [weak self] in self?.keepFrame(); self?.connector?.cancel() }, sized: { [weak self] in self?.keepFrame() }, focused: { [weak self, weak view] in view?.viewer.focus(true); self?.startGrab() }, blurred: { [weak self, weak view] in
            self?.grab?.stop()
            view?.releaseAll(); view?.viewer.focus(false)
            if let self, self.window?.subtitle == Self.grabOff { self.window?.subtitle = self.route }
        })
        grab = view.grab { [weak self] on in if let self { self.window?.subtitle = on ? self.route : Self.grabOff } }
        w.delegate = c
        closer = c
        window = w
        if old == nil {
            let black = TitleButton.cover { [weak self] in
                guard let self else { return }
                self.blackClicked = self.coverButton?.on != true
                if !self.blackClicked { self.startsBlack.remove(id) }
                self.shownViewer?.setCover(self.blackClicked)
            }
            let fit = TitleButton.fit { [weak self] in
                guard let self else { return }
                self.fits = self.fitButton?.on != true
                self.fitted = nil
                if self.fits { self.fit() } else { self.startsFitted.remove(id); self.shownViewer?.setScreen(nil) }
            }
            let open = TitleButton.unlock { unlock.click() }
            for b in [black, fit, open] { w.addTitlebarAccessoryViewController(b) }
            coverButton = black; fitButton = fit; unlockButton = open
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.fullScreenPrimary]
            // The main window may have been closed meanwhile.
            NSApp.setActivationPolicy(.regular)
            w.makeKeyAndOrderFront(nil)
        }
        hideButtons()
        follow(view, id, unlock, moved: from != nil)
        w.makeFirstResponder(view)
        // After reconnecting, the window has the focus already.
        if w.isKeyWindow { view.viewer.focus(true); startGrab(on: !keysHere) }
    }

    private func hideButtons() { for b in [coverButton, fitButton, unlockButton] { b?.isHidden = true } }

    /// Shows in the title bar what the other Mac can do and does.
    private func follow(_ view: RemoteView, _ id: String, _ unlock: UnlockFlow, moved: Bool) {
        let v = view.viewer
        func now<T>(_ f: @escaping (T) -> Void) -> (T) -> Void { { [weak self, weak v] s in DispatchQueue.main.async { if let self, let v, self.shownViewer === v { f(s) } } } }
        // Also after connecting again: that Mac shows its screens after a while, and then it is locked.
        var start = StartUp(black: startsBlack.contains(id))
        unlock.waitsForCover = start.black
        if !moved { fitted = nil }
        let fitFirst = { [weak self] in if let self, self.fits, self.fitted == nil, start.mayFit { self.fit() } }
        v.watchCover(now { [weak self, weak v] s in
            self?.coverButton?.isHidden = !s.can
            self?.coverButton?.on = s.on
            if s.failed { self?.say("The other Mac cannot make all of its screens black.") }
            if s.on, let self, self.blackClicked { self.startsBlack.insert(id) }
            if s.on || s.failed { self?.blackClicked = false }
            if start.covers(s) { v?.setCover(true) }
            if s.on || s.failed { unlock.covered(s.on) }
            fitFirst()
        })
        v.watchLock(now { start.lock = $0; unlock.heard($0); fitFirst() })
        view.onResize = { [weak self] in
            guard let self, self.fits, self.fitted != nil else { return }
            self.fitTimer?.invalidate()
            // Once the user has let go of the window's edge.
            self.fitTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in self?.fit() }
        }
        v.watchScreen(now { [weak self] s in
            guard let self else { return }
            self.fitButton?.isHidden = !s.can
            self.fitButton?.on = s.on
            if s.on && self.fits { self.startsFitted.insert(id) }
            if s.failed { self.fits = false; self.say("The other Mac could not make a virtual screen.") }
            start.screen = s
            fitFirst()
        })
    }
    private func fit() {
        guard fits, let view = window?.contentView as? RemoteView, view.viewer === shownViewer else { return }
        let size = CGSize(width: view.bounds.width.rounded(.down), height: view.bounds.height.rounded(.down))
        if size == fitted { return }
        fitted = size
        view.viewer.setScreen(size, retina: (window?.backingScaleFactor ?? 2) > 1)
    }
    private static let grabOff = "Shortcuts work on this Mac. \(KeyGrab.wayOut) sends them to the other one again."
}

/// What a new connection does by itself, one after the other: black screens, unlocking, the virtual screen. The lock screen may be
/// drawn again when the screens change, and a password that is being typed would be cut off.
struct StartUp {
    /// The screens still have to turn black.
    var black: Bool
    var lock = Viewer.LockState(), screen = Viewer.ScreenState()
    private var asked = false
    init(black: Bool) { self.black = black }
    /// True when the viewer should ask for black screens now.
    mutating func covers(_ s: Viewer.CoverState) -> Bool {
        if s.on || s.failed { black = false }
        guard black, s.can, !asked else { return false }
        asked = true
        return true
    }
    var mayFit: Bool { screen.can && !black && !(lock.can && lock.locked) }
}

/// The remote window's place and size, for each Mac. In full screen the one from before stays.
enum RemoteFrame {
    private static func name(_ id: String) -> String { "remote \(id)" }
    static func keep(_ w: NSWindow, _ id: String) { if !w.styleMask.contains(.fullScreen) { w.saveFrame(usingName: name(id)) } }
    static func restore(_ w: NSWindow, _ id: String) -> Bool { w.setFrameUsingName(name(id)) }
    /// As large as fits into the window now, without black bars.
    static func shape(_ w: NSWindow, _ picture: CGSize) {
        guard !w.styleMask.contains(.fullScreen), let now = w.contentView?.bounds, picture.width > 0, picture.height > 0 else { return }
        let k = min(now.width / picture.width, now.height / picture.height)
        w.setContentSize(NSSize(width: (picture.width * k).rounded(), height: (picture.height * k).rounded()))
        w.center()
    }
}

final class WindowCloser: NSObject, NSWindowDelegate {
    let closed: () -> Void, sized: () -> Void, focused: () -> Void, blurred: () -> Void
    init(closed: @escaping () -> Void, sized: @escaping () -> Void, focused: @escaping () -> Void, blurred: @escaping () -> Void) { self.closed = closed; self.sized = sized; self.focused = focused; self.blurred = blurred }
    func windowDidEndLiveResize(_ n: Notification) { sized() }
    func windowWillEnterFullScreen(_ n: Notification) { sized() }
    func windowDidBecomeKey(_ n: Notification) { focused() }
    func windowWillClose(_ n: Notification) { closed() }
    func windowDidResignKey(_ n: Notification) { blurred() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model: Model
    private var window: NSWindow?, status: StatusItem?
    init(_ m: Model = Model()) { model = m }
    #if UPDATES
    private var updater: Updater?
    #endif

    func applicationDidFinishLaunching(_ n: Notification) {
        if readOnlyPlace(Bundle.main.bundleURL) && !openHere() { return NSApp.terminate(nil) }
        let atLogin = LoginItem.launchedNow, updated = UserDefaults.standard.bool(forKey: "startHidden")
        UserDefaults.standard.removeObject(forKey: "startHidden")
        let menu = NSMenu(), app = NSMenuItem(), edit = NSMenuItem(), win = NSMenuItem()
        app.submenu = NSMenu()
        let about = NSMenuItem(title: "About Nubo Dock", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        app.submenu?.addItem(about)
        app.submenu?.addItem(.separator())
        app.submenu?.addItem(withTitle: "Quit Nubo Dock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        edit.submenu = NSMenu(title: "Edit")
        edit.submenu?.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.submenu?.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.submenu?.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.submenu?.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        win.submenu = NSMenu(title: "Window")
        win.submenu?.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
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
        model.onAsk = { [weak self] in NSApp.setActivationPolicy(.regular); self?.window?.orderFrontRegardless(); NSApp.requestUserAttention(.informationalRequest) }
        model.open()
        #if UPDATES
        model.updates.onInstall = { [weak self] in
            self?.model.closeSheets()
            if self?.window?.isVisible != true { UserDefaults.standard.set(true, forKey: "startHidden") }
        }
        updater = Updater(model.updates)
        let check = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        check.target = self
        app.submenu?.insertItem(check, at: 1)
        #endif
        if model.startsHidden(atLogin: atLogin, updated: updated) { NSApp.setActivationPolicy(.accessory) } else { show() }
    }

    @objc private func showAbout() { About.show() }
    @objc private func checkForUpdates() { model.updates.isWaiting ? show() : model.updates.check() }

    /// From the disk image it would work only until that is ejected.
    private func openHere() -> Bool {
        let a = NSAlert()
        a.messageText = "Move Nubo Dock to your Applications folder first"
        a.informativeText = "Drag it there in Finder and open it from there. Here it cannot be updated or open at login."
        a.addButton(withTitle: "Quit"); a.addButton(withTitle: "Open Anyway")
        NSApp.activate()
        return a.runModal() == .alertSecondButtonReturn
    }

    private func show() {
        NSApp.setActivationPolicy(.regular)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Without windows, only the menu bar item is left.
    private func hideFromDock() {
        if !NSApp.windows.contains(where: { $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized) }) { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationWillTerminate(_ n: Notification) { model.quits(); FileFetch.quit() }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool { if !v { show() }; return true }
}

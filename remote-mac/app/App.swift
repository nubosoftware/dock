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
    @Published var removing: (device: Device, isViewer: Bool)?
    private(set) var trust: Trust?
    private var host: Host?, pairing: PairingHost?
    private var browsers: [NWBrowser] = []
    private var viewer: Viewer?
    private var window: NSWindow?
    private var closer: WindowCloser?

    func open() {
        if trust != nil { return }
        do { trust = try Trust(vault: KeychainVault()) } catch { hostStatus = error.localizedDescription; return fail(error.localizedDescription) }
        refresh()
        browse(serviceType) { [weak self] in self?.sharingNow = $0 }
        browse(pairingType) { [weak self] list in
            guard let self else { return }
            self.pairingNow = list
            if !list.contains(where: { $0.id == self.chosen }) { self.chosen = list.first?.id ?? "" }
        }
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
        let h = Host(.init(identity: trust.identity, trusted: { trust.viewer($0)?.name }, port: sharingPort, allowControl: allowControl))
        h.onStatus = { [weak self] s in DispatchQueue.main.async { self?.hostStatus = s } }
        h.onOpen = { [weak self, weak h] port in
            DispatchQueue.main.async {
                guard let self, let h, self.host === h, self.viewers.isEmpty, self.pairing == nil else { return }
                self.showCode(port)
            }
        }
        do { try h.start(); host = h; sharing = true } catch { hostStatus = "Cannot share: \(error.localizedDescription)" }
    }

    func stopSharing() {
        UserDefaults.standard.set(false, forKey: "sharing")
        hideCode()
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

    func online(_ d: Device) -> Bool { sharingNow.contains { $0.device == d.id } }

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
        viewer?.close(); viewer = nil
        window?.delegate = nil; window?.close(); window = nil
        var target = sharingNow.first { $0.device == d.id }?.endpoint
        if target == nil, let a = d.address, let port = NWEndpoint.Port(rawValue: d.port ?? sharingPort) { target = .hostPort(host: NWEndpoint.Host(a), port: port) }
        guard let trust, let target else { return fail("\(d.name) is not sharing now.") }
        connecting = true
        viewStatus = "Connecting to \(d.name)…"; viewFailed = false
        let v = Viewer()
        viewer = v
        // Made before connecting, so that it misses nothing.
        let view = RemoteView(viewer: v)
        v.onConnected = { [weak self] in DispatchQueue.main.async { if self?.viewer === v { self?.show(view, v, d.name) } } }
        v.onClosed = { [weak self] why in
            DispatchQueue.main.async {
                guard let self, self.viewer === v else { return }
                self.connecting = false
                self.fail(why)
                self.viewer = nil
                self.window?.delegate = nil
                self.window?.close()
                self.window = nil
            }
        }
        v.connect(to: target, identity: trust.identity, hostKey: d.key)
    }

    private func show(_ view: RemoteView, _ v: Viewer, _ name: String) {
        connecting = false
        viewStatus = "Connected to \(name)"
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = name
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentView = view
        let c = WindowCloser(closed: { v.close() }, blurred: { [weak view] in view?.releaseAll() })
        w.delegate = c
        closer = c
        window = w
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(view)
    }
}

final class WindowCloser: NSObject, NSWindowDelegate {
    let closed: () -> Void, blurred: () -> Void
    init(closed: @escaping () -> Void, blurred: @escaping () -> Void) { self.closed = closed; self.blurred = blurred }
    func windowWillClose(_ n: Notification) { closed() }
    func windowDidResignKey(_ n: Notification) { blurred() }
}

struct MainView: View {
    @StateObject var m = Model()

    var body: some View {
        Form {
            Section("Share this Mac") {
                Toggle("Let paired Macs see this screen", isOn: Binding(get: { m.sharing }, set: { $0 ? m.startSharing() : m.stopSharing() }))
                Toggle("Also allow mouse and keyboard control", isOn: $m.allowControl).disabled(m.sharing)
                if !m.hostStatus.isEmpty { Text(m.hostStatus).foregroundStyle(.secondary) }
                ForEach(m.viewers) { d in
                    HStack {
                        Label(d.name, systemImage: "laptopcomputer")
                        Spacer()
                        Button("Remove") { m.removing = (d, true) }
                    }
                }
                if m.sharing {
                    if m.code.isEmpty { Button("Pair another Mac…") { m.showCode() } } else {
                        HStack {
                            Text(m.code).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                            Spacer()
                            Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(m.code, forType: .string) }
                            Button("Cancel") { m.hideCode() }
                        }
                        Text("Enter this code on the other Mac. It works once, for 10 minutes. That Mac can then connect whenever this one is sharing.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if !m.pairStatus.isEmpty { Text(m.pairStatus).foregroundStyle(.secondary) }
            }
            Section("My Macs") {
                if m.hosts.isEmpty { Text("Pair with a Mac below to control it from here.").foregroundStyle(.secondary) }
                ForEach(m.hosts) { d in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(d.name)
                            Text([m.online(d) ? "Sharing now" : "Not found on this network", d.address].compactMap { $0 }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") { m.removing = (d, false) }
                        Button("Connect") { m.connect(d) }.buttonStyle(.borderedProminent).disabled(m.connecting)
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
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 730)
        .onAppear { m.open() }
        .alert("Remove \(m.removing?.device.name ?? "")?", isPresented: Binding(get: { m.removing != nil }, set: { if !$0 { m.removing = nil } }), presenting: m.removing) { r in
            Button("Remove", role: .destructive) { r.isViewer ? m.remove(viewer: r.device) : m.remove(host: r.device) }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text(r.isViewer ? "It can no longer see or control this Mac. To connect again, it has to pair with a new code." : "It disappears from this list. To stop this Mac from controlling it, also remove this Mac there.")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu(), app = NSMenuItem(), edit = NSMenuItem()
        app.submenu = NSMenu()
        app.submenu?.addItem(withTitle: "Quit Blood Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        edit.submenu = NSMenu(title: "Edit")
        edit.submenu?.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.submenu?.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(app); menu.addItem(edit)
        NSApp.mainMenu = menu
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Blood Remote"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: MainView())
        w.setContentSize(NSSize(width: 520, height: 730))
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
}

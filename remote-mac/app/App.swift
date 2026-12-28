// The window: share this Mac, or connect to another one.
import AppKit
import ApplicationServices
import Network
import SwiftUI

struct Found: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    var id: String { name }
}

/// Reads 192.168.1.20:5000. A colon or comma typed for a dot is understood when the rest is a whole IPv4 address.
func parseAddress(_ text: String) -> NWEndpoint? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let colon = t.lastIndex(of: ":"), let n = UInt16(t[t.index(after: colon)...]), n > 0, let port = NWEndpoint.Port(rawValue: n) else { return nil }
    let name = String(t[..<colon])
    let dotted = name.map { $0 == ":" || $0 == "," ? "." : String($0) }.joined()
    if dotted.split(separator: ".", omittingEmptySubsequences: false).count == 4, let ip = IPv4Address(dotted) { return .hostPort(host: .ipv4(ip), port: port) }
    guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }), name.contains(where: \.isLetter) else { return nil }
    return .hostPort(host: .name(name, nil), port: port)
}

final class Model: ObservableObject {
    @Published var sharing = false
    @Published var allowControl = true
    @Published var code = ""
    @Published var hostStatus = ""
    @Published var found: [Found] = []
    @Published var chosen: String = ""
    @Published var address = ""
    @Published var enteredCode = ""
    @Published var viewStatus = ""
    @Published var viewFailed = false
    @Published var connecting = false
    private var host: Host?
    private var browser: NWBrowser?
    private var viewer: Viewer?
    private var window: NSWindow?
    private var closer: WindowCloser?

    func browse() {
        let b = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let list = results.compactMap { r -> Found? in
                if case .service(let name, _, _, _) = r.endpoint { return Found(name: name, endpoint: r.endpoint) }
                return nil
            }.sorted { $0.name < $1.name }
            DispatchQueue.main.async {
                self?.found = list
                if self?.chosen == "" { self?.chosen = list.first?.name ?? "" }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    func startSharing() {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            hostStatus = "Allow Blood Remote under Privacy & Security > Screen & System Audio Recording, then open it again."
            sharing = false
            return
        }
        if allowControl && !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            hostStatus = "To allow control, turn on Blood Remote under Privacy & Security > Accessibility. Or turn control off."
            sharing = false
            return
        }
        code = PairingCode.make()
        let h = Host(.init(code: PairingCode.normalize(code)!, allowControl: allowControl))
        h.onStatus = { [weak self] s in DispatchQueue.main.async { self?.hostStatus = s } }
        do { try h.start(); host = h; sharing = true } catch { hostStatus = "Cannot share: \(error.localizedDescription)"; sharing = false }
    }

    func stopSharing() { host?.stop(); host = nil; sharing = false; code = ""; hostStatus = "" }

    private func fail(_ why: String) { viewStatus = why; viewFailed = !why.isEmpty }

    func connect() {
        viewer?.close(); viewer = nil
        window?.delegate = nil; window?.close(); window = nil
        guard let c = PairingCode.normalize(enteredCode) else { return fail("Enter the 20 characters shown on the other Mac.") }
        var target = found.first { $0.name == chosen }?.endpoint
        if !address.isEmpty {
            guard let a = parseAddress(address) else { return fail("Write the address as 192.168.1.20:port, or clear it and choose a Mac.") }
            target = a
        }
        guard let target else { return fail("Choose a Mac or enter its address.") }
        connecting = true
        viewStatus = "Connecting…"; viewFailed = false
        let v = Viewer()
        viewer = v
        // Made before connecting, so that it misses nothing.
        let view = RemoteView(viewer: v)
        v.onConnected = { [weak self] in DispatchQueue.main.async { if self?.viewer === v { self?.open(v, view) } } }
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
        v.connect(to: target, code: c)
    }

    private func open(_ v: Viewer, _ view: RemoteView) {
        connecting = false
        viewStatus = "Connected"
        enteredCode = ""
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = chosen.isEmpty ? "Remote Mac" : chosen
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
                Toggle("Let another Mac see this screen", isOn: Binding(get: { m.sharing }, set: { $0 ? m.startSharing() : m.stopSharing() }))
                Toggle("Also allow mouse and keyboard control", isOn: $m.allowControl).disabled(m.sharing)
                if m.sharing {
                    HStack {
                        Text(m.code).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(m.code, forType: .string) }
                    }
                }
                if !m.hostStatus.isEmpty { Text(m.hostStatus).foregroundStyle(.secondary) }
            }
            Section("Connect to another Mac") {
                if m.found.isEmpty { Text("Looking for Macs that are sharing…").foregroundStyle(.secondary) }
                else { Picker("Mac", selection: $m.chosen) { ForEach(m.found) { Text($0.name).tag($0.name) } } }
                TextField("Or address", text: $m.address, prompt: Text("192.168.1.20:port"))
                TextField("Pairing code", text: $m.enteredCode).onSubmit { m.connect() }
                HStack {
                    Text(m.viewStatus).foregroundStyle(m.viewFailed ? Color.red : Color.secondary)
                    Spacer()
                    Button("Connect") { m.connect() }.keyboardShortcut(.defaultAction).disabled(m.connecting)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 430)
        .onAppear { m.browse() }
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
        w.setContentSize(NSSize(width: 480, height: 430))
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
}

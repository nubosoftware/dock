// Running without a window: the menu bar item, opening at login, and staying awake.
import AppKit
import Combine
import IOKit.pwr_mgt
import ServiceManagement
import SwiftUI

/// Opens the app at login. The system keeps this setting, so it is asked each time.
enum LoginItem {
    static var on: Bool { SMAppService.mainApp.status == .enabled }
    /// The user has to allow it in System Settings.
    static var waits: Bool { SMAppService.mainApp.status == .requiresApproval }
    static func set(_ on: Bool) throws {
        // While it waits for the user, asking again changes nothing.
        if on { if !self.on && !waits { try SMAppService.mainApp.register() } } else if self.on || waits { try SMAppService.mainApp.unregister() }
    }
    /// True when this launch was at login, and not by the user.
    static var launchedNow: Bool {
        guard let e = NSAppleEventManager.shared().currentAppleEvent, e.eventID == AEEventID(kAEOpenApplication) else { return false }
        return e.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }
}

/// Keeps the Mac awake with the system's own power assertions. They end with the app.
final class Awake {
    private var system: IOPMAssertionID?, display: IOPMAssertionID?

    private func hold(_ type: String, _ why: String) -> IOPMAssertionID? {
        var id = IOPMAssertionID(0)
        return IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), why as CFString, &id) == kIOReturnSuccess ? id : nil
    }
    private func drop(_ id: inout IOPMAssertionID?) { if let i = id { IOPMAssertionRelease(i) }; id = nil }

    /// Only while on power: macOS ignores this kind on battery.
    func stayAwake(_ on: Bool) {
        if on { if system == nil { system = hold(kIOPMAssertionTypePreventSystemSleep, "Sharing this Mac with Nubo Dock") } } else { drop(&system) }
    }
    /// A dark display gives no picture, so it is on during a session.
    func session(_ on: Bool) {
        if on {
            var id = IOPMAssertionID(0)
            IOPMAssertionDeclareUserActivity("Nubo Dock session" as CFString, kIOPMUserActiveRemote, &id)
            if display == nil { display = hold(kIOPMAssertionTypePreventUserIdleDisplaySleep, "Nubo Dock session") }
        } else { drop(&display) }
    }
}

/// The standard window, which takes the icon, the name and the version from the bundle.
enum About {
    static let repository = URL(string: "https://github.com/nubosoftware/dock")!
    static var text: NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center; center.paragraphSpacing = 6
        let look: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: center]
        let s = NSMutableAttributedString(string: "Your Macs, within reach 24/7, from anywhere.\nSee and control your other Macs from this one. Each Mac decides for itself who may control it.\nOpen source, under the Apache License 2.0.\n", attributes: look)
        s.append(NSAttributedString(string: "github.com/nubosoftware/dock", attributes: look.merging([.link: repository]) { $1 }))
        return s
    }
    static func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: text])
        NSApp.activate()
    }
}

/// There as long as the app runs. Shows whether this Mac is shared, and who is connected.
final class StatusItem: NSObject, NSMenuDelegate {
    private let model: Model, show: () -> Void
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var watch: AnyCancellable?
    var visible: Bool { item.isVisible && item.button?.image != nil }
    var dimmed: Bool { item.button?.appearsDisabled == true }

    init(_ m: Model, show: @escaping () -> Void) {
        model = m; self.show = show
        super.init()
        item.menu = NSMenu()
        item.menu?.delegate = self
        // The values change just after this message.
        watch = m.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.update() } }
        update()
    }

    private func update() {
        let who = model.connectedViewer, text = who.map { "\($0) is connected" } ?? (model.sharing ? "Sharing, nobody is connected" : idle)
        let asks = model.rows.contains(where: \.asksMe)
        item.button?.image = NSImage(systemSymbolName: asks ? "questionmark.square" : who == nil ? "rectangle.on.rectangle" : "rectangle.inset.filled.on.rectangle", accessibilityDescription: text)
        item.button?.toolTip = "Nubo Dock: \(text)"
        item.button?.appearsDisabled = !model.sharing && !asks
    }
    /// While this Mac is not shared.
    private var idle: String { !model.hostStatus.isEmpty ? model.hostStatus : model.signedOut ? "Not signed in" : "No other Mac can control this one" }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult func add(_ title: String, _ action: Selector?) -> NSMenuItem { let i = menu.addItem(withTitle: title, action: action, keyEquivalent: ""); i.target = self; return i }
        add(model.sharing ? model.hostStatus : idle, nil)
        for r in model.rows where r.asksMe { add("\(r.name) asks to control this Mac…", #selector(open)) }
        if model.connectedViewer != nil { add("Disconnect", #selector(disconnect)) }
        menu.addItem(.separator())
        add("Open Nubo Dock", #selector(open))
        add("Open at Login", #selector(openAtLogin)).state = model.opensAtLogin ? .on : .off
        if model.updates.present { add("Check for Updates…", #selector(checkForUpdates)) }
        add("About Nubo Dock", #selector(about))
        menu.addItem(.separator())
        add("Quit Nubo Dock", #selector(quit))
    }
    @objc private func disconnect() { model.disconnectViewer() }
    @objc private func open() { show() }
    /// The same setting as in Advanced, which says what is wrong if macOS does not do it.
    @objc private func openAtLogin() {
        model.setUnattended(!model.opensAtLogin)
        if !model.unattendedStatus.isEmpty { model.advanced = true; show() }
    }
    @objc private func checkForUpdates() { model.updates.isWaiting ? show() : model.updates.check() }
    @objc private func about() { About.show() }
    @objc private func quit() { NSApp.terminate(nil) }
}

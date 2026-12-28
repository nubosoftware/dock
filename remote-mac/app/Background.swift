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
        if on { if !self.on { try SMAppService.mainApp.register() } } else if self.on || waits { try SMAppService.mainApp.unregister() }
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
        if on { if system == nil { system = hold(kIOPMAssertionTypePreventSystemSleep, "Sharing this Mac with Blood Remote") } } else { drop(&system) }
    }
    /// A dark display gives no picture, so it is on during a session.
    func session(_ on: Bool) {
        if on {
            var id = IOPMAssertionID(0)
            IOPMAssertionDeclareUserActivity("Blood Remote session" as CFString, kIOPMUserActiveRemote, &id)
            if display == nil { display = hold(kIOPMAssertionTypePreventUserIdleDisplaySleep, "Blood Remote session") }
        } else { drop(&display) }
    }
}

/// Shows that this Mac is shared, and who is connected, also when no window is open.
final class StatusItem: NSObject, NSMenuDelegate {
    private let model: Model, show: () -> Void
    private var item: NSStatusItem?, watch: AnyCancellable?

    init(_ m: Model, show: @escaping () -> Void) {
        model = m; self.show = show
        super.init()
        // The values change just after this message.
        watch = m.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.update() } }
        update()
    }

    private func update() {
        guard model.sharing else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            return item = nil
        }
        if item == nil {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item?.menu = NSMenu()
            item?.menu?.delegate = self
        }
        let who = model.connectedViewer, text = who.map { "\($0) is connected" } ?? "Sharing, nobody is connected"
        let asks = !model.requests.isEmpty
        item?.button?.image = NSImage(systemSymbolName: asks ? "questionmark.square" : who == nil ? "rectangle.on.rectangle" : "rectangle.inset.filled.on.rectangle", accessibilityDescription: text)
        item?.button?.toolTip = "Blood Remote: \(text)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?) { let i = menu.addItem(withTitle: title, action: action, keyEquivalent: ""); i.target = self }
        add(model.hostStatus, nil)
        for r in model.requests { add("\(r.name) asks for access to \(r.host.name)…", #selector(open)) }
        if model.connectedViewer != nil { add("Disconnect", #selector(disconnect)) }
        menu.addItem(.separator())
        add("Open Blood Remote", #selector(open))
        add("Stop Sharing", #selector(stop))
        add("Quit", #selector(quit))
    }
    @objc private func disconnect() { model.disconnectViewer() }
    @objc private func open() { show() }
    @objc private func stop() { model.stopSharing(); show() }
    @objc private func quit() { NSApp.terminate(nil) }
}

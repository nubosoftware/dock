// The menu bar item, closing the window, and starting without one. Nothing touches the keychain or the login items.
import AppKit
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
struct No: LocalizedError { var errorDescription: String? { "no" } }
func forget() { for k in ["unattended", "startHidden", "signedIn", "signedOut"] { UserDefaults.standard.removeObject(forKey: k) } }
forget()

// The login item of macOS.
var on = false, waits = false, refuses = false, calls: [Bool] = []
func model() -> Model {
    let m = Model()
    m.vault = Mem()
    m.loginItem = (on: { on }, waits: { waits }, set: { calls.append($0); if refuses { throw No() }; if !waits { on = $0 } })
    return m
}

// The menu
var m = model(), shown = 0
var s = StatusItem(m) { shown += 1 }
func menu() -> NSMenu { let n = NSMenu(); s.menuNeedsUpdate(n); return n }
func item(_ t: String) -> NSMenuItem? { menu().items.first { $0.title == t } }
func click(_ t: String) { if let i = item(t), let a = i.action { _ = i.target?.perform(a, with: i) } else { ok(false, "\(t) can be clicked") } }
ok(s.visible, "the icon is there when nobody may control this Mac"); ok(s.dimmed, "and dimmed")
ok(menu().items.map(\.title) == ["Not signed in", "", "Open Nubo Dock", "Open at Login", "About Nubo Dock", "", "Quit Nubo Dock"], "the menu: \(menu().items.map(\.title))")
m.accountState = .online; ok(menu().items.first?.title == "No other Mac can control this one", "signed in, nobody allowed")
m.hostStatus = "Other Macs cannot connect: x"; ok(menu().items.first?.title == m.hostStatus, "a problem with sharing is shown")
m.hostStatus = "Ready."; m.sharing = true; wait(2) { !s.dimmed }; ok(s.visible && !s.dimmed, "not dimmed while sharing"); ok(menu().items.first?.title == "Ready.", "what the host says")
m.updates.present = true; ok(menu().items.map(\.title).suffix(4) == ["Check for Updates…", "About Nubo Dock", "", "Quit Nubo Dock"], "updates, if the build has them")
m.sharing = false; wait(2) { s.dimmed }; ok(s.visible && s.dimmed, "the icon stays when sharing stops")
click("Open Nubo Dock"); ok(shown == 1, "opens the window")

// Opening at login
ok(item("Open at Login")?.state == .off && !m.unattended, "off at first")
click("Open at Login"); ok(calls == [true] && m.unattended && item("Open at Login")?.state == .on, "a click turns it on, in Advanced too"); ok(shown == 1, "without opening the window")
click("Open at Login"); ok(calls == [true, false] && !m.unattended && item("Open at Login")?.state == .off, "and off")
m.setUnattended(true); ok(item("Open at Login")?.state == .on, "Advanced changes the menu")
on = false; waits = true; ok(item("Open at Login")?.state == .off, "no check mark when macOS has switched it off")
click("Open at Login"); ok(shown == 2 && m.advanced && !m.unattendedStatus.isEmpty && m.unattended, "a click then says what to do")
m.advanced = false; waits = false; click("Open at Login"); ok(on && m.unattendedStatus.isEmpty && !m.advanced && shown == 2, "works once macOS allows it")
on = false; refuses = true; click("Open at Login"); ok(shown == 3 && m.advanced && !m.unattendedStatus.isEmpty && item("Open at Login")?.state == .off, "an error is shown")

// Starting
m = model(); m.accountState = .connecting
ok(m.startsHidden(atLogin: true, updated: false), "at login: hidden, also when nobody may control this Mac")
ok(!m.startsHidden(atLogin: false, updated: false), "opened by the user: the window")
ok(m.startsHidden(atLogin: false, updated: true), "after an update: as it was")
m.accountState = .signedOut
ok(!m.startsHidden(atLogin: true, updated: false), "at login, signed out: the window")
ok(m.startsHidden(atLogin: false, updated: true), "after an update, signed out: as it was")
m.accountState = .online; m.needs = [.control]
ok(!m.startsHidden(atLogin: true, updated: false) && !m.startsHidden(atLogin: false, updated: true), "a permission is missing: the window")
m.needs = []; m.viewFailed = true; ok(!m.startsHidden(atLogin: true, updated: false), "the key cannot be opened: the window")

// The real start and the real window
m = model()
let d = AppDelegate(m)
NSApp.delegate = d
d.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
func main() -> NSWindow? { NSApp.windows.first { $0.title == "Nubo Dock" && $0.styleMask.contains(.titled) } }
wait(3) { main()?.isVisible == true }
ok(main()?.isVisible == true && NSApp.activationPolicy() == .regular, "opened by the user: window and Dock icon")
let keys = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
ok(keys.contains { $0.keyEquivalent == "m" && $0.action == #selector(NSWindow.performMiniaturize(_:)) }, "Command-M minimizes")
ok(!d.applicationShouldTerminateAfterLastWindowClosed(NSApp), "closing the window does not quit")
main()?.close(); wait(3) { NSApp.activationPolicy() == .accessory }
ok(NSApp.activationPolicy() == .accessory, "closed: no Dock icon")
_ = d.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false); wait(3) { main()?.isVisible == true }
ok(main()?.isVisible == true && NSApp.activationPolicy() == .regular, "opening the app again shows both")
main()?.miniaturize(nil); wait(5) { main()?.isMiniaturized == true }
NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: nil); wait(0.3) { false }
ok(main()?.isMiniaturized == true && NSApp.activationPolicy() == .regular, "minimized: the Dock icon stays")
_ = d.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false); wait(5) { main()?.isMiniaturized == false && main()?.isVisible == true }
ok(main()?.isMiniaturized == false && main()?.isVisible == true, "and the window comes back")
main()?.close(); wait(3) { NSApp.activationPolicy() == .accessory }
m.onAsk(); wait(3) { NSApp.activationPolicy() == .regular }
ok(main()?.isVisible == true && NSApp.activationPolicy() == .regular, "a request from another Mac shows both")
main()?.close(); wait(3) { NSApp.activationPolicy() == .accessory }

// About, with no other window open
func texts(_ v: NSView?) -> [String] { guard let v else { return [] }; return [(v as? NSTextField)?.stringValue, (v as? NSTextView)?.string].compactMap { $0 } + v.subviews.flatMap { texts($0) } }
func panel() -> NSWindow? { NSApp.windows.first { $0.isVisible && texts($0.contentView).contains { $0.contains("github.com/nubosoftware/dock") } } }
click("About Nubo Dock"); wait(3) { panel() != nil }
let said = texts(panel()?.contentView).joined(separator: "\n"), version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
ok(said.contains("Nubo Dock") && said.contains(version) && said.contains("control your other Macs"), "About says the name, the version and what it is")
ok(About.text.attribute(.link, at: About.text.length - 1, effectiveRange: nil) as? URL == URL(string: "https://github.com/nubosoftware/dock"), "and links to the repository")
ok(main()?.isVisible != true, "without opening the main window")
ok(NSApp.mainMenu?.items.first?.submenu?.items.first?.title == "About Nubo Dock", "also in the app's own menu")
if let to = ProcessInfo.processInfo.environment["SNAPSHOT"], let v = panel()?.contentView?.superview, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) { v.cacheDisplay(in: v.bounds, to: r); try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: to)) }
panel()?.close(); wait(3) { NSApp.activationPolicy() == .accessory }
ok(NSApp.activationPolicy() == .accessory, "closed: no Dock icon again")

forget()
print(bad == 0 ? "all passed" : "\(bad) failed")
exit(bad == 0 ? 0 : 1)

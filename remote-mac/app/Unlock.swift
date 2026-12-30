// Unlocking the other Mac with a password that this Mac keeps in its keychain.
import AppKit
import Carbon
import Security

enum UnlockResult { case open, wrong, untyped }

protocol ScreenOpener {
    var isLocked: Bool { get }
    func unlock(_ password: String, _ done: @escaping (UnlockResult) -> Void)
}

/// Types a password into this Mac's lock screen, and nowhere else.
final class Unlocker: ScreenOpener {
    private let hand = DispatchQueue(label: "com.nubosoftware.dock.unlock", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    private let locked: () -> Bool, field: () -> Bool, post: (CGEvent) -> Void
    /// Seconds to wait for the password field, and for macOS to check the password.
    private let patience: (field: Double, check: Double)

    /// The arguments are for tests.
    init(locked: @escaping () -> Bool = { ScreenLock.isLocked }, field: @escaping () -> Bool = { IsSecureEventInputEnabled() },
         post: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }, patience: (field: Double, check: Double) = (3, 6)) {
        self.locked = locked; self.field = field; self.post = post; self.patience = patience
    }

    var isLocked: Bool { locked() }

    func unlock(_ password: String, _ done: @escaping (UnlockResult) -> Void) { hand.async { done(self.type(password)) } }

    private func press(_ code: CGKeyCode, _ flags: CGEventFlags = [], text: String? = nil) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            // The characters themselves, so that the keyboard layout there does not matter.
            if let text { let u = Array(text.utf16); e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            post(e)
        }
        usleep(8_000)
    }

    private func wait(_ seconds: Double, _ f: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !f() { if Date() > end { return false }; usleep(50_000) }
        return true
    }

    private func type(_ password: String) -> UnlockResult {
        guard locked() else { return .open }
        // Shift wakes the lock screen.
        press(56)
        // Looked at again before each key, because somebody there may unlock it meanwhile, and the rest would go to a program.
        let safe = { [self] in locked() && field() }
        guard wait(patience.field, safe) else { return locked() ? .untyped : .open }
        // Whatever was typed there before.
        press(51, .maskCommand)
        for c in password {
            guard safe() else { return locked() ? .untyped : .open }
            press(0, text: String(c))
        }
        guard safe() else { return locked() ? .untyped : .open }
        press(36)
        return wait(patience.check) { !locked() } ? .open : .wrong
    }
}

/// Passwords of other Macs in the login keychain, by device ID. macOS lets only this app read them.
struct PasswordVault {
    static func service(for app: String) -> String { app + ".unlock" }
    var service = service(for: appID)
    private func item(_ id: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id] }

    func load(_ id: String) -> String? {
        var out: CFTypeRef?
        guard SecItemCopyMatching(item(id).merging([kSecReturnData: true]) { $1 } as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    /// Does not read the password, so macOS never asks.
    func has(_ id: String) -> Bool { SecItemCopyMatching(item(id) as CFDictionary, nil) == errSecSuccess }
    func save(_ id: String, _ password: String) -> Bool {
        forget(id)
        return SecItemAdd(item(id).merging([kSecValueData: Data(password.utf8), kSecAttrLabel: "Nubo Dock: password of another Mac"]) { $1 } as CFDictionary, nil) == errSecSuccess
    }
    func forget(_ id: String) { SecItemDelete(item(id) as CFDictionary) }
}

/// Decides when a password is sent. One for each click on Connect, so that it also knows a connection that came back by itself:
/// then nobody may be here, and the other Mac's screen would open for whoever is there.
final class UnlockFlow {
    var load: () -> String? = { nil }, save: (String) -> Bool = { _ in false }, forget: () -> Void = {}
    var send: (String) -> Void = { _ in }
    /// Ask the user. The text says what went wrong before, if anything.
    var ask: (String) -> Void = { _ in }
    var say: (String) -> Void = { _ in }
    /// Whether unlocking can be offered now.
    var offer: (Bool) -> Void = { _ in }
    /// The other Mac's screen has to be black first. Until `covered` tells how that went, nothing is sent by itself.
    var waitsForCover = false
    private var last = Viewer.LockState()
    private var first = true, trying: (password: String, keep: Bool, saved: Bool)?

    func heard(_ s: Viewer.LockState) {
        last = s
        offer(s.can && s.locked)
        guard s.can, !waitsForCover else { return }
        guard s.locked else {
            first = false
            // Kept only once it has worked.
            if let t = trying, t.keep, !t.saved, !save(t.password) { say("The password could not be saved in the keychain.") }
            return trying = nil
        }
        if let t = trying {
            if s.wrong {
                trying = nil
                // Never tried again by itself: macOS slows down and may disable an account after wrong passwords.
                if t.saved { forget() }
                ask(t.saved ? "The saved password no longer works." : "That password did not unlock it.")
            } else if s.untyped { trying = nil; say("The other Mac did not show a place for the password.") }
        } else if first, let p = load() { attempt(p, keep: true, saved: true) }
        first = false
    }
    /// If the screen did not become black, only a click unlocks.
    func covered(_ ok: Bool) {
        guard waitsForCover else { return }
        waitsForCover = false
        if !ok { first = false }
        heard(last)
    }
    /// The connection is gone.
    func lost() { trying = nil; last = .init(); offer(false) }

    func click() {
        guard trying == nil else { return }
        waitsForCover = false
        if let p = load() { attempt(p, keep: true, saved: true) } else { ask("") }
    }
    func entered(_ password: String, keep: Bool) {
        guard !password.isEmpty, password.utf8.count <= 1024 else { return }
        attempt(password, keep: keep, saved: false)
    }
    private func attempt(_ p: String, keep: Bool, saved: Bool) { trying = (p, keep, saved); send(p) }
}

enum PasswordSheet {
    /// Asks for the password in a sheet. `done` is not called when the user cancels.
    static func ask(_ name: String, _ problem: String, in w: NSWindow, _ done: @escaping (String, Bool) -> Void) {
        if w.attachedSheet != nil { return }
        let a = NSAlert()
        a.messageText = "Unlock \(name)"
        a.informativeText = (problem.isEmpty ? "" : problem + " ") + "Enter the password that you use to log in on that Mac."
        a.icon = NSImage(systemSymbolName: "lock", accessibilityDescription: nil)
        a.addButton(withTitle: "Unlock"); a.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 28, width: 260, height: 24))
        let keep = NSButton(checkboxWithTitle: "Save it, and unlock when I connect", target: nil, action: nil)
        keep.setFrameOrigin(.zero); keep.state = .on
        keep.toolTip = "Kept in this Mac's keychain."
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        v.addSubview(field); v.addSubview(keep)
        a.accessoryView = v
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: w) { r in if r == .alertFirstButtonReturn { done(field.stringValue, keep.state == .on) } }
    }
}

// Shortcuts for the other Mac that macOS would take first, such as Command-Tab.
import AppKit

/// Takes the keys before macOS does. Runs only while the remote window has the focus, and needs Accessibility.
/// Volume, brightness and other keys above 127 stay on this Mac.
final class KeyGrab {
    private static let mark: Int64 = 0x4e75_626f
    /// True for a key that was sent already.
    static func sent(_ e: NSEvent) -> Bool { e.cgEvent.map(sent) ?? false }
    static func sent(_ e: CGEvent) -> Bool { e.getIntegerValueField(.eventSourceUserData) == mark }
    /// Gives the keys back to this Mac, and takes them again.
    static let wayOut = "⌃⌥⌘Esc"

    private let ready: () -> Bool, send: (Int, Int, UInt32) -> Void, changed: (Bool) -> Void
    private var tap: CFMachPort?, loop: CFRunLoopSource?
    /// False after the way out, until the window gets the focus again.
    private(set) var on = true

    /// `ready` says whether the other Mac takes keys now. `send` gets kind, key code and modifiers.
    init(ready: @escaping () -> Bool, send: @escaping (Int, Int, UInt32) -> Void, changed: @escaping (Bool) -> Void) {
        self.ready = ready; self.send = send; self.changed = changed
    }
    deinit { stop() }

    /// False without the permission. The window then gets only what macOS leaves.
    /// With `on` false it only waits for the way out to be pressed again.
    @discardableResult func start(on: Bool = true) -> Bool {
        if tap != nil { return true }
        self.on = on
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        guard AXIsProcessTrusted(), let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, me in
            guard let me else { return Unmanaged.passUnretained(e) }
            return Unmanaged<KeyGrab>.fromOpaque(me).takeUnretainedValue().take(type, e) ? nil : Unmanaged.passUnretained(e)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        loop = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), loop, .commonModes)
        return true
    }

    func stop() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), loop, .commonModes)
        CFMachPortInvalidate(t)
        tap = nil; loop = nil
    }

    /// True when macOS must not see this event.
    func take(_ type: CGEventType, _ e: CGEvent) -> Bool {
        // macOS turns a slow one off, so that a program that hangs does not hold the keyboard.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard ready() else { return false }
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode)), f = e.flags
        if Self.isWayOut(type, e) {
            if e.getIntegerValueField(.keyboardEventAutorepeat) == 0 { on.toggle(); changed(on) }
            return true
        }
        guard on, code <= 127 else { return false }
        let mods = UInt32(truncatingIfNeeded: f.rawValue) & 0x00ff_0000
        if type == .flagsChanged {
            guard let down = Self.modifierDown(code, f.rawValue) else { return false }
            send(Int(down ? IN_KEY_DOWN : IN_KEY_UP), code, mods)
            // This Mac still has to know which modifiers are down, for clicks.
            e.setIntegerValueField(.eventSourceUserData, value: Self.mark)
            return false
        }
        send(Int(type == .keyDown ? IN_KEY_DOWN : IN_KEY_UP), code, mods)
        return true
    }

    static func isWayOut(_ type: CGEventType, _ e: CGEvent) -> Bool {
        type == .keyDown && e.getIntegerValueField(.keyboardEventKeycode) == 53
            && e.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift]) == [.maskControl, .maskAlternate, .maskCommand]
    }

    /// For each modifier key: its own bit (from IOLLEvent.h) and the one that it shares with the key on the other side.
    private static let modifiers: [Int: (own: UInt64, both: UInt64)] = [
        55: (0x08, 0x10_0000), 54: (0x10, 0x10_0000), 56: (0x02, 0x02_0000), 60: (0x04, 0x02_0000), 58: (0x20, 0x08_0000), 61: (0x40, 0x08_0000),
        59: (0x01, 0x04_0000), 62: (0x2000, 0x04_0000), 57: (0, 0x01_0000), 63: (0, 0x80_0000)]
    /// Whether this key is down after a change of flags, or nil if it is no modifier. The shared bit is not enough:
    /// it stays while the key on the other side is down, and this one would then be stuck on the other Mac.
    static func modifierDown(_ code: Int, _ flags: UInt64) -> Bool? {
        guard let m = modifiers[code] else { return nil }
        let sides = modifiers.values.reduce(UInt64(0)) { $0 | ($1.both == m.both ? $1.own : 0) }
        // Events made by programs may have no bits for the sides.
        return flags & m.both != 0 && (flags & sides == 0 || flags & m.own != 0)
    }
}

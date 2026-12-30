// Black screens while this Mac is controlled, so that nobody next to it sees what happens.
import AppKit

protocol ScreenCover: AnyObject {
    /// Somebody at this Mac pressed the keys that give it back.
    var onWayOut: () -> Void { get set }
    /// A screen no longer stays black.
    var onFail: () -> Void { get set }
    /// Makes the screens black and blocks this Mac's own keyboard and mouse. False if that is not possible for all of them.
    func cover(_ done: @escaping (Bool) -> Void)
    /// Undoes it. With `lock`, this Mac is locked first; `done` gets false if that failed.
    func uncover(lock: Bool, _ done: @escaping (Bool) -> Void)
}

/// Sets each screen's color table to black. That happens after the picture is made, so captures still have the real one.
/// macOS undoes both the tables and the blocking when the app ends, however it ends. Everything here runs on the main thread.
final class Cover: ScreenCover {
    var onWayOut: () -> Void = {}
    var onFail: () -> Void = {}
    private var tap: CFMachPort?, loop: CFRunLoopSource?, timer: Timer?
    private var misses = 0, round = 0

    func cover(_ done: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [self] in
            round += 1
            guard block(), Self.blacken() else { lift(); return done(false) }
            misses = 0
            // macOS restores the tables when a screen is connected, wakes or changes its mode, and at times later than that.
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.misses = Self.blacken() ? 0 : self.misses + 1
                if self.misses == 10 { self.onFail() }
            }
            timer?.invalidate(); timer = t
            RunLoop.main.add(t, forMode: .common)
            done(true)
        }
    }

    func uncover(lock: Bool, _ done: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [self] in
            round += 1
            guard lock else { lift(); return done(true) }
            let mine = round
            DispatchQueue.global(qos: .userInteractive).async {
                let ok = ScreenLock.lock()
                DispatchQueue.main.async { [self] in
                    // Black again in the meantime.
                    if round == mine { lift() }
                    done(ok)
                }
            }
        }
    }

    private func lift() {
        timer?.invalidate(); timer = nil
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), loop, .commonModes)
            CFMachPortInvalidate(t)
            tap = nil; loop = nil
        }
        CGDisplayRestoreColorSyncSettings()
    }

    // The screens

    static func screens() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    /// Reads the table back, because some screens, such as those on USB adapters, may ignore it.
    static func isBlack(_ d: CGDirectDisplayID) -> Bool {
        let size = CGDisplayGammaTableCapacity(d)
        guard size > 0 else { return false }
        var r = [CGGammaValue](repeating: 1, count: Int(size)), g = r, b = r, n: UInt32 = 0
        guard CGGetDisplayTransferByTable(d, size, &r, &g, &b, &n) == .success, n > 0 else { return false }
        return [r, g, b].allSatisfy { $0.prefix(Int(n)).allSatisfy { $0 < 0.001 } }
    }

    /// True when every screen that is on is black.
    private static func blacken() -> Bool {
        // Only a virtual screen: nobody can see anything.
        let online = screens(), all = online.filter { $0 != VirtualScreen.current }
        for d in all where !isBlack(d) {
            let size = CGDisplayGammaTableCapacity(d), zero = [CGGammaValue](repeating: 0, count: Int(max(1, size)))
            if size > 0 { CGSetDisplayTransferByTable(d, size, zero, zero, zero) }
        }
        return !online.isEmpty && all.allSatisfy { isBlack($0) || CGDisplayIsAsleep($0) != 0 }
    }

    // The keyboard and mouse

    private func block() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                    .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel, .tabletPointer, .tabletProximity]
        let gestures: [NSEvent.EventType] = [.gesture, .magnify, .swipe, .rotate, .smartMagnify, .pressure]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue } | gestures.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, me in
            guard let me else { return Unmanaged.passUnretained(e) }
            return Unmanaged<Cover>.fromOpaque(me).takeUnretainedValue().blocks(type, e) ? nil : Unmanaged.passUnretained(e)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        loop = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), loop, .commonModes)
        return true
    }

    /// Only what comes from a device. The viewer's input, and that of other programs, has the process that made it.
    func blocks(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard e.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return false }
        if KeyGrab.isWayOut(type, e), e.getIntegerValueField(.keyboardEventAutorepeat) == 0 { onWayOut() }
        return true
    }
}

enum ScreenLock {
    static var isLocked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true }

    /// Not documented by Apple, but Control-Command-Q depends on the keyboard layout and can be turned off.
    private static let system: (@convention(c) () -> Int32)? = {
        guard let l = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW), let f = dlsym(l, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(f, to: (@convention(c) () -> Int32).self)
    }()
    static var available: Bool { system != nil }

    /// Waits until this Mac is locked, up to two seconds. Not on the main thread, except when quitting.
    static func lock() -> Bool {
        if isLocked { return true }
        if let system { _ = system() } else {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 12, keyDown: down)
                e?.flags = [.maskControl, .maskCommand]
                e?.post(tap: .cghidEventTap)
            }
        }
        for _ in 0..<40 { if isLocked { return true }; usleep(50_000) }
        return isLocked
    }
}

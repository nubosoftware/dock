// When an update is installed. It restarts the app, so never during a session, and somebody has to be able to come back
// afterwards. What finds, checks and replaces the app is in Updater.swift. An app built from source has only this file.
import AppKit

/// Everything here is on the main thread.
final class Updates {
    /// Without a session for this long, an update is installed by itself.
    static let quiet = (Bundle.main.object(forInfoDictionaryKey: "NuboDockQuietSeconds") as? Double) ?? 600
    /// After a click, only for a viewer that lost its connection and comes back.
    static let afterClick = 60.0
    /// The app should have quit by then.
    static let patience = 120.0

    /// This build can update itself.
    var present = false
    /// The switch. Sparkle keeps it.
    var automatic = false { didSet { if automatic != oldValue { onAutomatic(automatic); onChange(); tick() } } }
    var onAutomatic: (Bool) -> Void = { _ in }
    var onChange: () -> Void = {}
    /// Looks for a new version, and shows what it finds.
    var check: () -> Void = {}
    /// A session, or something that a restart would break.
    var busy: () -> Bool = { false }
    /// Lets nobody in any more. False if somebody was faster.
    var close: () -> Bool = { true }
    var reopen: () -> Void = {}
    /// Just before the app quits.
    var onInstall: () -> Void = {}
    /// Makes sure that the app runs again. Returns how to call that off.
    var arm: () -> () -> Void = { RestartGuard.arm() }
    /// Seconds. It does not jump when somebody sets the clock.
    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }

    private struct Waiting { let version: String; var clicked: Bool; let install: () -> Void }
    private var found: String?, waiting: Waiting?, timer: Timer?
    private var started = 0.0, lastBusy: Double?, installingSince: Double?, disarm: (() -> Void)?
    var installing: Bool { installingSince != nil }
    var isWaiting: Bool { waiting != nil }

    func start() { started = clock() }

    /// A session began or ended.
    func touch() { lastBusy = clock() }

    func available(_ version: String) { found = version; onChange() }

    /// It was downloaded and checked. `install` replaces the app, and can be called again if the app did not quit.
    func ready(_ version: String, clicked: Bool, install: @escaping () -> Void) {
        found = nil
        waiting = Waiting(version: version, clicked: clicked, install: install)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 2
        onChange()
        tick()
    }

    func installNow() { waiting?.clicked = true; onChange(); tick() }

    /// The updater ended without installing.
    func dropped() {
        found = nil; waiting = nil
        timer?.invalidate(); timer = nil
        giveUp()
        onChange()
    }

    func tick() {
        let now = clock()
        if let since = installingSince {
            if now - since >= Self.patience { giveUp(); lastBusy = now; onChange() }
            return
        }
        if busy() { lastBusy = now; return }
        guard let w = waiting, w.clicked || automatic else { return }
        let quiet = w.clicked ? lastBusy.map { now - $0 >= Self.afterClick } ?? true : now - max(started, lastBusy ?? started) >= Self.quiet
        guard quiet else { return }
        guard close() else { lastBusy = now; return }
        installingSince = now
        disarm = arm()
        onChange()
        onInstall()
        w.install()
    }

    private func giveUp() {
        guard installing else { return }
        installingSince = nil
        disarm?(); disarm = nil
        reopen()
    }

    /// For the main window. The button is nil when there is nothing to do.
    var note: (text: String, button: String?)? {
        if let found { return ("Version \(found) is available.", "Update…") }
        guard let w = waiting else { return nil }
        if installing { return ("Installing version \(w.version)…", nil) }
        if w.clicked { return ("Version \(w.version) will be installed a minute after the session ends.", nil) }
        if !automatic { return ("Version \(w.version) is ready.", busy() ? "Install After This Session" : "Install") }
        return ("Version \(w.version) will be installed when no Mac has been connected for \(Int(Self.quiet / 60)) minutes.", busy() ? "Install After This Session" : "Install Now")
    }
    func press() { if found != nil { check() } else { installNow() } }

    /// Without this, macOS asks for an administrator's password, and nobody may be there to type it.
    static var needsPassword: Bool {
        let app = Bundle.main.bundleURL, files = FileManager.default
        return !files.isWritableFile(atPath: app.path) || !files.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }
}

/// Opens the app again if it is not running a minute after it quit for an update. Sparkle opens the new version itself, but
/// if it cannot replace the old one at the last moment, it leaves the app closed, and nobody could reach this Mac.
enum RestartGuard {
    private static let script = """
        n=0; while kill -0 "$0" 2>/dev/null; do n=$((n+1)); [ $n -lt 180 ] || exit 0; sleep 1; done
        for i in 1 2 3; do sleep 60; ps -axo comm= | grep -qxF "$2" && exit 0; /usr/bin/open "$1"; done
        """
    static func arm() -> () -> Void {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "\(getpid())", Bundle.main.bundlePath, Bundle.main.executablePath ?? ""]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { NSLog("Nubo Dock: nothing watches the restart: %@", error.localizedDescription) }
        return { if p.isRunning { p.terminate() } }
    }
}

/// On a disk image, or where macOS runs an app that was never moved, it cannot be updated or opened at login.
func readOnlyPlace(_ u: URL) -> Bool {
    var s = statfs()
    return statfs(u.path, &s) == 0 && s.f_flags & UInt32(MNT_RDONLY) != 0
}

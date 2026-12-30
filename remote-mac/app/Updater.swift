// Finds, checks and installs new versions with Sparkle. Only in builds made with UPDATE_FEED and UPDATE_KEY (build.sh), so that
// an app built from source never replaces itself with ours.
#if UPDATES
import AppKit
import Sparkle

final class Updater: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private let updates: Updates
    private var controller: SPUStandardUpdaterController!

    init(_ u: Updates) {
        updates = u
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        let sparkle = controller.updater
        // The system would send the languages of this Mac.
        sparkle.httpHeaders = ["Accept-Language": "en"]
        u.automatic = sparkle.automaticallyDownloadsUpdates
        u.onAutomatic = { on in
            sparkle.automaticallyDownloadsUpdates = on
            if on && !sparkle.sessionInProgress { sparkle.checkForUpdatesInBackground() }
        }
        u.check = { [weak self] in NSApp.activate(); self?.controller.checkForUpdates(nil) }
        // Not with the controller's own start, which shows an alert when it fails: the app has to work without updates.
        do { try sparkle.start(); u.present = true } catch { NSLog("Nubo Dock: no updates: %@", error.localizedDescription) }
        u.start()
    }

    /// With the switch on. Sparkle also installs it when somebody quits the app.
    func updater(_ s: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        updates.ready(item.displayVersionString, clicked: false, install: install)
        return true
    }

    /// After a click on "Install and Relaunch", which may come from the other Mac. Sparkle asks here for the one above too.
    func updater(_ s: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock install: @escaping () -> Void) -> Bool {
        if updates.installing { return false }
        // Not from inside this call: Sparkle has to hear the answer first.
        DispatchQueue.main.async { self.updates.ready(item.displayVersionString, clicked: true, install: install) }
        return true
    }

    func updater(_ s: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: Error?) { updates.dropped() }

    // A new version that was found by itself is only a line in the window: an alert could cover the screen of a Mac in use.
    var supportsGentleScheduledUpdateReminders: Bool { true }
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus: Bool) -> Bool { false }
    func standardUserDriverWillHandleShowingUpdate(_ sparkleShows: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !sparkleShows { updates.available(update.displayVersionString) }
    }
    /// Its own alert has a box for automatic updates too.
    func standardUserDriverWillFinishUpdateSession() { updates.automatic = controller.updater.automaticallyDownloadsUpdates }
}
#endif

import AppKit
import Sparkle

/// The live updater (sales task 5): Sparkle's standard updater and windows.
/// Made only when the app launches; tests use a fake AppUpdates and never load it.
/// Haris has no Dock icon, so a daily find waits on the sidebar's button
/// (Sparkle's "gentle reminders") unless Haris has only just started.
final class SparkleUpdates: NSObject, AppUpdates, SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?
    private var notice = UpdateNotice()
    private var observers: [UInt64: () -> Void] = [:]
    private var next: UInt64 = 0
    private var watching: [NSKeyValueObservation] = []

    override init() {
        super.init()
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
        self.controller = controller
        watching = [
            controller.updater.observe(\.canCheckForUpdates) { [weak self] _, _ in self?.changed() },
            controller.updater.observe(\.automaticallyChecksForUpdates) { [weak self] _, _ in self?.changed() }
        ]
    }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }
    var canCheck: Bool { controller?.updater.canCheckForUpdates ?? false }
    var updateFound: Bool { notice.found }

    func checkNow() {
        // A menu bar app: bring Sparkle's window in front of the app the user is in.
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }
    func observe(_ changed: @escaping () -> Void) -> UInt64 {
        next &+= 1
        observers[next] = changed
        return next
    }
    func removeObserver(_ token: UInt64) { observers[token] = nil }

    private func changed() {
        guard Thread.isMainThread else { return DispatchQueue.main.async { [weak self] in self?.changed() } }
        observers.values.forEach { $0() }
    }

    // MARK: - SPUStandardUserDriverDelegate

    var supportsGentleScheduledUpdateReminders: Bool { true }
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        UpdateNotice.sparkleShowsScheduledUpdate(immediateFocus: immediateFocus)
    }
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        notice.willShow(userInitiated: state.userInitiated, shownBySparkle: handleShowingUpdate)
        changed()
    }
    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        notice.userLooked()
        changed()
    }
    func standardUserDriverWillFinishUpdateSession() {
        notice.sessionEnded()
        changed()
    }
}

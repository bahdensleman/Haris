import Foundation

/// What the window, the menus and Settings need from the updater (sales task 5):
/// Sparkle in the app, a fake in tests, so tests never reach the network.
protocol AppUpdates: AnyObject {
    /// Haris looks for a new version about once a day; the user can turn it off in Startup.
    var automaticallyChecks: Bool { get set }
    /// False while a check or an update is already under way.
    var canCheck: Bool { get }
    /// A scheduled check found an update that Haris hasn't shown yet.
    var updateFound: Bool { get }
    /// Looks for an update now, or shows the one already found.
    func checkNow()
    func observe(_ changed: @escaping () -> Void) -> UInt64
    func removeObserver(_ token: UInt64)
}

/// When an update found by a scheduled check is shown, and when the sidebar says so instead.
struct UpdateNotice {
    private(set) var found = false
    /// Sparkle shows a scheduled find itself only right after Haris starts (its "immediate focus").
    /// Later finds wait quietly on the sidebar's button instead of popping up a window.
    static func sparkleShowsScheduledUpdate(immediateFocus: Bool) -> Bool { immediateFocus }
    /// A check the user asked for, or one Sparkle shows itself, is answered on screen at once.
    mutating func willShow(userInitiated: Bool, shownBySparkle: Bool) {
        if !userInitiated && !shownBySparkle { found = true }
    }
    mutating func userLooked() { found = false }
    mutating func sessionEnded() { found = false }
}

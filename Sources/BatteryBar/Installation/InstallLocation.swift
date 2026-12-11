import AppKit
import Security
import BatteryBarCore

/// Where this copy of Haris runs from (task 1.8, light version). Haris only
/// says so and offers Show in Finder; it never copies, moves or relaunches itself.
enum InstallLocation: Equatable {
    case installed, diskImage, downloads
    /// macOS ran a quarantined copy from a random read-only folder.
    case translocated
    case elsewhere
    /// A local or development build: never nudged.
    case development

    enum RevealTarget: Equatable { case select(URL), open(URL) }

    /// The bundle's canonical path decides, never a substring of it.
    static func assess(bundleURL: URL, homeDirectory: String, isRelease: Bool,
                       resolve: (URL) -> URL = InstallLocation.canonical) -> InstallLocation {
        guard isRelease, bundleURL.pathExtension == "app" else { return .development }
        let path = resolve(bundleURL).path
        if (path as NSString).pathComponents.contains("AppTranslocation") { return .translocated }
        if path.hasPrefix("/Applications/") { return .installed }
        if path.hasPrefix("/Volumes/") { return .diskImage }
        if path.hasPrefix(homeDirectory + "/Downloads/") { return .downloads }
        return .elsewhere
    }

    /// Developer ID builds carry a team; local builds are ad-hoc signed. The
    /// owner's try may force the check with HARIS_INSTALL_CHECK=1.
    static func isRelease(teamIdentifier: String?, environment: [String: String]) -> Bool {
        !(teamIdentifier ?? "").isEmpty || environment["HARIS_INSTALL_CHECK"] == "1"
    }

    /// The signing team of the bundle at `url`, or nil when it has none.
    static func teamIdentifier(of url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any] else { return nil }
        return values[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// The real path: `..` removed and links followed.
    static func canonical(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }

    var needsMove: Bool { self != .installed && self != .development }

    var alertBody: String {
        let place: String
        switch self {
        case .diskImage: place = "Haris is running from a disk image or another drive."
        case .downloads: place = "Haris is running from Downloads."
        default: place = "Haris is running outside the Applications folder."
        }
        return place + " Updates and Launch at Login work only from the Applications folder.\n\n"
            + "Quit Haris, drag it to Applications, then open it from there."
    }

    static let settingsLine = "Haris isn't in Applications, so it can't update itself or launch at login."

    /// A translocated folder means nothing to the user, so open Applications instead.
    func revealTarget(bundleURL: URL) -> RevealTarget {
        self == .translocated ? .open(URL(fileURLWithPath: "/Applications", isDirectory: true)) : .select(bundleURL)
    }

    static func reveal(_ target: RevealTarget) {
        switch target {
        case .select(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .open(let url): NSWorkspace.shared.open(url)
        }
    }
}

/// Asks once per launch, and only when the user opened Haris: a login launch
/// waits until the user opens it. Main thread only.
final class InstallNudge {
    static let title = "Move Haris to Applications"
    private let location: InstallLocation
    private let ask: (InstallLocation) -> Bool
    private let reveal: (InstallLocation) -> Void
    private let schedule: (@escaping () -> Void) -> Void
    private let canPresent: () -> Bool
    private let terminating: () -> Bool
    private var asked = false
    private var pending = false

    /// `ask` returns true for Show in Finder.
    init(location: InstallLocation, ask: @escaping (InstallLocation) -> Bool, reveal: @escaping (InstallLocation) -> Void,
         schedule: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         canPresent: @escaping () -> Bool = { true }, terminating: @escaping () -> Bool = { false }) {
        self.location = location; self.ask = ask; self.reveal = reveal
        self.schedule = schedule; self.canPresent = canPresent; self.terminating = terminating
    }

    func launched(_ reason: WindowLaunchReason) {
        if reason == .manual { userOpened() }
    }

    /// Always deferred out of the caller, so it never runs inside a launch or
    /// window-opening call; repeated requests share one pending alert.
    func userOpened() {
        guard location.needsMove, !asked, !pending else { return }
        pending = true
        schedule { [weak self] in self?.present() }
    }

    private func present() {
        pending = false
        // Another modal window or a quit: wait for the next time the user opens Haris.
        guard !asked, !terminating(), canPresent() else { return }
        asked = true
        if ask(location) { reveal(location) }
    }

    /// The standard alert: Show in Finder, or Not Now (also Escape). Quitting
    /// while it is open still reaches applicationShouldTerminate.
    static func makeAlert(_ location: InstallLocation) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = location.alertBody
        alert.addButton(withTitle: "Show in Finder")
        alert.addButton(withTitle: "Not Now").keyEquivalent = "\u{1b}"
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    static func alert(_ location: InstallLocation) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return makeAlert(location).runModal() == .alertFirstButtonReturn
    }

    /// No other modal window or sheet is showing.
    static func noOtherModal() -> Bool {
        NSApp.modalWindow == nil && !NSApp.windows.contains { $0.attachedSheet != nil }
    }
}

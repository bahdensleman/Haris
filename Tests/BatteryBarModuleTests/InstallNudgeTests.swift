import XCTest
import AppKit
@testable import BatteryBar
import BatteryBarCore

/// Task 1.8, light version (Issue #270): Haris says when it runs outside
/// Applications and offers Show in Finder. It never copies, moves, replaces or
/// relaunches anything. Logical paths go through a fake resolver; only the
/// live resolver's own test touches disk, inside an isolated temporary folder.
final class InstallNudgeTests: XCTestCase {
    private let home = "/Users/someone"
    private let bundle = URL(fileURLWithPath: "/Users/someone/Downloads/Haris.app")

    /// Links the fake resolver follows: logical paths, never real files.
    private var links: [String: String] = [:]
    private func assess(_ path: String, release: Bool = true) -> InstallLocation {
        InstallLocation.assess(bundleURL: URL(fileURLWithPath: path), homeDirectory: home, isRelease: release) { [links] url in
            let path = url.standardizedFileURL.path
            return URL(fileURLWithPath: links[path] ?? path)
        }
    }

    // MARK: - Where Haris runs from

    func testTheCanonicalPathDecidesNotASubstring() {
        XCTAssertEqual(assess("/Applications/Haris.app"), .installed)
        XCTAssertEqual(assess("/Applications/Utilities/Haris.app"), .installed, "A subfolder of Applications is installed")
        XCTAssertEqual(assess("/Volumes/Haris/Haris.app"), .diskImage)
        XCTAssertEqual(assess(home + "/Downloads/Haris.app"), .downloads)
        XCTAssertEqual(assess(home + "/Downloads/Haris 2/Haris.app"), .downloads)
        XCTAssertEqual(assess("/private/var/folders/ab/cd/T/AppTranslocation/1234-ABCD/d/Haris.app"), .translocated,
                       "macOS ran a quarantined copy from a random folder")
        for path in ["/ApplicationsCopy/Haris.app", "/Applications/../private/tmp/Haris.app", home + "/Applications/Haris.app",
                     home + "/Desktop/Haris.app", "/Users/Applications/Haris.app", "/tmp/Applications/Haris.app"] {
            XCTAssertEqual(assess(path), .elsewhere, path)
        }
    }

    func testLinksAreFollowedBeforeDeciding() {
        links = ["/Users/someone/Desktop/Haris.app": "/Applications/Haris.app",
                 "/Applications/Linked.app": "/Users/someone/Downloads/Haris.app"]
        XCTAssertEqual(assess(home + "/Desktop/Haris.app"), .installed, "A link to the installed copy")
        XCTAssertEqual(assess("/Applications/Linked.app"), .downloads, "A link inside Applications to a copy elsewhere")
    }

    func testTheLiveResolverFollowsRealLinksInAnIsolatedFolder() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("InstallNudge-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("Real/Haris.app")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(InstallLocation.canonical(link).lastPathComponent, "Haris.app")
        XCTAssertEqual(InstallLocation.canonical(link).deletingLastPathComponent().lastPathComponent, "Real")
        XCTAssertEqual(InstallLocation.canonical(root.appendingPathComponent("Real/../Real/Haris.app")).lastPathComponent, "Haris.app")
    }

    func testLocalAndDevelopmentBuildsAreNeverNudged() {
        for path in ["/Volumes/Haris/Haris.app", home + "/Projects/BatteryBar/Haris.app", home + "/Downloads/Haris.app"] {
            XCTAssertEqual(assess(path, release: false), .development, "A local build: \(path)")
        }
        XCTAssertEqual(assess(home + "/Projects/BatteryBar/.build/debug"), .development, "An unbundled executable")
        XCTAssertFalse(InstallLocation.development.needsMove)
        XCTAssertFalse(InstallLocation.installed.needsMove)
        for location in [InstallLocation.diskImage, .downloads, .translocated, .elsewhere] {
            XCTAssertTrue(location.needsMove, "\(location)")
        }
    }

    func testOnlyReleaseSignedCopiesOrTheOwnersOverrideAreChecked() {
        XCTAssertTrue(InstallLocation.isRelease(teamIdentifier: "ABCDE12345", environment: [:]), "Developer ID signed")
        XCTAssertFalse(InstallLocation.isRelease(teamIdentifier: nil, environment: [:]), "Ad-hoc local build")
        XCTAssertFalse(InstallLocation.isRelease(teamIdentifier: "", environment: [:]))
        XCTAssertTrue(InstallLocation.isRelease(teamIdentifier: nil, environment: ["HARIS_INSTALL_CHECK": "1"]),
                      "The owner's try can force the check on a local build")
        XCTAssertFalse(InstallLocation.isRelease(teamIdentifier: nil, environment: ["HARIS_INSTALL_CHECK": "yes"]))
    }

    // MARK: - The words

    func testTheAlertNamesThePlaceAndTheWayToFixIt() {
        let rest = " Updates and Launch at Login work only from the Applications folder.\n\nQuit Haris, drag it to Applications, then open it from there."
        XCTAssertEqual(InstallNudge.title, "Move Haris to Applications")
        XCTAssertEqual(InstallLocation.diskImage.alertBody, "Haris is running from a disk image or another drive." + rest)
        XCTAssertEqual(InstallLocation.downloads.alertBody, "Haris is running from Downloads." + rest)
        XCTAssertEqual(InstallLocation.translocated.alertBody, "Haris is running outside the Applications folder." + rest)
        XCTAssertEqual(InstallLocation.elsewhere.alertBody, "Haris is running outside the Applications folder." + rest)
        XCTAssertEqual(InstallLocation.settingsLine, "Haris isn't in Applications, so it can't update itself or launch at login.")
    }

    func testShowInFinderSelectsTheAppOrOpensApplicationsForARandomFolder() {
        XCTAssertEqual(InstallLocation.downloads.revealTarget(bundleURL: bundle), .select(bundle))
        XCTAssertEqual(InstallLocation.diskImage.revealTarget(bundleURL: bundle), .select(bundle))
        XCTAssertEqual(InstallLocation.elsewhere.revealTarget(bundleURL: bundle), .select(bundle))
        XCTAssertEqual(InstallLocation.translocated.revealTarget(bundleURL: bundle), .open(URL(fileURLWithPath: "/Applications")),
                       "The random folder means nothing to the user")
    }

    // MARK: - When the alert appears

    private final class Recorder {
        var asked: [InstallLocation] = []
        var revealed: [InstallLocation] = []
        var answer = true
        var scheduled: [() -> Void] = []
        var canPresent = true
        var terminating = false
        /// Runs the deferred presentations, as the main queue would.
        func drain() { while !scheduled.isEmpty { scheduled.removeFirst()() } }
    }
    private func nudge(_ location: InstallLocation, _ r: Recorder) -> InstallNudge {
        InstallNudge(location: location, ask: { r.asked.append($0); return r.answer }, reveal: { r.revealed.append($0) },
                     schedule: { r.scheduled.append($0) }, canPresent: { r.canPresent }, terminating: { r.terminating })
    }

    func testAManualLaunchAsksOnceAndShowInFinderReveals() {
        let r = Recorder()
        let n = nudge(.downloads, r)
        n.launched(.manual); n.launched(.manual); n.userOpened()
        XCTAssertEqual(r.asked, [], "Never shown inside the launch or open call")
        XCTAssertEqual(r.scheduled.count, 1, "Repeated requests share one pending alert")
        r.drain(); n.userOpened(); r.drain()
        XCTAssertEqual(r.asked, [.downloads], "Once per launch")
        XCTAssertEqual(r.revealed, [.downloads])
    }

    func testNotNowRevealsNothingAndDoesNotAskAgain() {
        let r = Recorder(); r.answer = false
        let n = nudge(.diskImage, r)
        n.launched(.manual); r.drain(); n.userOpened(); r.drain()
        XCTAssertEqual(r.asked, [.diskImage])
        XCTAssertEqual(r.revealed, [], "Not Now and Escape change nothing")
    }

    func testALoginLaunchWaitsUntilTheUserOpensHaris() {
        for reason in [WindowLaunchReason.loginItem, .unknown] {
            let r = Recorder()
            let n = nudge(.elsewhere, r)
            n.launched(reason); r.drain()
            XCTAssertEqual(r.asked, [], "\(reason): a quiet launch never steals focus")
            n.userOpened()
            XCTAssertEqual(r.asked, [], "\(reason): deferred out of the open call too")
            n.userOpened(); r.drain()
            XCTAssertEqual(r.asked, [.elsewhere], "\(reason): asked once the user opens Haris")
        }
    }

    func testAnInstalledOrLocalCopyIsNeverAsked() {
        for location in [InstallLocation.installed, .development] {
            let r = Recorder()
            let n = nudge(location, r)
            n.launched(.manual); n.userOpened(); r.drain()
            XCTAssertEqual(r.asked, [], "\(location)")
            XCTAssertEqual(r.revealed, [])
        }
    }

    func testAnotherModalWindowOrQuittingDefersOrCancelsTheAlert() {
        let r = Recorder(); r.canPresent = false
        let n = nudge(.elsewhere, r)
        n.launched(.manual); r.drain()
        XCTAssertEqual(r.asked, [], "Never on top of another modal window or sheet")
        r.canPresent = true; n.userOpened(); r.drain()
        XCTAssertEqual(r.asked, [.elsewhere], "Shown the next time the user opens Haris")

        let quitting = Recorder(); quitting.terminating = true
        let q = nudge(.elsewhere, quitting)
        q.launched(.manual); quitting.drain()
        XCTAssertEqual(quitting.asked, [], "Not while Haris is quitting")
    }

    func testTheAlertNeverBlocksQuittingAndEscapeMeansNotNow() {
        let alert = InstallNudge.makeAlert(.downloads)
        XCTAssertFalse(alert.window.preventsApplicationTerminationWhenModal, "Quit still reaches applicationShouldTerminate")
        XCTAssertEqual(alert.messageText, "Move Haris to Applications")
        XCTAssertEqual(alert.informativeText, InstallLocation.downloads.alertBody)
        XCTAssertEqual(alert.buttons.map(\.title), ["Show in Finder", "Not Now"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
    }

    // MARK: - Settings › Startup

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    private func shown(_ view: NSView, _ id: String) -> NSView? {
        all(view).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor }
    }

    func testSettingsShowsTheLineAndButtonOnlyOutsideApplications() throws {
        let cases: [(InstallLocation?, Bool)] = [(.downloads, true), (.translocated, true), (.diskImage, true),
                                                 (.installed, false), (.development, false), (nil, false)]
        for (location, outside) in cases {
            var reveals = 0
            let page = SettingsPageController(commands: { nil }, login: { nil }, install: { location }, revealInstall: { reveals += 1 })
            page.attach(); defer { page.detach() }
            let line = shown(page.view, "settings.install.detail") as? NSTextField
            let button = shown(page.view, "settings.install.show") as? NSButton
            guard outside else {
                XCTAssertNil(line, "\(String(describing: location)): no line"); XCTAssertNil(button); continue
            }
            XCTAssertEqual(line?.stringValue, InstallLocation.settingsLine, "\(String(describing: location))")
            let show = try XCTUnwrap(button, "\(String(describing: location)): Show in Finder")
            XCTAssertEqual(show.title, "Show in Finder")
            _ = (show.target as? NSObject)?.perform(show.action, with: show)
            XCTAssertEqual(reveals, 1, "The button reveals Haris once")
        }
    }

    func testTheComposedWindowShowsTheLineFromTheBoundLocation() throws {
        var root: NSView?
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() })
        defer { window.shutdown(); runtime.shutdown() }
        var reveals = 0
        window.bindInstall(.downloads, reveal: { reveals += 1 })
        window.open(); window.select(.settings)
        let view = try XCTUnwrap(root)
        XCTAssertEqual((shown(view, "settings.install.detail") as? NSTextField)?.stringValue, InstallLocation.settingsLine)
        let show = try XCTUnwrap(shown(view, "settings.install.show") as? NSButton)
        _ = (show.target as? NSObject)?.perform(show.action, with: show)
        XCTAssertEqual(reveals, 1)
    }
}

import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #385: How to Uninstall… in Settings › Help opens the uninstall guide on the
/// Haris site. The window gets fake openers that only count; nothing here opens a page,
/// a message or anything else outside the test.
final class UninstallGuideTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }

    private final class Fixture {
        var root: NSView?
        var window: MainWindowController!
        var uninstall = 0, contacted = 0, reported = 0
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        init() {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                contactSupport: { [unowned self] in contacted += 1 }, reportProblem: { [unowned self] in reported += 1 },
                openUninstallGuide: { [unowned self] in uninstall += 1 })
            window.open()
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
        func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
        func find(_ id: String) -> NSView? { all(root).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor } }
    }

    private func click(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) {
        guard let action = button.action, let target = button.target as? NSObject else {
            return XCTFail("\(button.title) does nothing", file: file, line: line)
        }
        _ = target.perform(action, with: button)
    }

    // MARK: - The button in the Help card

    func testTheHelpCardOffersHowToUninstallAfterReportAProblem() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let card = try XCTUnwrap(f.find("settings.card.help"), "No Help card")
        let button = try XCTUnwrap(f.find("settings.help.uninstall") as? NSButton, "No How to Uninstall… button")
        XCTAssertEqual(button.title, "How to Uninstall…")
        XCTAssertEqual(button.bezelStyle, .rounded, "A rounded push button, like its siblings")
        XCTAssertTrue(button.isDescendant(of: card), "In the Help card")
        let ids = f.all(card).compactMap { ($0 as? NSButton)?.accessibilityIdentifier() }
        XCTAssertEqual(ids, ["settings.help.contact", "settings.help.report", "settings.help.uninstall"],
                       "Contact Support…, Report a Problem…, then How to Uninstall…")
    }

    func testHowToUninstallOpensTheGuideOnceAndNothingElse() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let button = try XCTUnwrap(f.find("settings.help.uninstall") as? NSButton, "No How to Uninstall… button")
        click(button)
        XCTAssertEqual(f.uninstall, 1, "One click opens the guide once")
        XCTAssertEqual(f.contacted, 0, "No support message")
        XCTAssertEqual(f.reported, 0, "No problem report")
    }

    func testTheOtherHelpButtonsDoNotOpenTheGuide() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        click(try XCTUnwrap(f.find("settings.help.contact") as? NSButton))
        click(try XCTUnwrap(f.find("settings.help.report") as? NSButton))
        XCTAssertEqual(f.contacted, 1)
        XCTAssertEqual(f.reported, 1)
        XCTAssertEqual(f.uninstall, 0, "Contact Support… and Report a Problem… leave the guide closed")
    }

    func testHowToUninstallOpensNothingOnceSettingsIsClosedOrHarisQuits() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let button = try XCTUnwrap(f.find("settings.help.uninstall") as? NSButton, "No How to Uninstall… button")
        f.window.select(.overview)
        click(button)
        XCTAssertEqual(f.uninstall, 0, "Settings is no longer shown")
        f.window.openSettings()
        f.window.shutdown()
        click(button)
        XCTAssertEqual(f.uninstall, 0, "Haris is quitting")
    }

    func testHowToUninstallFollowsReportAProblemInTheTabLoop() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let report = try XCTUnwrap(f.find("settings.help.report"))
        let button = try XCTUnwrap(f.find("settings.help.uninstall"), "No How to Uninstall… button")
        XCTAssertTrue(report.nextKeyView === button, "Tab goes from Report a Problem… to How to Uninstall…")
        XCTAssertNotNil(button.nextKeyView, "Tab goes on from How to Uninstall…")
        let first = try XCTUnwrap(f.find("settings.card.appearance").flatMap { card in f.all(card).first { $0 is NSSegmentedControl } })
        var seen: [NSView] = []
        var next: NSView? = first
        while let view = next, !seen.contains(where: { $0 === view }), seen.count < 200 { seen.append(view); next = view.nextKeyView }
        XCTAssertTrue(seen.contains { $0 === button }, "Tab from the top of the page reaches How to Uninstall…")
    }

    // MARK: - The page

    func testTheGuideIsTheUninstallPageOnTheHarisSite() {
        XCTAssertEqual(UninstallGuide.url.absoluteString, "https://haris.bysamra.com/uninstall/")
        let parts = URLComponents(url: UninstallGuide.url, resolvingAgainstBaseURL: false)
        XCTAssertEqual(parts?.scheme, "https")
        XCTAssertEqual(parts?.host, "haris.bysamra.com")
        XCTAssertEqual(parts?.path, "/uninstall/")
        XCTAssertNil(parts?.query, "Nothing about this Mac or this copy goes with it")
        XCTAssertNil(parts?.fragment)
    }

    func testOpeningHandsTheGuideToTheOpenerOnce() {
        var opened: [URL] = []
        UninstallGuide.open(using: { opened.append($0) })
        XCTAssertEqual(opened, [URL(string: "https://haris.bysamra.com/uninstall/")!])
    }

    // MARK: - The live app

    func testTheLiveAppOpensTheRealGuide() throws {
        let guide = try text("Sources/BatteryBar/MainWindow/UninstallGuide.swift")
        XCTAssertTrue(guide.contains("NSWorkspace.shared.open"), "The real guide opens in the user's browser")
        let window = try text("Sources/BatteryBar/MainWindow/MainWindowController.swift")
        XCTAssertTrue(window.contains("openUninstallGuide: @escaping () -> Void = UninstallGuide.open"),
                      "The live window (MainWindowController.live keeps compose's default) opens the real guide")
        XCTAssertTrue(window.contains("openUninstallGuide: { owner?.openUninstallGuide() }"),
                      "compose hands the Settings page the window's opener")
        let settings = try text("Sources/BatteryBar/Settings/SettingsView.swift")
        XCTAssertTrue(settings.contains("openUninstallGuide: @escaping () -> Void = {}"),
                      "The Settings page controller's own default is inert, so a test can never open a real page")
        XCTAssertFalse(settings.contains("UninstallGuide.open"), "Only the window decides to open the real guide")
        for path in ["Sources/BatteryBar/MainWindow/MainWindowController.swift", "Sources/BatteryBar/AppDelegate.swift"] {
            let body = try text(path).replacingOccurrences(of: " ", with: "")
            XCTAssertFalse(body.contains("openUninstallGuide:{}"), "\(path) passes an empty opener on the live path")
        }
        let app = try text("Sources/BatteryBar/AppDelegate.swift")
        XCTAssertTrue(app.contains("MainWindowController.live"), "The app's window is the live one")
        for line in app.components(separatedBy: "\n") where line.contains("openUninstallGuide") {
            XCTAssertTrue(line.contains("UninstallGuide.open"), "The app passes the real guide: \(line)")
        }
    }
}

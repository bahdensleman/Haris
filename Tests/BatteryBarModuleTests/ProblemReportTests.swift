import XCTest
import AppKit
@testable import BatteryBar
import BatteryBarCore

/// Task 1.12, report only (Issue #273): Report a Problem previews a fixed,
/// typed set of details and opens them in a new message only on request.
/// Synthetic state and a fake mail opener; Mail is never opened.
final class ProblemReportTests: XCTestCase {
    private let system = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1)

    private func report(version: String? = "1.1.0", build: String? = "101", architecture: ProblemReport.Architecture = .arm64,
                        driveHealth: DiskHealthState? = .verified,
                        notifications: NotificationPermission? = .denied, history: ReportsHistoryState? = .saved) -> ProblemReport {
        ProblemReport.make(version: version, build: build, system: system, architecture: architecture,
                           driveHealth: driveHealth, notifications: notifications, history: history)
    }

    /// One line, or nil when the report has fewer lines: a missing line fails instead of crashing.
    private func line(_ report: ProblemReport, _ index: Int) -> String? {
        report.lines.indices.contains(index) ? report.lines[index] : nil
    }

    // MARK: - What the report holds

    func testTheReportHoldsExactlyTheAllowlistedLines() {
        XCTAssertEqual(report().lines, [
            "Haris 1.1.0 (101)",
            "macOS 27.0.1 · arm64",
            "Drive health: No problems reported",
            "Notifications: Not allowed",
            "Reports history: Saved",
        ], "No dates, keys or any other field")
        XCTAssertEqual(ProblemReport.make(version: "1.1.0", build: "101", system: OperatingSystemVersion(majorVersion: 13, minorVersion: 6, patchVersion: 0),
                                          architecture: .x86_64, driveHealth: nil, notifications: nil, history: nil).lines,
                       ["Haris 1.1.0 (101)", "macOS 13.6 · x86_64", "Drive health: Not checked yet"],
                       "Missing owners leave their lines out; a drive that wasn't read says so")
    }

    func testUnsafeVersionTextBecomesUnknown() {
        for hostile in ["1.0\r\nBcc: someone@example.com", "/Users/someone/Haris.app", "https://example.com/x", "1.0 beta", "",
                        String(repeating: "9", count: 33), "1.0\u{0}", "1.0%0D%0ABcc"] {
            XCTAssertEqual(report(version: hostile).lines.first, "Haris unknown (101)", hostile.debugDescription)
            XCTAssertEqual(report(build: hostile).lines.first, "Haris 1.1.0 (unknown)", hostile.debugDescription)
        }
        XCTAssertEqual(report(version: nil, build: nil).lines.first, "Haris unknown (unknown)")
        XCTAssertEqual(report(version: "1.2.3-rc1+7").lines.first, "Haris 1.2.3-rc1+7 (101)", "Ordinary version text is kept")
        XCTAssertEqual(line(report(architecture: .unknown), 1), "macOS 27.0.1 · unknown")
    }

    func testEveryStateMapsToAFixedWord() {
        let drive: [(DiskHealthState, String)] = [(.verified, "No problems reported"), (.failing, "Drive reports a failure"),
            (.notSupported, "Drive check not supported"), (.notAvailable, "Drive check not available"),
            (.readError, "Couldn't read drive status"), (.incomplete, "Drive check incomplete")]
        for (state, word) in drive { XCTAssertEqual(line(report(driveHealth: state), 2), "Drive health: " + word) }
        let permission: [(NotificationPermission, String)] = [(.authorized, "Allowed"), (.denied, "Not allowed"),
            (.notDetermined, "Not asked yet"), (.unavailable, "Not available in this copy")]
        for (state, word) in permission { XCTAssertEqual(line(report(notifications: state), 3), "Notifications: " + word) }
        let history: [(ReportsHistoryState, String)] = [(.saved, "Saved"), (.saveFailed, "Couldn't save"),
            (.loadFailed, "Couldn't read"), (.newerVersion, "Saved by a newer version")]
        for (state, word) in history { XCTAssertEqual(line(report(history: state), 4), "Reports history: " + word) }
    }

    func testTheMailHasTheFixedAddressSubjectAndExactlyTheDetails() throws {
        let sample = report()
        let mail = try XCTUnwrap(URLComponents(url: sample.mailURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(mail.scheme, "mailto")
        XCTAssertEqual(mail.path, "support@bysamra.com")
        XCTAssertEqual(mail.queryItems?.map(\.name), ["subject", "body"], "No cc, bcc or other header")
        XCTAssertEqual(mail.queryItems?.first?.value, "Haris problem report")
        XCTAssertEqual(mail.queryItems?.last?.value, "\r\n\r\n\r\n--\r\n" + sample.lines.joined(separator: "\r\n"),
                       "Room to write above, then the previewed details")
    }

    // MARK: - The preview panel

    private final class Fixture {
        var source: ProblemReport
        var snapshots = 0
        var opened: [URL] = []
        var openWorks = true
        var presented = 0
        lazy var reporter = ProblemReporter(snapshot: { [unowned self] in snapshots += 1; return source },
                                            open: { [unowned self] in opened.append($0); return openWorks },
                                            present: { [unowned self] _ in presented += 1 })
        init(_ source: ProblemReport) { self.source = source }
        var panel: NSPanel? { reporter.panel }
        private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func find(_ id: String) -> NSView? {
            panel?.contentView.flatMap { all($0).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor } }
        }
        func press(_ id: String) {
            guard let button = find(id) as? NSButton, let action = button.action, let target = button.target as? NSObject else {
                return XCTFail("No button \(id)")
            }
            _ = target.perform(action, with: button)
        }
    }

    func testThePreviewIsExactlyWhatMailGetsEvenAfterStateChanges() throws {
        let f = Fixture(report())
        f.reporter.show()
        XCTAssertEqual(f.presented, 1)
        XCTAssertEqual(f.panel?.title, "Report a Problem")
        XCTAssertEqual((f.find("report.preview") as? NSTextField)?.stringValue, report().text)
        XCTAssertEqual((f.find("report.excluded") as? NSTextField)?.stringValue,
                       "Not included: files, logs, app names or device names.")
        XCTAssertEqual(f.opened, [], "Showing the preview opens nothing")
        f.source = report(notifications: .authorized, history: .saveFailed)
        f.reporter.show()
        XCTAssertEqual(f.snapshots, 1, "One frozen snapshot while the panel is open")
        XCTAssertEqual(f.presented, 2, "Showing again only brings the same panel forward")
        f.press("report.open")
        XCTAssertEqual(f.opened, [report().mailURL], "Mail gets exactly what was previewed")
        XCTAssertNil(f.panel, "The panel closes once Mail opens")
    }

    func testCancelCloseAndQuitOpenNothing() throws {
        let f = Fixture(report())
        f.reporter.show(); f.press("report.cancel")
        XCTAssertNil(f.panel)
        f.reporter.show()
        let panel = try XCTUnwrap(f.panel)
        let open = try XCTUnwrap(f.find("report.open") as? NSButton)
        panel.close()
        XCTAssertNil(f.panel, "Closing the panel is Cancel")
        _ = (open.target as? NSObject)?.perform(open.action, with: open)
        f.reporter.show()
        let late = try XCTUnwrap(f.find("report.open") as? NSButton)
        f.reporter.shutdown()
        XCTAssertNil(f.panel, "Quitting closes it")
        _ = (late.target as? NSObject)?.perform(late.action, with: late)
        f.reporter.show()
        XCTAssertNil(f.panel, "Nothing is shown once Haris is quitting")
        XCTAssertEqual(f.opened, [], "Cancel, close, a retained button and quit open nothing")
    }

    func testAnOldPanelsButtonCannotSendFromANewPanel() throws {
        let f = Fixture(report())
        f.reporter.show()
        let old = try XCTUnwrap(f.find("report.open") as? NSButton)
        f.press("report.cancel")
        f.source = report(notifications: .authorized)
        f.reporter.show()
        let current = try XCTUnwrap(f.panel)
        _ = (old.target as? NSObject)?.perform(old.action, with: old)
        XCTAssertEqual(f.opened, [], "A button kept from the earlier panel sends nothing")
        XCTAssertTrue(f.panel === current, "The new panel stays open")
        XCTAssertEqual((f.find("report.error") as? NSTextField)?.isHidden ?? true, true, "and shows no error")
    }

    func testAMailFailureKeepsTheSameReportAndSaysSo() throws {
        let f = Fixture(report())
        f.openWorks = false
        f.reporter.show(); f.press("report.open")
        XCTAssertNotNil(f.panel, "The panel stays")
        XCTAssertEqual((f.find("report.error") as? NSTextField)?.stringValue,
                       "Couldn't open your mail app. Email support@bysamra.com and include these details.")
        XCTAssertEqual((f.find("report.preview") as? NSTextField)?.stringValue, report().text)
        f.openWorks = true; f.press("report.open")
        XCTAssertEqual(f.opened, [report().mailURL, report().mailURL], "A retry sends the same report")
        XCTAssertNil(f.panel)
        XCTAssertEqual(f.snapshots, 1)
    }

    // MARK: - Where it is offered

    private func titles(_ menu: NSMenu) -> [String] {
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu.items.map(\.title)
    }

    func testEveryMenuOffersReportAProblemUnderContactSupport() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        var reported = 0, contacted = 0
        let separate = AppDelegate.makeModules(driver: runtime, identify: nil).map {
            ModuleController(module: $0, runtime: runtime, ui: ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in }),
                             contactSupport: { contacted += 1 }, reportProblem: { reported += 1 })
        }
        let combined = CombinedStatusItemController(modules: AppDelegate.makeModules(driver: runtime, identify: nil), runtime: runtime,
            ui: .init(setVisible: { _ in }, apply: { _, _ in }),
            actions: .init(openMainWindow: {}, openSettings: {}, refreshAll: {}, quit: {}, contactSupport: { contacted += 1 },
                           reportProblem: { reported += 1 }))
        let all = separate.map(\.statusMenu) + [combined.menu]
        for menu in all {
            let names = titles(menu)
            let index = try XCTUnwrap(names.firstIndex(of: "Report a Problem…"), "No Report a Problem… in \(names)")
            XCTAssertEqual(names[index - 1], "Contact Support…")
            XCTAssertEqual(names[index + 1], "Settings…")
            let item = menu.items[index]
            XCTAssertTrue(item.isEnabled)
            if let action = item.action, let target = item.target as? NSObject { _ = target.perform(action, with: item) }
        }
        XCTAssertEqual(reported, all.count, "Each menu offers the report once")
        XCTAssertEqual(contacted, 0, "Contact Support… is a separate item")
        separate.forEach { $0.shutdown() }; combined.shutdown()
        for menu in all {
            guard let item = menu.items.first(where: { $0.title == "Report a Problem…" }) else { continue }
            XCTAssertFalse(item.isEnabled, "Disabled once Haris quits")
            if let action = item.action, let target = item.target as? NSObject { _ = target.perform(action, with: item) }
        }
        XCTAssertEqual(reported, all.count, "A stopped menu offers nothing")
    }

    private final class WindowFixture {
        var root: NSView?
        var window: MainWindowController!
        var reported = 0, contacted = 0
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        init() {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                contactSupport: { [unowned self] in contacted += 1 }, reportProblem: { [unowned self] in reported += 1 })
            window.open()
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
        private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
        func find(_ id: String) -> NSView? { all(root).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor } }
    }

    func testTheHelpCardOffersReportAProblemBesideContactSupport() throws {
        let f = WindowFixture(); defer { f.cleanup() }
        f.window.openSettings()
        let card = try XCTUnwrap(f.find("settings.card.help"))
        let button = try XCTUnwrap(f.find("settings.help.report") as? NSButton, "No Report a Problem… button")
        XCTAssertEqual(button.title, "Report a Problem…")
        XCTAssertTrue(button.isDescendant(of: card))
        XCTAssertTrue((f.find("settings.help.contact") as? NSButton)?.isDescendant(of: card) == true, "Contact Support… stays")
        XCTAssertTrue(f.find("settings.help.contact")?.nextKeyView === button, "Tab goes from Contact Support… to Report a Problem…")
        _ = (button.target as? NSObject)?.perform(button.action, with: button)
        XCTAssertEqual(f.reported, 1); XCTAssertEqual(f.contacted, 0)
        f.window.select(.overview)
        _ = (button.target as? NSObject)?.perform(button.action, with: button)
        XCTAssertEqual(f.reported, 1, "Nothing once Settings is no longer shown")
    }
}

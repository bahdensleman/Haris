import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Sales task 7: Contact Support… in every menu bar menu and a Help card in Settings,
/// both opening a new message to support@bysamra.com. The menus and the window get a
/// fake opener that only counts; nothing here opens Mail or sends anything.
final class SupportTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: - Criterion 3: the message

    private func parts(_ url: URL) -> (scheme: String?, to: String, query: [String: String]) {
        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in c?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return (c?.scheme, c?.path ?? "", query)
    }

    func testTheMessageGoesToSupportWithOnlyTheTwoVersions() {
        let m = parts(SupportMail.url(appVersion: "1.0.0", system: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
        XCTAssertEqual(m.scheme, "mailto")
        XCTAssertEqual(m.to, "support@bysamra.com")
        XCTAssertEqual(m.query, ["subject": "Haris support", "body": "\r\n\r\n\r\n--\r\nHaris 1.0.0\r\nmacOS 27.0"],
                       "A subject and the two versions, nothing else")
        let other = parts(SupportMail.url(appVersion: nil, system: .init(majorVersion: 26, minorVersion: 1, patchVersion: 2)))
        XCTAssertEqual(other.query["body"], "\r\n\r\n\r\n--\r\nHaris\r\nmacOS 26.1.2")
    }

    func testTheMessageIsAnEscapedMailLink() {
        let link = SupportMail.url(appVersion: "1.0.1", system: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0)).absoluteString
        XCTAssertTrue(link.hasPrefix("mailto:support@bysamra.com?subject=Haris%20support&body="), link)
        XCTAssertFalse(link.contains(" ") || link.contains("\n") || link.contains("\r"), "Spaces and new lines are escaped: \(link)")
        XCTAssertTrue(link.contains("%0D%0AHaris%201.0.1%0D%0AmacOS%2027.0"), "Line breaks are CRLF, as mailto asks: \(link)")
        let bare = link.replacingOccurrences(of: "%0D%0A", with: "")
        XCTAssertFalse(bare.contains("%0A") || bare.contains("%0D"), "No lone LF or CR: \(link)")
    }

    func testOpeningUsesThisCopyOfHarisAndThisMac() {
        var opened: [URL] = []
        SupportMail.open(using: { opened.append($0) })
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        XCTAssertEqual(opened, [SupportMail.url(appVersion: version, system: ProcessInfo.processInfo.operatingSystemVersion)])
        XCTAssertEqual(parts(opened.first ?? URL(string: "about:blank")!).to, "support@bysamra.com")
    }

    // MARK: - Criterion 1: the menus

    private func supportItem(_ menu: NSMenu, refresh: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws -> NSMenuItem {
        if refresh { menu.delegate?.menuNeedsUpdate?(menu) }
        let titles = menu.items.map(\.title)
        let index = try XCTUnwrap(titles.firstIndex(of: "Contact Support…"), "No Contact Support… in \(titles)", file: file, line: line)
        XCTAssertEqual(titles[index - 1], "Check for Updates…", file: file, line: line)
        // Issue #273: Report a Problem… follows Contact Support…, then Settings….
        XCTAssertEqual(titles[index + 1], "Report a Problem…", file: file, line: line)
        return menu.items[index]
    }

    func testEveryMenuOffersContactSupportUnderCheckForUpdates() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        var opened = 0
        let separate = AppDelegate.makeModules(driver: runtime, identify: nil).map {
            ModuleController(module: $0, runtime: runtime, ui: ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in }),
                             contactSupport: { opened += 1 })
        }
        let combined = CombinedStatusItemController(modules: AppDelegate.makeModules(driver: runtime, identify: nil), runtime: runtime,
            ui: .init(setVisible: { _ in }, apply: { _, _ in }),
            actions: .init(openMainWindow: {}, openSettings: {}, refreshAll: {}, quit: {}, contactSupport: { opened += 1 }))
        let all = separate.map(\.statusMenu) + [combined.menu]
        XCTAssertEqual(all.count, 8)
        for menu in all {
            let item = try supportItem(menu)
            XCTAssertTrue(item.isEnabled)
            XCTAssertEqual(item.keyEquivalent, "")
            guard let action = item.action, let target = item.target as? NSObject else { XCTFail("Does nothing"); continue }
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(opened, 8, "Each menu opens the message once")
        separate.forEach { $0.shutdown() }
        combined.shutdown()
        for menu in all {
            XCTAssertFalse(try supportItem(menu, refresh: false).isEnabled, "Disabled the moment Haris starts quitting")
        }
        for menu in all {
            let item = try supportItem(menu)
            XCTAssertFalse(item.isEnabled, "Nothing to open once Haris is quitting")
            if let action = item.action, let target = item.target as? NSObject { _ = target.perform(action, with: item) }
        }
        XCTAssertEqual(opened, 8, "A stopped menu opens nothing")
    }

    // MARK: - Criterion 2: the Help card in Settings

    private final class Fixture {
        var root: NSView?
        var window: MainWindowController!
        var opened = 0
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        init() {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                contactSupport: { [unowned self] in opened += 1 })
            window.open()
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
    }
    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func find(_ f: Fixture, _ id: String) -> NSView? {
        all(f.root).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor }
    }

    func testTheHelpCardEndsTheRightColumnAndOpensTheMessage() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let card = try XCTUnwrap(find(f, "settings.card.help"), "No Help card")
        let reports = try XCTUnwrap(find(f, "settings.card.reports"))
        let column = try XCTUnwrap(reports.superview as? NSStackView)
        XCTAssertTrue(column.arrangedSubviews.last === card, "Help is last in the right column, under Reports History")
        let labels = all(card).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("Help"), "Titled Help: \(labels)")
        XCTAssertTrue(labels.contains { $0.contains("support@bysamra.com") }, "Names the address: \(labels)")
        let button = try XCTUnwrap(find(f, "settings.help.contact") as? NSButton, "No Contact Support… button")
        XCTAssertEqual(button.title, "Contact Support…")
        XCTAssertTrue(button.isDescendant(of: card))
        guard let action = button.action, let target = button.target as? NSObject else { return XCTFail("The button does nothing") }
        _ = target.perform(action, with: button)
        XCTAssertEqual(f.opened, 1, "The button opens the message")
    }

    func testTheHelpButtonOpensNothingOnceSettingsIsClosedOrHarisQuits() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let button = try XCTUnwrap(find(f, "settings.help.contact") as? NSButton)
        guard let action = button.action, let target = button.target as? NSObject else { return XCTFail("The button does nothing") }
        f.window.select(.overview)
        _ = target.perform(action, with: button)
        XCTAssertEqual(f.opened, 0, "Settings is no longer shown")
        f.window.openSettings()
        f.window.shutdown()
        _ = target.perform(action, with: button)
        XCTAssertEqual(f.opened, 0, "Haris is quitting")
    }

    func testTheHelpButtonIsInTheTabLoop() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let button = try XCTUnwrap(find(f, "settings.help.contact"))
        let first = try XCTUnwrap(find(f, "settings.card.appearance").flatMap { card in all(card).first { $0 is NSSegmentedControl } })
        var seen: [NSView] = []
        var next: NSView? = first
        while let view = next, !seen.contains(where: { $0 === view }), seen.count < 200 { seen.append(view); next = view.nextKeyView }
        XCTAssertTrue(seen.contains { $0 === button }, "Tab reaches Contact Support…")
    }

    // MARK: - Criterion 1 and 2: the live app

    func testTheLiveAppOpensTheRealMessageFromEveryPlace() throws {
        let app = try text("Sources/BatteryBar/AppDelegate.swift")
        XCTAssertEqual(app.components(separatedBy: "contactSupport: SupportMail.open").count - 1, 2,
                       "The separate menus and the combined menu both open the real message")
        let window = try text("Sources/BatteryBar/MainWindow/MainWindowController.swift")
        XCTAssertTrue(window.contains("contactSupport: @escaping () -> Void = SupportMail.open"), "Settings opens the real message")
        let mail = try text("Sources/BatteryBar/MainWindow/SupportMail.swift")
        XCTAssertTrue(mail.contains("NSWorkspace.shared.open"), "The real message opens in the user's mail app")
    }
}

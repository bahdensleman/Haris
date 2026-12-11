import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Task 5 step 1: the menu bar menus keep only the readings and their actions;
/// every setting lives on a page. Sales task 5 added Check for Updates… above
/// Settings…, sales task 7 Contact Support… under it, and HIG fix 1 About Haris
/// after Open Haris. Headless controllers;
/// no status items.
final class StatusMenuTests: XCTestCase {
    private let expected: [(title: String, key: String)] = [
        ("Refresh", "r"), ("Open Haris", "o"), ("About Haris", ""), ("Check for Updates…", ""), ("Contact Support…", ""), ("Report a Problem…", ""), ("Settings…", ","), ("Quit Haris", "q")]
    private let updates = UpdatesTests.FakeUpdates()

    private func runtime() -> MenuMonitoringRuntime {
        MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
    }
    private func actions(_ menu: NSMenu) -> [(title: String, key: String)] {
        menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map { ($0.title, $0.keyEquivalent) }
    }
    private func click(_ menu: NSMenu, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let item = menu.items.first(where: { $0.title == title }), let action = item.action,
              let target = item.target as? NSObject else { return XCTFail("No clickable \(title)", file: file, line: line) }
        _ = target.perform(action, with: item)
    }

    func testEverySeparateMenuOffersOnlyRefreshOpenUpdatesSupportSettingsAndQuit() {
        let runtime = runtime(); defer { runtime.shutdown() }
        var opened: [String] = []
        for module in AppDelegate.makeModules(driver: runtime, identify: nil) {
            let ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
            let controller = ModuleController(module: module, runtime: runtime, ui: ui,
                                              openMainWindow: { opened.append("open:\(module.title)") },
                                              openSettings: { opened.append("settings:\(module.title)") },
                                              updates: { [updates] in updates })
            defer { controller.shutdown() }
            let menu = controller.statusMenu
            menu.delegate?.menuNeedsUpdate?(menu)
            XCTAssertEqual(actions(menu).map(\.title), expected.map(\.title), "\(module.title) menu")
            XCTAssertEqual(actions(menu).map(\.key), expected.map(\.key), "\(module.title) shortcuts")
            XCTAssertFalse(menu.items.contains { $0.hasSubmenu }, "\(module.title) has no settings submenus")
            click(menu, "Settings…"); click(menu, "Open Haris")
        }
        XCTAssertEqual(opened.filter { $0.hasPrefix("settings:") }.count, 7, "Settings… opens Settings from every item")
        XCTAssertEqual(opened.filter { $0.hasPrefix("open:") }.count, 7)
    }

    func testTheCombinedMenuOffersOnlyRefreshOpenUpdatesSupportSettingsAndQuit() {
        let runtime = runtime(); defer { runtime.shutdown() }
        var done: [String] = []
        let combined = CombinedStatusItemController(modules: AppDelegate.makeModules(driver: runtime, identify: nil), runtime: runtime,
            ui: .init(setVisible: { _ in }, apply: { _, _ in }),
            actions: .init(openMainWindow: { done.append("open") }, openSettings: { done.append("settings") },
                           refreshAll: { done.append("refresh") }, quit: { done.append("quit") },
                           updates: { [updates] in updates }))
        defer { combined.shutdown() }
        combined.menu.delegate?.menuNeedsUpdate?(combined.menu)
        XCTAssertEqual(actions(combined.menu).map(\.title), expected.map(\.title))
        XCTAssertEqual(actions(combined.menu).map(\.key), expected.map(\.key))
        XCTAssertFalse(combined.menu.items.contains { $0.hasSubmenu }, "No settings submenus")
        for item in expected { click(combined.menu, item.title) }
        XCTAssertEqual(done, ["refresh", "open", "settings", "quit"])
        XCTAssertEqual(updates.checks, 1)
    }
}

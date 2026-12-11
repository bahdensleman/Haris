import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// HIG fix 1 (docs/hig-review.md M1, S10): a main menu installed only to route the
/// standard shortcuts while the window is open (Haris stays an accessory app, owner
/// choice A), and About Haris. Headless: nothing here sets the real app's menu,
/// opens the About panel or touches the owner's Haris or clipboard. The tests pin
/// which shortcut sends which action to whom; that AppKit then reaches the focused
/// field needs a key window, so the owner's try checks each shortcut in the app.
final class KeyboardMenuTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }
    private func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
    private func item(_ menu: NSMenu, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem? {
        all(menu).first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
    }
    private func perform(_ item: NSMenuItem) {
        guard let action = item.action, let target = item.target as? NSObject else { return XCTFail("\(item.title) does nothing") }
        _ = target.perform(action, with: item)
    }

    // MARK: - Criterion 1: the shortcuts

    func testEditingAndWindowShortcutsGoToWhateverHasFocus() throws {
        let main = MainMenu(openSettings: {}, showAbout: {})
        let expected: [(String, NSEvent.ModifierFlags, Selector)] = [
            ("x", .command, #selector(NSText.cut(_:))), ("c", .command, #selector(NSText.copy(_:))),
            ("v", .command, #selector(NSText.paste(_:))), ("a", .command, #selector(NSResponder.selectAll(_:))),
            ("z", .command, Selector(("undo:"))), ("z", [.command, .shift], Selector(("redo:"))),
            ("w", .command, #selector(NSWindow.performClose(_:))), ("m", .command, #selector(NSWindow.performMiniaturize(_:)))]
        for (key, modifiers, action) in expected {
            let found = try XCTUnwrap(item(main.menu, key, modifiers), "No \(modifiers.contains(.shift) ? "⇧" : "")⌘\(key.uppercased())")
            XCTAssertEqual(found.action, action, "⌘\(key.uppercased())")
            XCTAssertNil(found.target, "⌘\(key.uppercased()) goes to the focused field or window")
        }
        let quit = try XCTUnwrap(item(main.menu, "q"), "No ⌘Q")
        XCTAssertEqual(quit.action, #selector(NSApplication.terminate(_:)))
        XCTAssertEqual(quit.title, "Quit Haris")
    }

    func testCommandCommaOpensSettingsThroughTheMenu() throws {
        _ = NSApplication.shared // menus deliver their actions through the app
        var opened = 0
        let main = MainMenu(openSettings: { opened += 1 }, showAbout: {})
        XCTAssertEqual(try XCTUnwrap(item(main.menu, ","), "No ⌘,").title, "Settings…")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43))
        XCTAssertTrue(main.menu.performKeyEquivalent(with: event), "⌘, is handled")
        XCTAssertEqual(opened, 1, "⌘, opens Settings")
    }

    func testTheAppMenuStartsWithAboutHaris() throws {
        var about = 0
        let main = MainMenu(openSettings: {}, showAbout: { about += 1 })
        let appMenu = try XCTUnwrap(main.menu.items.first?.submenu, "No app menu")
        XCTAssertEqual(appMenu.items.first?.title, "About Haris")
        perform(try XCTUnwrap(appMenu.items.first))
        XCTAssertEqual(about, 1)
        XCTAssertEqual(main.menu.items.compactMap(\.submenu).map(\.title), ["Haris", "File", "Edit", "Window"])
    }

    func testOnceHarisIsQuittingTheAppMenuOpensNothing() throws {
        _ = NSApplication.shared
        var about = 0, opened = 0
        let main = MainMenu(openSettings: { opened += 1 }, showAbout: { about += 1 })
        main.stop()
        let appMenu = try XCTUnwrap(main.menu.items.first?.submenu)
        appMenu.update()
        let aboutItem = try XCTUnwrap(appMenu.items.first), settings = try XCTUnwrap(item(main.menu, ","))
        XCTAssertFalse(aboutItem.isEnabled, "About is disabled")
        XCTAssertFalse(settings.isEnabled, "Settings… is disabled")
        perform(aboutItem); perform(settings)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43))
        _ = main.menu.performKeyEquivalent(with: event)
        XCTAssertEqual(about + opened, 0, "Nothing opens once Haris is quitting")
        XCTAssertTrue(try source("Sources/BatteryBar/AppDelegate.swift").contains("mainMenu?.stop()"), "The live app stops it when quitting")
    }

    // MARK: - Criterion 2: About Haris

    func testAboutShowsTheNameVersionAndCopyrightOnce() {
        var shown: [[NSApplication.AboutPanelOptionKey: Any]] = []
        AboutHaris.show(info: ["CFBundleName": "Haris", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "1.2.3",
                               "NSHumanReadableCopyright": "© 2026 Bahden. Free software under the GPL-3.0."], present: { shown.append($0) })
        XCTAssertEqual(shown.count, 1)
        let options = shown.first ?? [:]
        XCTAssertEqual(options[.applicationName] as? String, "Haris")
        XCTAssertEqual(options[.applicationVersion] as? String, "1.2.3")
        XCTAssertEqual(options[.version] as? String, "", "The build number isn't shown twice")
        XCTAssertEqual(options[NSApplication.AboutPanelOptionKey(rawValue: "Copyright")] as? String, "© 2026 Bahden. Free software under the GPL-3.0.")
    }

    private func aboutItem(_ menu: NSMenu, refresh: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws -> NSMenuItem {
        if refresh { menu.delegate?.menuNeedsUpdate?(menu) }
        let titles = menu.items.map(\.title)
        let index = try XCTUnwrap(titles.firstIndex(of: "About Haris"), "No About Haris in \(titles)", file: file, line: line)
        XCTAssertEqual(titles[index - 1], "Open Haris", file: file, line: line)
        XCTAssertEqual(titles[index + 1], "Check for Updates…", file: file, line: line)
        return menu.items[index]
    }

    func testEveryMenuBarMenuOffersAboutHaris() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        var about = 0
        let separate = AppDelegate.makeModules(driver: runtime, identify: nil).map {
            ModuleController(module: $0, runtime: runtime, ui: ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in }),
                             showAbout: { about += 1 })
        }
        let combined = CombinedStatusItemController(modules: AppDelegate.makeModules(driver: runtime, identify: nil), runtime: runtime,
            ui: .init(setVisible: { _ in }, apply: { _, _ in }),
            actions: .init(openMainWindow: {}, openSettings: {}, refreshAll: {}, quit: {}, showAbout: { about += 1 }))
        let menus = separate.map(\.statusMenu) + [combined.menu]
        XCTAssertEqual(menus.count, 8)
        for menu in menus {
            let found = try aboutItem(menu)
            XCTAssertTrue(found.isEnabled)
            XCTAssertEqual(found.keyEquivalent, "")
            perform(found)
        }
        XCTAssertEqual(about, 8, "Each menu opens About once")
        separate.forEach { $0.shutdown() }
        combined.shutdown()
        for menu in menus {
            let found = try aboutItem(menu, refresh: false)
            XCTAssertFalse(found.isEnabled, "Disabled the moment Haris starts quitting")
            perform(found)
        }
        XCTAssertEqual(about, 8, "A stopped menu opens nothing")
    }

    // MARK: - Criteria 1–3: the live app

    func testTheLiveAppInstallsTheMenuAndStaysAnAccessoryApp() throws {
        let app = try source("Sources/BatteryBar/AppDelegate.swift")
        XCTAssertTrue(app.contains("NSApp.mainMenu = mainMenu.menu"), "The live app installs the routing menu")
        // The routing main menu, the separate menus and the combined menu (Issue #273 split the menus' line).
        XCTAssertEqual(app.components(separatedBy: "showAbout: AboutHaris.show").count - 1, 3,
                       "The separate menus and the combined menu open the real About panel")
        XCTAssertFalse(app.contains(".regular"), "No Dock icon or visible menu bar (owner choice A)")
        let menu = try source("Sources/BatteryBar/MainMenu.swift")
        XCTAssertTrue(menu.contains("NSApp.orderFrontStandardAboutPanel"), "About uses the standard panel")
        XCTAssertTrue(menu.contains("NSApp.activate"), "The panel comes to the front of an accessory app")
    }
}

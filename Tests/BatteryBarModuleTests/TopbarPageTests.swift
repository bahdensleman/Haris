import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// T036 Topbar page, driven through its real controls and checked against the
/// shared command owner and the actual menus. Synthetic storage, sources and
/// login service only; no owner settings.
final class TopbarPageTests: XCTestCase {
    private final class FakeLoginService: LoginService {
        var state = LoginLaunchState.disabled
        var calls: [String] = []
        func register() throws { calls.append("register"); state = .enabled }
        func unregister() throws { calls.append("unregister"); state = .disabled }
        func openApprovalSettings() { calls.append("openApproval") }
    }

    private final class Fixture {
        let port: FakePreferencesStorage
        let service = FakeLoginService()
        let login: LoginLaunchController
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        var uis: [String: ModuleUIRecorder] = [:]
        var combinedVisibility: [Bool] = []
        var controllers: [ModuleController] = []
        var combined: CombinedStatusItemController!
        var app: AppDelegate!
        var page: TopbarPageController!
        var window: MainWindowController?
        var root: NSView?
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { 0 }),
                                                 startPulse: { _ in {} }, clock: { 0 })
        init(_ schema: PreferencesSchema = PreferencesSchema(), bundle: String = "/Applications/Haris.app",
             withWindow: Bool = false, start: Bool = true) {
            port = FakePreferencesStorage(schema); port.emptyRestoreIsNil = false
            login = LoginLaunchController(service: service, bundleURL: URL(fileURLWithPath: bundle))
            let modules = AppDelegate.makeModules(driver: runtime, identify: nil)
            controllers = modules.map { module in
                let ui = ModuleUIRecorder(); uis[module.title] = ui
                return ModuleController(module: module, runtime: runtime, ui: ui.hooks)
            }
            combined = CombinedStatusItemController(modules: modules, runtime: runtime,
                ui: .init(setVisible: { self.combinedVisibility.append($0) }, apply: { _, _ in }),
                actions: .init(openMainWindow: {}, refreshAll: {}, quit: {}))
            if withWindow {
                window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { self.root = $0 },
                    showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() })
            }
            app = AppDelegate(preferences: PreferencesStore(persistence: port), runtime: runtime, controllers: controllers,
                              mainWindow: window, combined: combined, login: login)
            if start { XCTAssertNoThrow(try app.startMonitoring()) }
            if !withWindow {
                page = TopbarPageController(commands: { [weak self] in self?.app.topbarCommands })
                page.attach()
            }
        }
        var schema: PreferencesSchema { app.topbarCommands?.snapshot.schema ?? PreferencesSchema() }
        func separate(_ title: String) -> ModuleController { controllers.first { $0.module.title == title }! }
        var pageView: NSView { root ?? page.view }
        func cleanup() {
            page?.detach(); window?.shutdown()
            (app.topbarCommands as? TopbarController)?.shutdown()
            controllers.forEach { $0.shutdown() }; combined.shutdown(); runtime.shutdown()
        }
    }

    // MARK: - Driving the real controls

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func view<T: NSView>(_ f: Fixture, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        let found = descendants(f.pageView).first { $0.accessibilityIdentifier() == id } as? T
        if found == nil { XCTFail("Missing \(T.self) \(id)", file: file, line: line) }
        return found
    }
    private func fire(_ control: NSControl?, file: StaticString = #filePath, line: UInt = #line) {
        guard let control, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("Control has no action", file: file, line: line)
        }
        _ = target.perform(action, with: control)
    }
    /// Flip a switch or checkbox the way a click does, then send its action.
    private func flip(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let control = view(f, id, as: NSControl.self, file: file, line: line) else { return }
        if let button = control as? NSButton { button.state = button.state == .on ? .off : .on }
        if let toggle = control as? NSSwitch { toggle.state = toggle.state == .on ? .off : .on }
        fire(control, file: file, line: line)
    }
    private func segment(_ f: Fixture, _ id: String, _ index: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard let control = view(f, id, as: NSSegmentedControl.self, file: file, line: line) else { return }
        control.selectedSegment = index
        fire(control, file: file, line: line)
    }
    private func choose(_ f: Fixture, _ id: String, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let popup = view(f, id, as: NSPopUpButton.self, file: file, line: line) else { return }
        XCTAssertNotNil(popup.item(withTitle: title), "\(id) offers \(title)", file: file, line: line)
        popup.selectItem(withTitle: title)
        fire(popup, file: file, line: line)
    }
    private func state(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSControl.StateValue? {
        let control = view(f, id, as: NSControl.self, file: file, line: line)
        return (control as? NSSwitch)?.state ?? (control as? NSButton)?.state
    }
    private func text(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        view(f, id, as: NSTextField.self, file: file, line: line)?.stringValue ?? ""
    }
    private func shown(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard let found = view(f, id, file: file, line: line) else { return false }
        return !found.isHiddenOrHasHiddenAncestor && !(found as? NSTextField)!.stringValue.isEmpty
    }
    /// A change made elsewhere (another page) through the shared settings owner.
    private func elsewhere(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line,
                           _ change: (any TopbarCommands, UInt64) throws -> Void) {
        guard let owner = f.app.topbarCommands else { return XCTFail("No settings owner", file: file, line: line) }
        XCTAssertNoThrow(try change(owner, owner.snapshot.revision), file: file, line: line)
    }

    // Task 5 step 2: only menu-bar settings; units and Launch at Login live in Settings.
    func testThePageKeepsOnlyMenuBarSettings() {
        let f = Fixture(); defer { f.cleanup() }
        let ids = Set(descendants(f.pageView).compactMap { $0.accessibilityIdentifier() })
        for gone in ["topbar.card.units", "topbar.unit.temperature", "topbar.unit.network",
                     "topbar.login", "topbar.login.detail"] {
            XCTAssertFalse(ids.contains(gone), "\(gone) moved to Settings")
        }
        for kept in ["topbar.mode", "topbar.visible.cpu", "topbar.combined.include.cpu", "topbar.combined.earlier.gpu",
                     "topbar.rate.cpu.fast", "topbar.rate.battery.health", "topbar.order.note"] {
            XCTAssertTrue(ids.contains(kept), "\(kept) stays on the Topbar page")
        }
    }

    // MARK: - Criterion 1: visibility

    func testVisibilitySwitchesDriveAndFollowTheSharedSettingsAndKeepOneItemVisible() {
        let f = Fixture(); defer { f.cleanup() }
        for key in PreferencesSchema.categories { XCTAssertEqual(state(f, "topbar.visible.\(key)"), .on, key) }
        let battery = text(f, "topbar.item.battery")
        XCTAssertEqual(battery, "Battery", "B9: the item is the charge icon")

        flip(f, "topbar.visible.gpu")
        XCTAssertFalse(f.schema.visible.contains("gpu"), "The page change is saved")
        XCTAssertEqual(f.uis["GPU"]?.visibility.last, false, "The GPU menu bar item is hidden")

        elsewhere(f) { try $0.setVisible("cpu", visible: false, expectedRevision: $1) }
        XCTAssertEqual(state(f, "topbar.visible.cpu"), .off, "A change made elsewhere reaches the page")

        var schema = PreferencesSchema(); schema.visible = ["battery"]
        let g = Fixture(schema); defer { g.cleanup() }
        XCTAssertEqual(view(g, "topbar.visible.battery", as: NSControl.self)?.isEnabled, false, "The last visible item can't be hidden")
        XCTAssertEqual(view(g, "topbar.visible.cpu", as: NSControl.self)?.isEnabled, true)
    }

    // MARK: - Criterion 2: separate and combined mode

    func testCombinedModeSelectionAndOrderAndReturningToSeparateKeepsItsSettings() {
        var schema = PreferencesSchema(); schema.visible = ["cpu", "network", "battery"]
        let f = Fixture(schema); defer { f.cleanup() }
        XCTAssertEqual(view(f, "topbar.mode", as: NSSegmentedControl.self)?.selectedSegment, 0)

        segment(f, "topbar.mode", 1)
        XCTAssertEqual(f.schema.mode, "combined")
        XCTAssertEqual(f.combinedVisibility.last, true, "The combined item appears")
        XCTAssertEqual(f.uis["CPU"]?.visibility.last, false, "Separate items step aside")

        flip(f, "topbar.combined.include.cpu")
        XCTAssertEqual(f.schema.combinedOrder, ["gpu", "memory", "disk", "network", "sensors", "battery"])
        XCTAssertEqual(state(f, "topbar.combined.include.cpu"), .off)
        fire(view(f, "topbar.combined.earlier.battery", as: NSButton.self))
        XCTAssertEqual(f.schema.combinedOrder, ["gpu", "memory", "disk", "network", "battery", "sensors"])
        fire(view(f, "topbar.combined.later.gpu", as: NSButton.self))
        XCTAssertEqual(f.schema.combinedOrder, ["memory", "gpu", "disk", "network", "battery", "sensors"])
        XCTAssertEqual(f.page.view.combinedKeysInDisplayOrder,
                       ["memory", "gpu", "disk", "network", "battery", "sensors", "cpu"], "Included items in order, then the rest")
        XCTAssertEqual(view(f, "topbar.combined.earlier.memory", as: NSButton.self)?.isEnabled, false)
        XCTAssertEqual(view(f, "topbar.combined.later.sensors", as: NSButton.self)?.isEnabled, false)

        segment(f, "topbar.mode", 0)
        XCTAssertEqual(f.schema.mode, "separate")
        XCTAssertEqual(f.schema.visible, ["cpu", "network", "battery"], "Separate settings are kept")
        XCTAssertEqual(f.schema.combinedOrder, ["memory", "gpu", "disk", "network", "battery", "sensors"], "Combined order is kept")

        elsewhere(f) { try ($0 as? MenuBarModeCommands)?.setMode(.combined, expectedRevision: $1) }
        XCTAssertEqual(view(f, "topbar.mode", as: NSSegmentedControl.self)?.selectedSegment, 1, "A mode change made elsewhere reaches the page")

        var single = PreferencesSchema(); single.combinedOrder = ["sensors"]
        let g = Fixture(single); defer { g.cleanup() }
        XCTAssertEqual(view(g, "topbar.combined.include.sensors", as: NSControl.self)?.isEnabled, false,
                       "The last combined item can't be removed")
    }

    // MARK: - Criterion 4: refresh rates

    func testRatesShowRequestedAndActualAndSlowReadingsStayFixed() {
        let f = Fixture(); defer { f.cleanup() }
        let editable: [SourceID] = [.cpuFast, .gpuFast, .memoryFast, .diskFast, .networkFast, .sensors, .batteryCharge]
        for source in editable { XCTAssertNotNil(view(f, "topbar.rate.\(source.rawValue)", as: NSPopUpButton.self), source.rawValue) }
        XCTAssertEqual(view(f, "topbar.rate.network.fast", as: NSPopUpButton.self)?.titleOfSelectedItem, "1 s")

        choose(f, "topbar.rate.cpu.fast", "1 s")
        XCTAssertEqual(f.schema.intervals["cpu.fast"], 1, "The requested rate is saved")
        XCTAssertTrue(shown(f, "topbar.rate.cpu.fast.actual"), "Faster than allowed shows the actual rate")
        XCTAssertTrue(text(f, "topbar.rate.cpu.fast.actual").contains("2 s"), text(f, "topbar.rate.cpu.fast.actual"))

        choose(f, "topbar.rate.cpu.fast", "5 s")
        XCTAssertEqual(f.schema.intervals["cpu.fast"], 5)
        XCTAssertFalse(shown(f, "topbar.rate.cpu.fast.actual"), "No note when the request is honored")

        let fixed = descendants(f.pageView).compactMap { $0 as? NSPopUpButton }.map { $0.accessibilityIdentifier() }
        XCTAssertFalse(fixed.contains("topbar.rate.battery.health"), "Battery health is not editable")
        XCTAssertFalse(fixed.contains("topbar.rate.process.detail"), "Process details are not editable")
        XCTAssertEqual(text(f, "topbar.rate.battery.health"), "Once a day", "The fixed rate says what the Battery page says")
        XCTAssertTrue(text(f, "topbar.rate.process.detail").localizedCaseInsensitiveContains("on demand"))
        XCTAssertEqual(f.schema.intervals["battery.health"], 86_400, "Fast changes never move slow readings")
    }

    // MARK: - Criterion 5: ordering note

    func testOrderingIsExplainedHonestly() {
        let f = Fixture(); defer { f.cleanup() }
        let note = text(f, "topbar.order.note")
        XCTAssertTrue(note.contains("⌘") && note.localizedCaseInsensitiveContains("drag"), note)
        let orderViews = descendants(f.pageView).compactMap { $0.accessibilityIdentifier() }.filter { $0.hasPrefix("topbar.order.") }
        XCTAssertEqual(orderViews, ["topbar.order.note"], "No control or readout claims real menu bar positions")
    }

    // MARK: - Criterion 6: failures, keyboard, VoiceOver, appearance

    func testFailedSaveShowsAMessageAndChangesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertFalse(shown(f, "topbar.error"))
        f.port.fail = .commit
        flip(f, "topbar.visible.gpu")
        XCTAssertTrue(shown(f, "topbar.error"), "A failed save is explained")
        XCTAssertTrue(f.schema.visible.contains("gpu"), "Nothing was saved")
        XCTAssertEqual(state(f, "topbar.visible.gpu"), .on, "The switch shows the real setting again")
        XCTAssertNotEqual(f.uis["GPU"]?.visibility.last, false, "The menu bar item stayed")
        segment(f, "topbar.mode", 1)
        XCTAssertEqual(view(f, "topbar.mode", as: NSSegmentedControl.self)?.selectedSegment, 0)

        f.port.fail = nil
        flip(f, "topbar.visible.gpu")
        XCTAssertFalse(f.schema.visible.contains("gpu"), "Retry works")
        XCTAssertFalse(shown(f, "topbar.error"), "The message clears after a successful change")
    }

    func testEveryControlIsLabeledReachableByKeyboardAndFollowsTheAppearance() {
        let f = Fixture(); defer { f.cleanup() }
        // Page controls only; the scroll view's own scrollers are not settings.
        let controls = descendants(f.page.view).compactMap { $0 as? NSControl }
            .filter { !($0 is NSTextField) && $0.accessibilityIdentifier().hasPrefix("topbar.") }
        XCTAssertGreaterThan(controls.count, 20)
        for control in controls {
            XCTAssertFalse((control.accessibilityLabel() ?? "").isEmpty, "\(control.accessibilityIdentifier()) has a VoiceOver label")
        }
        var reached: [ObjectIdentifier] = []
        var next = f.page.view.firstControl
        while let current = next, !reached.contains(ObjectIdentifier(current)), reached.count < 500 {
            reached.append(ObjectIdentifier(current)); next = current.nextKeyView
        }
        XCTAssertTrue(next === f.page.view.firstControl, "Tab order loops back to the start")
        for control in controls {
            XCTAssertTrue(reached.contains(ObjectIdentifier(control)), "\(control.accessibilityIdentifier()) is reachable with Tab")
        }

        var backgrounds: [NSColor] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            f.page.view.appearance = NSAppearance(named: name)
            f.page.view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
            f.page.view.layoutSubtreeIfNeeded()
            guard let rep = f.page.view.bitmapImageRepForCachingDisplay(in: f.page.view.bounds) else { return XCTFail("No bitmap") }
            f.page.view.cacheDisplay(in: f.page.view.bounds, to: rep)
            backgrounds.append(rep.colorAt(x: 4, y: 4) ?? .clear)
        }
        let light = backgrounds[0].usingColorSpace(.sRGB)!, dark = backgrounds[1].usingColorSpace(.sRGB)!
        XCTAssertGreaterThan(light.brightnessComponent, 0.8, "Light page background")
        XCTAssertLessThan(dark.brightnessComponent, 0.3, "Dark page background")
    }

    // MARK: - Composition

    func testWindowTopbarPageIsWiredToTheSharedSettingsAndReattachesFresh() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.topbar)
        XCTAssertFalse(descendants(f.pageView).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("not available yet") })
        flip(f, "topbar.visible.disk")
        XCTAssertFalse(f.schema.visible.contains("disk"), "The window page uses the shared command owner")

        f.window?.select(.overview)
        elsewhere(f) { try $0.setVisible("disk", visible: true, expectedRevision: $1) }
        XCTAssertTrue(f.schema.visible.contains("disk"))
        f.window?.select(.topbar)
        XCTAssertEqual(state(f, "topbar.visible.disk"), .on, "Returning to the page shows the current settings")
    }

    // MARK: - Codex r1 on 1349d55

    func testSavedRatesOfAnySizeShowTheirRealValue() {
        var schema = PreferencesSchema()
        schema.intervals["cpu.fast"] = 0.04
        schema.intervals["sensors"] = 1e30
        schema.intervals["gpu.fast"] = 90
        let f = Fixture(schema); defer { f.cleanup() }
        XCTAssertEqual(view(f, "topbar.rate.cpu.fast", as: NSPopUpButton.self)?.titleOfSelectedItem, "0.04 s", "A tiny saved rate is not rounded away")
        XCTAssertTrue(text(f, "topbar.rate.cpu.fast.actual").contains("2 s"))
        XCTAssertEqual(view(f, "topbar.rate.gpu.fast", as: NSPopUpButton.self)?.titleOfSelectedItem, "90 s")
        let huge = view(f, "topbar.rate.sensors", as: NSPopUpButton.self)?.titleOfSelectedItem ?? ""
        XCTAssertTrue(huge.contains("e+30"), "A huge saved rate is shown, not truncated: \(huge)")
        choose(f, "topbar.rate.sensors", "5 s")
        XCTAssertEqual(f.schema.intervals["sensors"], 5)
    }

    func testACustomRateCloseToAChoiceKeepsBothDistinct() {
        var schema = PreferencesSchema(); schema.intervals["network.fast"] = 1.001
        let f = Fixture(schema); defer { f.cleanup() }
        let popup = view(f, "topbar.rate.network.fast", as: NSPopUpButton.self)
        XCTAssertEqual(popup?.selectedItem?.representedObject as? Double, 1.001, "The saved value is the selected one")
        XCTAssertEqual(popup?.titleOfSelectedItem, "1.001 s")
        XCTAssertEqual(Set(popup?.itemTitles ?? []).count, popup?.numberOfItems, "Every choice has its own title")
        choose(f, "topbar.rate.network.fast", "1 s")
        XCTAssertEqual(f.schema.intervals["network.fast"], 1, "The preset next to it can still be chosen")
    }

    func testTabMovesBetweenTheSidebarAndThePageBothWays() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.topbar)
        let all = descendants(f.pageView)
        let pageControls = Set(all.filter { $0.accessibilityIdentifier().hasPrefix("topbar.") && $0 is NSControl && !($0 is NSTextField) }.map(ObjectIdentifier.init))
        guard let start = all.first(where: { $0 is SidebarNavButton }) else { return XCTFail("No sidebar") }
        var visited: [NSView] = []
        var next: NSView? = start
        while let current = next, visited.count < 500 {
            visited.append(current); next = current.nextKeyView
            if next === start { break }
        }
        XCTAssertTrue(next === start, "Tab returns to the sidebar after the page")
        let reachedPage = visited.filter { pageControls.contains(ObjectIdentifier($0)) }
        XCTAssertEqual(reachedPage.count, pageControls.count, "Tab from the sidebar reaches every page control")
        guard let first = reachedPage.first, let last = reachedPage.last else { return }
        XCTAssertFalse(pageControls.contains(ObjectIdentifier(first.previousKeyView ?? first)), "Shift-Tab leaves the page for the sidebar")
        XCTAssertFalse(pageControls.contains(ObjectIdentifier(last.nextKeyView ?? last)), "Tab after the last control leaves the page")
    }

    func testPageOpenedBeforeMonitoringStartsBecomesEditableWhenItStarts() {
        let f = Fixture(withWindow: true, start: false); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.topbar)
        XCTAssertEqual(view(f, "topbar.mode", as: NSControl.self)?.isEnabled, false, "Nothing to edit before settings load")
        XCTAssertEqual(view(f, "topbar.visible.gpu", as: NSControl.self)?.isEnabled, false)
        XCTAssertNoThrow(try f.app.startMonitoring())
        XCTAssertEqual(view(f, "topbar.mode", as: NSControl.self)?.isEnabled, true, "The shown page binds once settings load")
        flip(f, "topbar.visible.gpu")
        XCTAssertFalse(f.schema.visible.contains("gpu"))
    }

    func testEveryControlHasAVoiceOverLabelAndTheKeyChainReachesIt() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.topbar)
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let enabled = f.root.map(all)?.filter { $0.accessibilityIdentifier().hasPrefix("topbar.") && ($0 as? NSControl)?.isEnabled == true
            && !($0 is NSTextField) } ?? []
        XCTAssertGreaterThan(enabled.count, 20, "The page is bound to the app's settings, so its controls are live")
        assertLabelledAndReachableWithTab(f.root, page: "topbar", minimum: 20)
    }
}

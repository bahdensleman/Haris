import XCTest
import AppKit
@testable import BatteryBar
@testable import BatteryBarCore
import BatteryBarPlatform
import DiskScanCore

/// US8 step 1: the Settings page, driven through its real controls and checked
/// against the shared owners it uses (settings, login). Synthetic storage,
/// sources and login service only; no owner data.
final class SettingsPageTests: XCTestCase {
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
        var now: Double = 0
        var appearances: [AppAppearance] = []
        var confirmations: [Bool] = []
        var confirmed: [String] = []
        var uis: [String: ModuleUIRecorder] = [:]
        var controllers: [ModuleController] = []
        var app: AppDelegate!
        var page: SettingsPageController?
        var window: MainWindowController?
        var root: NSView?
        /// The Disk Breakdown card's record and switch (Issue #216), in memory.
        let disk = DiskBreakdownStore(persistence: DiskBreakdownTests.MemoryFile(), settings: DiskBreakdownTests.MemoryFile())
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })

        init(_ schema: PreferencesSchema = PreferencesSchema(), saved: Data? = nil,
             bundle: String = "/Applications/Haris.app", withWindow: Bool = false) {
            port = FakePreferencesStorage(schema); port.emptyRestoreIsNil = false
            if let saved { port.bytes = saved }
            login = LoginLaunchController(service: service, bundleURL: URL(fileURLWithPath: bundle))
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            let modules = AppDelegate.makeModules(driver: runtime, identify: nil)
            controllers = modules.map { module in
                let ui = ModuleUIRecorder(); uis[module.title] = ui
                return ModuleController(module: module, runtime: runtime, ui: ui.hooks)
            }
            if withWindow {
                window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { self.root = $0 },
                    showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { self.now }, deliverOnMain: { $0() })
            }
            app = AppDelegate(preferences: PreferencesStore(persistence: port), runtime: runtime, controllers: controllers,
                              mainWindow: window, login: login, diskBreakdown: disk,
                              applyAppearance: { [unowned self] in appearances.append($0) })
            XCTAssertNoThrow(try app.startMonitoring())
            if !withWindow {
                let page = SettingsPageController(
                    commands: { [weak self] in self?.app.topbarCommands }, login: { [weak self] in self?.login },
                    diskBreakdown: { [weak self] in self?.disk },
                    now: { DiskAutoRefreshTests.manualDate.addingTimeInterval(3_600) }, timeZone: TimeZone(identifier: "UTC")!,
                    confirm: { [unowned self] question, _ in
                        confirmed.append(question)
                        return confirmations.isEmpty ? false : confirmations.removeFirst()
                    })
                self.page = page
                page.attach()
            }
        }
        var schema: PreferencesSchema { app.topbarCommands?.snapshot.schema ?? PreferencesSchema() }
        var savedSchema: PreferencesSchema? { port.bytes.flatMap { try? JSONDecoder().decode(PreferencesSchema.self, from: $0) } }
        var pageView: NSView { root ?? page!.view }
        func separate(_ title: String) -> ModuleController { controllers.first { $0.module.title == title }! }
        func cleanup() {
            page?.detach(); window?.shutdown()
            (app.topbarCommands as? TopbarController)?.shutdown()
            controllers.forEach { $0.shutdown() }; runtime.shutdown()
        }
    }

    // MARK: - Driving the real controls

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func view<T: NSView>(_ root: NSView, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        let found = descendants(root).first { $0.accessibilityIdentifier() == id } as? T
        if found == nil { XCTFail("Missing \(T.self) \(id)", file: file, line: line) }
        return found
    }
    private func view<T: NSView>(_ f: Fixture, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        view(f.pageView, id, as: type, file: file, line: line)
    }
    private func fire(_ control: NSControl?, file: StaticString = #filePath, line: UInt = #line) {
        guard let control, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("Control has no action", file: file, line: line)
        }
        _ = target.perform(action, with: control)
    }
    private func press(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let button = view(f, id, as: NSButton.self, file: file, line: line) else { return }
        XCTAssertTrue(button.isEnabled, "\(id) can be pressed", file: file, line: line)
        fire(button, file: file, line: line)
    }
    private func flip(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let button = view(f, id, as: NSButton.self, file: file, line: line) else { return }
        button.state = button.state == .on ? .off : .on
        fire(button, file: file, line: line)
    }
    private func toggle(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let toggle = view(f, id, as: NSSwitch.self, file: file, line: line) else { return }
        XCTAssertTrue(toggle.isEnabled, "\(id) can be switched", file: file, line: line)
        toggle.state = toggle.state == .on ? .off : .on
        fire(toggle, file: file, line: line)
    }
    private func type(_ f: Fixture, _ id: String, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        view(f, id, as: NSTextField.self, file: file, line: line)?.stringValue = text
    }
    private func segment(_ f: Fixture, _ id: String, _ index: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard let control = view(f, id, as: NSSegmentedControl.self, file: file, line: line) else { return }
        control.selectedSegment = index
        fire(control, file: file, line: line)
    }
    private func selected(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Int? {
        view(root, id, as: NSSegmentedControl.self, file: file, line: line)?.selectedSegment
    }
    private func text(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        view(f, id, as: NSTextField.self, file: file, line: line)?.stringValue ?? ""
    }
    private func enabled(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        view(f, id, as: NSControl.self, file: file, line: line)?.isEnabled ?? false
    }
    private func shownError(_ f: Fixture) -> String? {
        guard let label = view(f, "settings.error", as: NSTextField.self), !label.isHidden, !label.stringValue.isEmpty else { return nil }
        return label.stringValue
    }
    // MARK: - Criterion 1: the page, and appearance applied at once and at launch

    func testTheSettingsPageReplacesThePlaceholderAndUsesTheAppsOwners() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.settings)
        XCTAssertFalse(descendants(f.pageView).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("not available yet") })
        XCTAssertNotNil(view(f, "settings.root"))
        segment(f, "settings.appearance", 2)
        XCTAssertEqual(f.schema.appearance, "dark", "The window page uses the shared settings owner")
        XCTAssertEqual(f.appearances.last, .dark)
        flip(f, "settings.login")
        XCTAssertEqual(f.service.calls, ["register"], "The window page uses the shared login state")
    }

    func testSettingsFromTheMenuOpensTheWindowOnTheSettingsPage() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.app.openSettings()
        guard let root = f.root else { return XCTFail("Settings… opens the window") }
        XCTAssertNotNil(descendants(root).first { $0.accessibilityIdentifier() == "settings.root" }, "Settings… shows the Settings page")
    }

    func testAppearanceAppliesAtOnceIsSavedAndAppliesAgainAtLaunch() throws {
        var schema = PreferencesSchema(); schema.appearance = "dark"
        let f = Fixture(schema); defer { f.cleanup() }
        XCTAssertEqual(f.appearances, [.dark], "The saved appearance is applied at launch")
        XCTAssertEqual(selected(f.pageView, "settings.appearance"), 2)

        segment(f, "settings.appearance", 1)
        XCTAssertEqual(f.schema.appearance, "light")
        XCTAssertEqual(f.savedSchema?.appearance, "light", "The choice is saved")
        XCTAssertEqual(f.appearances, [.dark, .light], "Applied at once")
        segment(f, "settings.unit.temperature", 1)
        XCTAssertEqual(f.appearances, [.dark, .light], "Other changes don't apply the appearance again")

        let g = Fixture(saved: f.port.bytes); defer { g.cleanup() }
        XCTAssertEqual(g.appearances, [.light], "After a relaunch the saved choice comes back")
        XCTAssertEqual(selected(g.pageView, "settings.appearance"), 1)
        segment(g, "settings.appearance", 0)
        XCTAssertEqual(g.appearances, [.light, .system])
        XCTAssertEqual(g.schema.appearance, "system")
    }

    // MARK: - Criterion 2: units and Launch at Login agree everywhere

    func testUnitsAreSavedAndFollowTheSharedSettings() throws {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(selected(f.pageView, "settings.unit.temperature"), 0)
        segment(f, "settings.unit.temperature", 1)
        XCTAssertEqual(f.schema.temperature, "fahrenheit")
        XCTAssertEqual(f.savedSchema?.temperature, "fahrenheit")

        let owner = try XCTUnwrap(f.app.topbarCommands)
        XCTAssertNoThrow(try owner.setNetworkUnit(.bits, expectedRevision: owner.snapshot.revision))
        XCTAssertEqual(selected(f.pageView, "settings.unit.network"), 1, "A change made elsewhere reaches Settings")
        segment(f, "settings.unit.network", 0)
        XCTAssertEqual(f.schema.networkUnit, "bytes")
    }

    /// Task 7: Decimal is the first segment and Binary the second, for both rows.
    func testMemoryAndStorageUnitsAreChosenHereAndSaved() throws {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(view(f, "settings.unit.memory", as: NSSegmentedControl.self).map { s in (0..<s.segmentCount).map { s.label(forSegment: $0) } },
                       ["Decimal", "Binary"])
        XCTAssertEqual(selected(f.pageView, "settings.unit.memory"), 1, "Memory starts on Binary, as before")
        XCTAssertEqual(selected(f.pageView, "settings.unit.storage"), 0, "Storage starts on Decimal, as before")
        XCTAssertEqual(text(f, "settings.unit.memory.title"), "Memory")
        XCTAssertEqual(text(f, "settings.unit.storage.title"), "Storage")
        XCTAssertTrue(text(f, "settings.units.note").contains("1,000"), "The note says what each choice means")

        segment(f, "settings.unit.memory", 0)
        XCTAssertEqual(f.schema.memoryUnit, "decimal")
        XCTAssertEqual(f.savedSchema?.memoryUnit, "decimal")
        segment(f, "settings.unit.storage", 1)
        XCTAssertEqual(f.schema.capacityUnit, "binary")
        XCTAssertEqual(f.savedSchema?.capacityUnit, "binary")
        XCTAssertEqual(f.schema.memoryUnit, "decimal", "Each row changes only its own unit")

        let owner = try XCTUnwrap(f.app.topbarCommands as? GeneralSettingsCommands)
        try owner.setMemoryUnit(.binary, expectedRevision: owner.snapshot.revision)
        XCTAssertEqual(selected(f.pageView, "settings.unit.memory"), 1, "A change made elsewhere reaches Settings")
        try owner.setMemoryUnit(.decimal, expectedRevision: owner.snapshot.revision)
        XCTAssertEqual(selected(f.pageView, "settings.unit.memory"), 0, "Both ways")

        f.port.failCommit = true
        segment(f, "settings.unit.storage", 0)
        XCTAssertEqual(f.schema.capacityUnit, "binary", "Nothing was saved")
        XCTAssertEqual(selected(f.pageView, "settings.unit.storage"), 1, "The control shows the saved unit again")
        XCTAssertNotNil(shownError(f), "A failed save is explained")
    }

    func testAFailedUnitSaveIsExplainedAndTheControlShowsTheSavedUnit() {
        let f = Fixture(); defer { f.cleanup() }
        f.port.failCommit = true
        segment(f, "settings.unit.temperature", 1)
        XCTAssertEqual(f.schema.temperature, "celsius", "Nothing was saved")
        XCTAssertEqual(selected(f.pageView, "settings.unit.temperature"), 0, "The control shows the saved unit again")
        XCTAssertNotNil(shownError(f), "A failed save is explained")
        f.port.failCommit = false
        segment(f, "settings.unit.temperature", 1)
        XCTAssertEqual(f.schema.temperature, "fahrenheit", "Retry works")
        XCTAssertNil(shownError(f), "The message clears after a successful change")
    }

    func testUnitsAndLaunchAtLoginLiveHereAlone() {
        let f = Fixture(); defer { f.cleanup() }
        let note = text(f, "settings.units.note")
        XCTAssertFalse(note.contains("Topbar") || note.localizedCaseInsensitiveContains("menus"),
                       "The units are set here only: \(note)")
    }

    func testLaunchAtLoginIsTheSharedStateAndAsksForInstallationOutsideApplications() throws {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(view(f, "settings.login", as: NSButton.self)?.state, .off)
        flip(f, "settings.login")
        XCTAssertEqual(f.service.calls, ["register"])
        XCTAssertEqual(view(f, "settings.login", as: NSButton.self)?.state, .on)
        XCTAssertTrue(text(f, "settings.login.detail").contains("opens when you log in"))
        XCTAssertEqual(f.login.toggle(), .changed)
        XCTAssertEqual(view(f, "settings.login", as: NSButton.self)?.state, .off, "A change made elsewhere reaches Settings")
        f.service.state = .requiresApproval
        f.login.refresh()
        XCTAssertEqual(view(f, "settings.login", as: NSButton.self)?.state, .mixed)
        XCTAssertTrue(text(f, "settings.login.detail").contains("System Settings"), text(f, "settings.login.detail"))

        let g = Fixture(bundle: "/Users/you/Projects/BatteryBar/.build/Haris.app"); defer { g.cleanup() }
        flip(g, "settings.login")
        XCTAssertEqual(g.service.calls, [], "A copy outside Applications never registers")
        XCTAssertEqual(view(g, "settings.login", as: NSButton.self)?.state, .off, "The box shows the real state")
        XCTAssertTrue(shownError(g)?.contains("Applications") == true, "It asks for installation first: \(shownError(g) ?? "nil")")
    }

    // MARK: - Criterion 4: a reset touches only its own data

    func testRestoreDefaultsResetsOnlyAppearanceAndUnits() throws {
        var schema = PreferencesSchema()
        schema.appearance = "dark"; schema.temperature = "fahrenheit"; schema.networkUnit = "bits"
        schema.visible = ["cpu", "battery"]; schema.mode = "combined"; schema.combinedOrder = ["sensors", "cpu"]
        schema.memoryUnit = "decimal"; schema.capacityUnit = "binary"; schema.intervals[SourceID.cpuFast.rawValue] = 5
        let f = Fixture(schema); defer { f.cleanup() }
        flip(f, "settings.login")

        press(f, "settings.restore")
        var expected = schema
        expected.appearance = "system"; expected.temperature = "celsius"; expected.networkUnit = "bytes"
        expected.memoryUnit = "binary"; expected.capacityUnit = "decimal"
        XCTAssertEqual(f.schema, expected, "Only appearance and units change")
        XCTAssertEqual(f.savedSchema, expected, "In one saved change")
        XCTAssertEqual(f.appearances.last, .system, "The default appearance applies at once")
        XCTAssertEqual(selected(f.pageView, "settings.unit.temperature"), 0)
        XCTAssertEqual(selected(f.pageView, "settings.appearance"), 0)
        XCTAssertEqual(f.service.calls, ["register"], "Launch at Login is left alone")
    }

    // MARK: - Issue #216: Disk Breakdown

    func testKeepItUpToDateIsOnByDefaultSavedAndExplained() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertNotNil(view(f, "settings.card.diskBreakdown", as: NSView.self))
        XCTAssertEqual(view(f, "settings.disk.keep", as: NSButton.self)?.title, "Keep it up to date")
        XCTAssertEqual(view(f, "settings.disk.keep", as: NSButton.self)?.state, .on, "On by default")
        XCTAssertTrue(enabled(f, "settings.disk.keep"))
        XCTAssertEqual(text(f, "settings.disk.note"),
            "Haris scans your startup disk again every 6 hours while your Mac is charging, at low priority. Nothing is sent anywhere.")
        XCTAssertEqual(text(f, "settings.disk.status"), "Starts after you scan Home or the startup disk on the Disk page.")
        f.disk.record(DiskAutoRefreshTests.manual)
        XCTAssertEqual(text(f, "settings.disk.status"), "Last scan: today at 8:00 AM", "Follows the record")
        // B8 step 6: a startup disk scan starts the refresh too.
        f.disk.record(DiskBreakdown(scope: "Startup Disk", date: DiskAutoRefreshTests.manualDate.addingTimeInterval(3_600),
                                    items: [.init(name: "Users", bytes: 9)]))
        XCTAssertEqual(text(f, "settings.disk.status"), "Last scan: today at 9:00 AM", "Either scope")
        flip(f, "settings.disk.keep")
        XCTAssertFalse(f.disk.keepUpToDate)
        XCTAssertEqual(view(f, "settings.disk.keep", as: NSButton.self)?.state, .off)
    }

    func testRestoreDefaultsLeavesKeepItUpToDate() {
        var schema = PreferencesSchema()
        schema.appearance = "dark"
        let f = Fixture(schema); defer { f.cleanup() }
        flip(f, "settings.disk.keep")
        press(f, "settings.restore")
        XCTAssertEqual(f.schema.appearance, "system", "Restore Defaults ran")
        XCTAssertFalse(f.disk.keepUpToDate, "The owner's choice stays")
        XCTAssertEqual(view(f, "settings.disk.keep", as: NSButton.self)?.state, .off)
    }

    private func diskPage(_ store: DiskBreakdownStore) -> SettingsPageController {
        let page = SettingsPageController(commands: { nil }, login: { nil }, diskBreakdown: { store },
            now: { DiskAutoRefreshTests.manualDate.addingTimeInterval(3_600) }, timeZone: TimeZone(identifier: "UTC")!)
        page.attach()
        return page
    }

    func testWithARecordTheSwitchCanBeChangedAndTheLastBreakdownStays() {
        let store = DiskBreakdownStore(persistence: DiskBreakdownTests.MemoryFile())
        store.record(DiskAutoRefreshTests.manual)
        let page = diskPage(store); defer { page.detach() }
        XCTAssertEqual(view(page.view, "settings.disk.keep", as: NSButton.self)?.isEnabled, true)
        XCTAssertEqual(view(page.view, "settings.disk.status", as: NSTextField.self)?.stringValue.hasPrefix("Last scan: "), true)
        XCTAssertEqual(store.current, DiskAutoRefreshTests.manual)
    }

    func testASwitchThatCannotBeSavedIsExplained() {
        final class Refusing: DiskBreakdownPersistence {
            func load() throws -> Data? { nil }
            func save(_ data: Data) throws { throw CocoaError(.fileWriteNoPermission) }
        }
        let store = DiskBreakdownStore(persistence: DiskBreakdownTests.MemoryFile(), settings: Refusing())
        let page = diskPage(store); defer { page.detach() }
        let keep = view(page.view, "settings.disk.keep", as: NSButton.self)
        keep?.state = .off
        fire(keep)
        XCTAssertEqual(keep?.state, .on, "Shows the saved choice")
        XCTAssertEqual(view(page.view, "settings.error", as: NSTextField.self)?.stringValue, "Couldn't change Keep it up to date.")
    }

    func testTheWindowsSettingsPageUsesTheAppsRecord() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.settings)
        flip(f, "settings.disk.keep")
        XCTAssertFalse(f.disk.keepUpToDate, "The window's page changes the app's one switch")
    }

    // MARK: - Criterion 5: keyboard, VoiceOver, light and dark

    func testEveryControlIsLabelledAndReachableWithTab() throws {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.settings)
        let all = descendants(f.pageView)
        let controls = all.filter { $0.accessibilityIdentifier().hasPrefix("settings.") && $0 is NSControl
            && (!($0 is NSTextField) || $0 is NSSecureTextField) }
        XCTAssertGreaterThanOrEqual(controls.count, 14,
            "Appearance, four units, login, automatic updates, restore, the Trash switch and button, clear Reports, Contact Support")
        for control in controls {
            XCTAssertFalse((control.accessibilityLabel() ?? "").isEmpty, "\(control.accessibilityIdentifier()) has a VoiceOver label")
        }
        guard let start = all.first(where: { $0 is SidebarNavButton }) else { return XCTFail("No sidebar") }
        var visited: [NSView] = []
        var next: NSView? = start
        while let current = next, visited.count < 500 {
            visited.append(current); next = current.nextKeyView
            if next === start { break }
        }
        XCTAssertTrue(next === start, "Tab returns to the sidebar after the page")
        let reached = Set(visited.map(ObjectIdentifier.init))
        for control in controls {
            XCTAssertTrue(reached.contains(ObjectIdentifier(control)), "Tab reaches \(control.accessibilityIdentifier())")
        }
    }

    func testThePageDrawsInLightAndDark() throws {
        let f = Fixture(); defer { f.cleanup() }
        func brightness(_ name: NSAppearance.Name) throws -> CGFloat {
            let view = try XCTUnwrap(f.page?.view)
            view.appearance = NSAppearance(named: name)
            view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let color = try XCTUnwrap(rep.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
            return color.brightnessComponent
        }
        XCTAssertGreaterThan(try brightness(.aqua), 0.8, "Light background in light mode")
        XCTAssertLessThan(try brightness(.darkAqua), 0.3, "Dark background in dark mode")
    }

    /// The owner's try of task 4a: a card was stretched to the left column's
    /// height, with empty space below its last row. Each card ends below its last row.
    func testEveryCardIsOnlyAsTallAsWhatItHolds() throws {
        let f = Fixture(); defer { f.cleanup() }
        let view = try XCTUnwrap(f.page?.view)
        view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
        view.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let cards = all(view).filter { $0.accessibilityIdentifier().hasPrefix("settings.card.") }
        XCTAssertGreaterThanOrEqual(cards.count, 8)
        for card in cards {
            let stack = try XCTUnwrap(card.subviews.first { $0 is NSStackView } as? NSStackView)
            let last = try XCTUnwrap(stack.arrangedSubviews.last { !$0.isHidden })
            let rect = card.convert(last.bounds, from: last)
            let below = card.isFlipped ? card.bounds.maxY - rect.maxY : rect.minY
            XCTAssertLessThanOrEqual(below, 17, "\(card.accessibilityIdentifier()) has no empty space below its last row")
        }
        // The owner's second try: the extra height then went inside a card, between
        // its rows. No stack in a card has gaps wider than its own spacing.
        for card in cards {
            for stack in all(card).compactMap({ $0 as? NSStackView }) where stack.orientation == .vertical {
                let rows = stack.arrangedSubviews.filter { !$0.isHidden }
                    .map { (view: $0, rect: stack.convert($0.bounds, from: $0)) }
                    .sorted { stack.isFlipped ? $0.rect.minY < $1.rect.minY : $0.rect.minY > $1.rect.minY }
                guard let last = rows.last else { continue }
                for (above, next) in zip(rows, rows.dropFirst()) {
                    let custom = stack.customSpacing(after: above.view)
                    let spacing = custom == NSStackView.useDefaultSpacing ? stack.spacing : custom
                    let gap = stack.isFlipped ? next.rect.minY - above.rect.maxY : above.rect.minY - next.rect.maxY
                    XCTAssertLessThanOrEqual(gap, spacing + 1, "\(stack.accessibilityIdentifier()) in \(card.accessibilityIdentifier()) has no extra space between rows")
                }
                let end = stack.isFlipped ? stack.bounds.maxY - last.rect.maxY : last.rect.minY
                XCTAssertLessThanOrEqual(end, stack.edgeInsets.bottom + 1, "\(stack.accessibilityIdentifier()) in \(card.accessibilityIdentifier()) ends at its last row")
            }
        }
    }

    func testEveryControlHasAVoiceOverLabelAndTheKeyChainReachesIt() throws {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.settings)
        assertLabelledAndReachableWithTab(f.pageView, page: "settings", minimum: 14)
    }
}

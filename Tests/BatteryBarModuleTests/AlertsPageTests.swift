import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// US4 step 2: the Alerts page, driven through its real controls with a fake
/// notification service and synthetic readings. No real notification is posted.
final class AlertsPageTests: XCTestCase {
    typealias FakeNotifications = AlertsControllerTests.FakeNotifications
    typealias Storage = AlertsControllerTests.Storage

    private final class Fixture {
        var now: Double = 0
        var date = Date(timeIntervalSince1970: 1_000_000)
        var unit = "celsius"
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        let notifications = FakeNotifications()
        let storage = Storage()
        var alerts: AlertsController!
        var page: AlertsPageController?
        var window: MainWindowController?
        var root: NSView?
        var app: AppDelegate?
        var opened = 0
        var tickers: [(seconds: Double, tick: () -> Void)] = []
        var tickerCancels = 0

        init(saved: Data? = nil, permission: NotificationPermission = .notDetermined, withWindow: Bool = false,
             before: (Fixture) -> Void = { _ in }) {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            runtime.configure(intervals: PreferencesSchema().intervals)
            notifications.current = permission
            storage.data = saved
            alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
                                      clock: { self.now }, now: { self.date }, temperatureUnit: { self.unit },
                                      processes: BusyAppAlertsTests.Sampler())
            before(self)
            if withWindow {
                window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { self.root = $0 },
                    showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { self.now }, deliverOnMain: { $0() })
                app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                                  runtime: runtime, controllers: [], mainWindow: window, alerts: alerts)
                XCTAssertNoThrow(try app?.startMonitoring())
            } else {
                alerts.start()
                let page = AlertsPageController(alerts: { [weak self] in self?.alerts }, unit: { [weak self] in self?.unit ?? "celsius" },
                    formatTime: { _ in "10:41" }, openSettings: { [weak self] in self?.opened += 1 },
                    startTicker: { [weak self] seconds, tick in
                        self?.tickers.append((seconds, tick))
                        return { self?.tickerCancels += 1 }
                    })
                self.page = page
                page.attach()
            }
        }
        var pageView: NSView { root ?? page!.view }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func read(_ id: SourceID, _ detail: ModuleDetail?, at time: Double) {
            now = time
            runtime.pulse()
            let fake = source(id)
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                }
                let details = request.details.map { kind in
                    DetailSample(kind: kind, state: detail.map { .available($0) } ?? .unavailable(.unsupported),
                                 capturedAt: now, displayTime: wall, completeness: .complete)!
                }
                _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
            }
            runtime.pulse()
        }
        func hot(from start: Double) {
            for t in stride(from: start, through: start + 120, by: 5) {
                read(.sensors, AlertsControllerTests.sensors(cpu: 95), at: t)
            }
        }
        func cleanup() {
            page?.detach(); window?.shutdown()
            (app?.topbarCommands as? TopbarController)?.shutdown()
            alerts.shutdown(); runtime.shutdown()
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
    private func flip(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let toggle = view(f, id, as: NSSwitch.self, file: file, line: line) else { return }
        toggle.state = toggle.state == .on ? .off : .on
        fire(toggle, file: file, line: line)
    }
    private func choose(_ f: Fixture, _ id: String, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let popup = view(f, id, as: NSPopUpButton.self, file: file, line: line) else { return }
        XCTAssertNotNil(popup.item(withTitle: title), "\(id) offers \(title)", file: file, line: line)
        popup.selectItem(withTitle: title)
        fire(popup, file: file, line: line)
    }
    private func press(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        fire(view(f, id, as: NSButton.self, file: file, line: line), file: file, line: line)
    }
    private func selected(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
        view(f, id, as: NSPopUpButton.self, file: file, line: line)?.titleOfSelectedItem
    }
    private func on(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool? {
        view(f, id, as: NSSwitch.self, file: file, line: line).map { $0.state == .on }
    }
    private func text(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        view(f, id, as: NSTextField.self, file: file, line: line)?.stringValue ?? ""
    }
    private func title(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        view(f, id, as: NSButton.self, file: file, line: line)?.title ?? ""
    }
    private func shown(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard let found = view(f, id, file: file, line: line) else { return false }
        return !found.isHiddenOrHasHiddenAncestor
    }
    private static let kinds = ["heat", "diskSpace", "lowBattery", "chargerDisconnected", "busyApp", "driveHealth"]

    // MARK: - Criterion 6: the page shows each rule and its state

    func testShowsEveryRuleOffWithItsLimitsAndNoAlertsYet() {
        let f = Fixture(); defer { f.cleanup() }
        for kind in Self.kinds {
            XCTAssertEqual(on(f, "alerts.\(kind).enabled"), false, kind)
            XCTAssertEqual(text(f, "alerts.\(kind).last"), "Last alert: none yet", kind)
        }
        XCTAssertEqual(selected(f, "alerts.heat.threshold"), "90 °C")
        XCTAssertEqual(selected(f, "alerts.heat.dwell"), "2 minutes")
        XCTAssertEqual(text(f, "alerts.heat.reset"), "Ready again below 85 °C.")
        XCTAssertEqual(selected(f, "alerts.diskSpace.threshold"), "10 GB")
        XCTAssertEqual(selected(f, "alerts.diskSpace.dwell"), "1 minute")
        XCTAssertEqual(text(f, "alerts.diskSpace.reset"), "Ready again above 12 GB free.")
        XCTAssertEqual(selected(f, "alerts.lowBattery.threshold"), "20%")
        XCTAssertEqual(selected(f, "alerts.lowBattery.dwell"), "1 minute")
        XCTAssertEqual(text(f, "alerts.lowBattery.reset"), "Ready again above 25%.")
        XCTAssertEqual(text(f, "alerts.chargerDisconnected.reset"), "Ready again when the charger is connected.")
        XCTAssertEqual(text(f, "alerts.permission"), "Not asked yet. macOS asks when you turn on the first alert.")
        XCTAssertFalse(shown(f, "alerts.permission.settings"))
        XCTAssertEqual(text(f, "alerts.mute.state"), "Not muted")
        XCTAssertEqual(title(f, "alerts.mute.button"), "Mute All for 1 Hour")
        XCTAssertEqual(text(f, "alerts.note.cooldown"),
                       "After an alert, the same alert waits 30 minutes before it can show again. Charger alerts show every time.",
                       "The charger alerts have no cooldown (B10, owner decision Q5)")
        XCTAssertTrue(text(f, "alerts.note.reading").contains("even when"), "The page says alerts read values with items hidden")
        XCTAssertFalse(shown(f, "alerts.readonly"))
        XCTAssertFalse(shown(f, "alerts.error"))
    }

    func testTurningARuleOnSavesItAndAsksForPermission() {
        let f = Fixture(); defer { f.cleanup() }
        flip(f, "alerts.heat.enabled")
        XCTAssertTrue(f.alerts.settings.heat.enabled)
        XCTAssertEqual(f.notifications.requests, 1)
        XCTAssertEqual(on(f, "alerts.heat.enabled"), true)
        XCTAssertEqual(text(f, "alerts.permission"), "Allowed")
        let reopened = AlertSettingsStore(persistence: f.storage)
        reopened.open()
        XCTAssertTrue(reopened.settings.heat.enabled, "Saved")
        flip(f, "alerts.heat.enabled")
        XCTAssertFalse(f.alerts.settings.heat.enabled)
    }

    func testChoosingALimitSavesItWithItsResetPoint() {
        let f = Fixture(); defer { f.cleanup() }
        choose(f, "alerts.heat.threshold", "85 °C")
        XCTAssertEqual(f.alerts.settings.heat.threshold, 85)
        XCTAssertEqual(f.alerts.settings.heat.reset, 80)
        XCTAssertEqual(text(f, "alerts.heat.reset"), "Ready again below 80 °C.")
        choose(f, "alerts.heat.dwell", "5 minutes")
        XCTAssertEqual(f.alerts.settings.heat.dwell, 300)
        choose(f, "alerts.diskSpace.threshold", "20 GB")
        XCTAssertEqual(f.alerts.settings.diskSpace.threshold, 20_000_000_000)
        XCTAssertEqual(f.alerts.settings.diskSpace.reset, 22_000_000_000)
        XCTAssertEqual(text(f, "alerts.diskSpace.reset"), "Ready again above 22 GB free.")
        choose(f, "alerts.lowBattery.threshold", "15%")
        XCTAssertEqual(f.alerts.settings.lowBattery.threshold, 15)
        XCTAssertEqual(f.alerts.settings.lowBattery.reset, 20)
        choose(f, "alerts.lowBattery.dwell", "30 seconds")
        XCTAssertEqual(f.alerts.settings.lowBattery.dwell, 30)
        XCTAssertEqual(AlertKind.allCases.filter { f.alerts.settings[$0].enabled }, [.chargerConnected],
                       "Changing a limit does not turn a rule on; only the glow-only charger rule starts on (B10)")
        XCTAssertEqual(f.notifications.requests, 0)
    }

    func testASavedLimitOutsideTheChoicesIsShown() {
        var saved = AlertSettings(); saved.heat.threshold = 77; saved.heat.reset = 72
        saved.lowBattery.threshold = 17.5; saved.lowBattery.reset = 22.5; saved.lowBattery.dwell = 90
        let f = Fixture(saved: try! JSONEncoder().encode(saved)); defer { f.cleanup() }
        XCTAssertEqual(selected(f, "alerts.heat.threshold"), "77 °C")
        XCTAssertEqual(selected(f, "alerts.lowBattery.threshold"), "17.5%", "Not rounded to a value it isn't")
        XCTAssertEqual(selected(f, "alerts.lowBattery.dwell"), "90 seconds")
        XCTAssertEqual(text(f, "alerts.heat.reset"), "Ready again below 72 °C.")
    }

    func testASavedLimitNextToAChoiceKeepsBothDistinct() {
        var saved = AlertSettings(); saved.heat.threshold = 89.99; saved.heat.reset = 84.99
        for unit in ["celsius", "fahrenheit"] {
            let f = Fixture(saved: try! JSONEncoder().encode(saved), before: { $0.unit = unit }); defer { f.cleanup() }
            let popup = view(f, "alerts.heat.threshold", as: NSPopUpButton.self)
            XCTAssertEqual(popup?.selectedItem?.representedObject as? Double, 89.99, "\(unit): the saved value is selected")
            XCTAssertTrue(popup?.itemArray.contains { $0.representedObject as? Double == 90 } ?? false, "\(unit): the preset stays")
            XCTAssertEqual(Set(popup?.itemTitles ?? []).count, popup?.numberOfItems, "\(unit): every choice has its own title")
            XCTAssertEqual(popup?.titleOfSelectedItem, unit == "celsius" ? "89.99 °C" : "193.98 °F")
            XCTAssertEqual(selected(f, "alerts.heat.dwell"), "2 minutes")
        }
    }

    func testTemperatureChoicesFollowTheUnit() {
        let f = Fixture(before: { $0.unit = "fahrenheit" }); defer { f.cleanup() }
        XCTAssertEqual(selected(f, "alerts.heat.threshold"), "194 °F")
        XCTAssertEqual(text(f, "alerts.heat.reset"), "Ready again below 185 °F.")
        choose(f, "alerts.heat.threshold", "185 °F")
        XCTAssertEqual(f.alerts.settings.heat.threshold, 85, "Saved in °C")
    }

    // MARK: - Criterion 4: permission on the page

    func testDeniedPermissionExplainsAndOffersSettings() {
        let f = Fixture(permission: .denied); defer { f.cleanup() }
        XCTAssertEqual(text(f, "alerts.permission"), "Turned off in System Settings. Notifications can't be shown; the screen glow still works.")
        XCTAssertTrue(shown(f, "alerts.permission.settings"))
        press(f, "alerts.permission.settings")
        XCTAssertEqual(f.opened, 1)
        f.notifications.current = .authorized
        f.page?.detach(); f.page?.attach()
        XCTAssertEqual(text(f, "alerts.permission"), "Allowed", "Showing the page checks again")
        XCTAssertFalse(shown(f, "alerts.permission.settings"))
        XCTAssertEqual(f.notifications.requests, 0, "Checking is not asking")
    }

    func testPermissionTurnedOnWhileThePageStaysOpenIsNoticed() {
        let f = Fixture(permission: .denied); defer { f.cleanup() }
        press(f, "alerts.permission.settings")
        f.notifications.current = .authorized
        f.tickers.first?.tick()
        XCTAssertEqual(text(f, "alerts.permission"), "Allowed", "Coming back from System Settings without leaving the page")
        XCTAssertEqual(f.alerts.permission, .authorized, "Alerts can be sent again")
        XCTAssertEqual(f.notifications.requests, 0)
    }

    func testUnavailablePermissionExplains() {
        let f = Fixture(permission: .unavailable); defer { f.cleanup() }
        XCTAssertEqual(text(f, "alerts.permission"), "Not available in this copy. Open Haris from the Applications folder.")
        XCTAssertFalse(shown(f, "alerts.permission.settings"))
    }

    // MARK: - Criterion 2: mute

    func testMuteForAnHourAndUnmute() {
        let f = Fixture(); defer { f.cleanup() }
        press(f, "alerts.mute.button")
        XCTAssertTrue(f.alerts.isMuted)
        XCTAssertEqual(f.alerts.mutedUntil, f.date.addingTimeInterval(3_600))
        XCTAssertEqual(text(f, "alerts.mute.state"), "Muted until 10:41")
        XCTAssertEqual(title(f, "alerts.mute.button"), "Unmute")
        press(f, "alerts.mute.button")
        XCTAssertFalse(f.alerts.isMuted)
        XCTAssertEqual(text(f, "alerts.mute.state"), "Not muted")
    }

    func testTheTickerShowsMutingEndingAndStopsWithThePage() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(f.tickers.count, 1, "One ticker while the page is shown")
        XCTAssertEqual(f.tickers.first?.seconds, 15)
        press(f, "alerts.mute.button")
        f.date = f.date.addingTimeInterval(3_601)
        f.tickers.first?.tick()
        XCTAssertEqual(text(f, "alerts.mute.state"), "Not muted")
        f.page?.detach()
        XCTAssertEqual(f.tickerCancels, 1)
    }

    // MARK: - What happened to the last alert

    func testTheLastAlertSaysWhatHappened() throws {
        let cases: [(String, (Fixture) -> Void)] = [
            ("Last alert: 10:41, sent", { _ in }),
            ("Last alert: 10:41, not shown: muted", { $0.alerts.mute(for: 3_600) }),
            ("Last alert: 10:41, not shown: notifications are off", { $0.notifications.postResult = .notPermitted(.denied); $0.notifications.current = .denied }),
            ("Last alert: 10:41, couldn't be shown", { $0.notifications.postResult = .failed }),
            ("Last alert: 10:41, sending…", { $0.notifications.holdPosts = true }),
        ]
        for (expected, prepare) in cases {
            let f = Fixture(permission: .authorized); defer { f.cleanup() }
            flip(f, "alerts.heat.enabled")
            prepare(f)
            f.hot(from: 0)
            XCTAssertEqual(text(f, "alerts.heat.last"), expected, "The page follows the alert as it happens")
        }
    }

    // MARK: - Refused changes

    func testARefusedChangeShowsWhyAndKeepsTheRealSettings() {
        let f = Fixture(); defer { f.cleanup() }
        f.storage.failSave = true
        flip(f, "alerts.heat.enabled")
        XCTAssertEqual(text(f, "alerts.error"), "The change couldn't be saved. Your alerts are unchanged; you can try again.")
        XCTAssertTrue(shown(f, "alerts.error"))
        XCTAssertEqual(on(f, "alerts.heat.enabled"), false, "The switch shows the real setting")
        XCTAssertEqual(f.notifications.requests, 0)
        f.storage.failSave = false
        flip(f, "alerts.heat.enabled")
        XCTAssertFalse(shown(f, "alerts.error"), "A later change clears the message")
    }

    func testNewerSettingsAreShownReadOnly() {
        let f = Fixture(saved: Data(#"{"version":2}"#.utf8)); defer { f.cleanup() }
        XCTAssertTrue(shown(f, "alerts.readonly"))
        XCTAssertEqual(text(f, "alerts.readonly"), "These alerts were saved by a newer Haris version and can't be changed here.")
        for kind in Self.kinds {
            XCTAssertEqual(view(f, "alerts.\(kind).enabled", as: NSSwitch.self)?.isEnabled, false, kind)
        }
        XCTAssertEqual(view(f, "alerts.heat.threshold", as: NSPopUpButton.self)?.isEnabled, false)
    }

    // MARK: - B10 step 3: the Screen Glow card

    private func checked(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool? {
        view(f, id, as: NSButton.self, file: file, line: line).map { $0.state == .on }
    }
    private func tick(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let box = view(f, id, as: NSButton.self, file: file, line: line) else { return }
        box.state = box.state == .on ? .off : .on
        fire(box, file: file, line: line)
    }
    private static let glowControls = ["alerts.glow.enabled", "alerts.glow.strength", "alerts.glow.chargerConnected", "alerts.glow.everyDisplay"]

    func testTheScreenGlowCardShowsItsDefaults() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(text(f, "alerts.glow.title"), "Screen Glow")
        XCTAssertEqual(on(f, "alerts.glow.enabled"), true, "On from the first launch")
        XCTAssertEqual(view(f, "alerts.glow.strength", as: NSPopUpButton.self)?.itemTitles, ["Subtle", "Medium", "Bold"])
        XCTAssertEqual(selected(f, "alerts.glow.strength"), "Medium")
        XCTAssertEqual(checked(f, "alerts.glow.chargerConnected"), true)
        XCTAssertEqual(checked(f, "alerts.glow.everyDisplay"), true)
        XCTAssertEqual(text(f, "alerts.glow.detail"), "Glow the screen edges when an alert shows.")
        XCTAssertEqual(text(f, "alerts.glow.note"), "Works even when notifications are turned off.")
        XCTAssertEqual(title(f, "alerts.glow.chargerConnected"), "Also glow when the charger is connected")
        XCTAssertEqual(text(f, "alerts.glow.chargerConnected.note"), "Green, with no notification.")
        XCTAssertEqual(title(f, "alerts.glow.everyDisplay"), "Show on every display")
        XCTAssertEqual(text(f, "alerts.glow.everyDisplay.note"), "Off: only the display with the mouse pointer.")
        for id in Self.glowControls {
            XCTAssertEqual(view(f, id, as: NSControl.self)?.isEnabled, true, "\(id) can be changed")
        }
    }

    func testTheScreenGlowCardSitsUnderTheNotificationsCard() throws {
        let f = Fixture(); defer { f.cleanup() }
        let glow = try XCTUnwrap(view(f, "alerts.card.glow", as: NSView.self))
        let notifications = try XCTUnwrap(view(f, "alerts.card.notifications", as: NSView.self))
        let column = try XCTUnwrap(notifications.superview as? NSStackView)
        XCTAssertTrue(glow.superview === column, "The same column")
        let order = column.arrangedSubviews.map { $0.accessibilityIdentifier() }
        XCTAssertEqual(order.firstIndex(of: "alerts.card.glow"), order.firstIndex(of: "alerts.card.notifications").map { $0 + 1 },
                       "Right under the Notifications card")
    }

    func testEachGlowControlSavesOnlyItsOwnSetting() throws {
        let f = Fixture(); defer { f.cleanup() }
        var expected = f.alerts.settings
        func saved() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.storage.data)) as? [String: Any])
        }
        choose(f, "alerts.glow.strength", "Bold")
        expected.glow.strength = .bold
        XCTAssertEqual(f.alerts.settings, expected, "Only the strength")
        XCTAssertEqual((try saved()["glow"] as? [String: Any])?["strength"] as? String, "bold")

        tick(f, "alerts.glow.everyDisplay")
        expected.glow.everyDisplay = false
        XCTAssertEqual(f.alerts.settings, expected, "Only every display")
        XCTAssertEqual((try saved()["glow"] as? [String: Any])?["everyDisplay"] as? Bool, false)

        tick(f, "alerts.glow.chargerConnected")
        expected.chargerConnected.enabled = false
        XCTAssertEqual(f.alerts.settings, expected, "Only the charger-connected rule")
        XCTAssertEqual((try saved()["chargerConnected"] as? [String: Any])?["enabled"] as? Bool, false)

        flip(f, "alerts.glow.enabled")
        expected.glow.enabled = false
        XCTAssertEqual(f.alerts.settings, expected, "Only the glow switch")
        XCTAssertEqual((try saved()["glow"] as? [String: Any])?["enabled"] as? Bool, false)

        tick(f, "alerts.glow.chargerConnected")
        XCTAssertTrue(f.alerts.settings.chargerConnected.enabled)
        XCTAssertEqual(f.notifications.requests, 0, "The glow asks for no permission")
        XCTAssertEqual(on(f, "alerts.glow.enabled"), false)
        XCTAssertEqual(selected(f, "alerts.glow.strength"), "Bold")
        XCTAssertEqual(checked(f, "alerts.glow.everyDisplay"), false)
        XCTAssertEqual(checked(f, "alerts.glow.chargerConnected"), true)
    }

    func testARefusedGlowChangeShowsWhyAndKeepsTheRealSetting() {
        let f = Fixture(); defer { f.cleanup() }
        f.storage.failSave = true
        choose(f, "alerts.glow.strength", "Subtle")
        XCTAssertTrue(shown(f, "alerts.error"))
        XCTAssertEqual(selected(f, "alerts.glow.strength"), "Medium", "The popup shows the real setting")
        tick(f, "alerts.glow.everyDisplay")
        XCTAssertEqual(checked(f, "alerts.glow.everyDisplay"), true)
        tick(f, "alerts.glow.chargerConnected")
        XCTAssertEqual(checked(f, "alerts.glow.chargerConnected"), true)
        flip(f, "alerts.glow.enabled")
        XCTAssertEqual(on(f, "alerts.glow.enabled"), true)
        XCTAssertEqual(f.alerts.settings, AlertSettings(), "Nothing changed")
    }

    func testNewerSettingsDisableTheGlowControls() {
        let f = Fixture(saved: Data(#"{"version":2}"#.utf8)); defer { f.cleanup() }
        for id in Self.glowControls {
            XCTAssertEqual(view(f, id, as: NSControl.self)?.isEnabled, false, id)
        }
    }

    // MARK: - In the window

    func testTheWindowShowsTheAlertsPageWithTheAppsAlerts() {
        let f = Fixture(permission: .authorized, withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.alerts)
        XCTAssertEqual(text(f, "alerts.permission"), "Allowed")
        flip(f, "alerts.lowBattery.enabled")
        XCTAssertTrue(f.alerts.settings.lowBattery.enabled, "The page edits the app's alerts")
    }

    func testTabMovesBetweenTheSidebarAndThePageBothWays() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.alerts)
        let all = descendants(f.pageView)
        let pageControls = Set(all.filter {
            $0.accessibilityIdentifier().hasPrefix("alerts.") && $0 is NSControl && !($0 is NSTextField)
                && !$0.isHiddenOrHasHiddenAncestor
        }.map(ObjectIdentifier.init))
        XCTAssertGreaterThanOrEqual(pageControls.count, 9, "Four switches, six choices and the mute button")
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

    func testEveryControlHasAVoiceOverNameAndTabReachesIt() {
        let f = Fixture(permission: .authorized, withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.alerts)
        assertLabelledAndReachableWithTab(f.pageView, page: "alerts", minimum: 11)
    }
}

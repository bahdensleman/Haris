import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #376: the Memory Pressure alert in the app. Synthetic memory
/// readings through the shared runtime, fake notifications and a fake process
/// sampler; nothing reads the Mac's memory, runs `ps` or posts a notification.
final class MemoryPressureAlertsTests: XCTestCase {
    typealias FakeNotifications = AlertsControllerTests.FakeNotifications
    typealias Storage = AlertsControllerTests.Storage

    private final class Fixture {
        var now: Double = 0
        var date = Date(timeIntervalSince1970: 1_000_000)
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        let notifications = FakeNotifications()
        let storage = Storage()
        let sampler = BusyAppAlertsTests.Sampler()
        var alerts: AlertsController!
        init(permission: NotificationPermission = .authorized) {
            storage.data = try! JSONEncoder().encode(AlertSettings.withoutChargerGlow)
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            runtime.configure(intervals: PreferencesSchema().intervals)
            notifications.current = permission
            alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
                                      clock: { self.now }, now: { self.date }, processes: sampler, every: { _, _ in {} })
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        var readSources: Set<SourceID> { Set(sources.filter { !$0.requests.isEmpty }.map(\.source)) }
        /// Finish every pending read of `id` with `detail`.
        func complete(_ id: SourceID, _ detail: ModuleDetail?) {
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
        func read(_ id: SourceID, _ detail: ModuleDetail?, at time: Double) {
            now = time
            runtime.pulse()
            complete(id, detail)
        }
        /// Memory is read every 2 s; one reading per step from `start` through `end`.
        func memory(_ detail: ModuleDetail?, from start: Double, through end: Double) {
            for t in stride(from: start, through: end, by: 2) { read(.memoryFast, detail, at: t) }
        }
        func enable(_ change: (inout AlertSettings) -> Void) throws {
            var settings = alerts.settings
            change(&settings)
            try alerts.update(settings)
            runtime.pulse()
        }
        var identifiers: [String] { notifications.posts.map(\.identifier) }
        func cleanup() { alerts.shutdown(); runtime.shutdown() }
    }

    static func memory(level: Int32?, swap: UInt64? = nil) -> ModuleDetail {
        let gib: UInt64 = 1 << 30
        return .memory(MemoryDetail(total: 16 * gib, app: 6 * gib, wired: 2 * gib, compressed: 1 * gib, cached: 4 * gib,
                                    used: 9 * gib, swap: swap.flatMap { MemorySwap(used: $0, total: 20_000_000_000) },
                                    pressureLevel: level, freePercent: nil)!)
    }
    private static let warning = memory(level: 2), critical = memory(level: 4), normal = memory(level: 1)
    private static let memoryID = "batterybar.alert.memoryPressure"

    // MARK: - The memory rule

    func testTheMemoryRuleReadsAndAlerts() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.memoryPressure.enabled = true }
        XCTAssertEqual(f.alerts.reading, [.ram], "The rule reads memory")
        XCTAssertEqual(f.readSources, [.memoryFast], "Only the fast memory reading")
        f.memory(Self.warning, from: 0, through: 298)
        XCTAssertEqual(f.notifications.posts.count, 0, "Under five minutes")
        f.read(.memoryFast, Self.critical, at: 300)
        XCTAssertEqual(f.identifiers, [Self.memoryID])
        XCTAssertEqual(f.alerts.last(.memoryPressure)?.outcome, .sent)
    }

    func testTurningTheMemoryRuleOffStopsItsReads() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.alerts.reading, [], "Off by default: nothing is read")
        try f.enable { $0.memoryPressure.enabled = true }
        XCTAssertEqual(f.alerts.reading, [.ram])
        try f.enable { $0.memoryPressure.enabled = false }
        XCTAssertEqual(f.alerts.reading, [])
        f.complete(.memoryFast, nil)
        let count = f.source(.memoryFast).requests.count
        for t in stride(from: 2.0, through: 200, by: 2) { f.now = t; f.runtime.pulse() }
        XCTAssertEqual(f.source(.memoryFast).requests.count, count, "Off: the reads stop")
    }

    func testTurningTheMemoryRuleOnAsksForPermission() throws {
        let f = Fixture(permission: .notDetermined); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.notifications.requests, 0, "Never at launch")
        try f.enable { $0.memoryPressure.enabled = true }
        XCTAssertEqual(f.notifications.requests, 1, "Like every other rule")
    }

    func testAMissingMemoryReadingRestartsTheWait() throws {
        for missing in [nil, Self.memory(level: nil)] as [ModuleDetail?] {
            let f = Fixture(); defer { f.cleanup() }
            f.alerts.start()
            try f.enable { $0.memoryPressure.enabled = true }
            f.memory(Self.warning, from: 0, through: 200)
            f.read(.memoryFast, missing, at: 202)
            f.memory(Self.warning, from: 204, through: 502)
            XCTAssertEqual(f.notifications.posts.count, 0, "\(String(describing: missing)): the wait restarted at 204")
            f.read(.memoryFast, Self.warning, at: 504)
            XCTAssertEqual(f.identifiers, [Self.memoryID])
        }
    }

    func testTheAlertTellsHowMuchSwapGrew() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.memoryPressure.enabled = true }
        f.read(.memoryFast, Self.memory(level: 2, swap: 1_000_000_000), at: 0)
        f.memory(Self.memory(level: 2, swap: 2_000_000_000), from: 2, through: 298)
        f.read(.memoryFast, Self.memory(level: 4, swap: 3_400_000_000), at: 300)
        let post = try XCTUnwrap(f.notifications.posts.first)
        XCTAssertEqual(post.identifier, Self.memoryID)
        XCTAssertEqual(post.title, "Memory pressure is high")
        XCTAssertEqual(post.body, "Your Mac has been short of memory for 5 minutes. Swap grew by 2.4 GB. Closing apps you don't need can help.")
    }

    // MARK: - The notification text

    func testTheNotificationText() throws {
        let plain = "Your Mac has been short of memory for 5 minutes. Closing apps you don't need can help."
        let cases: [(Double?, String)] = [
            (2_400_000_000, "Your Mac has been short of memory for 5 minutes. Swap grew by 2.4 GB. Closing apps you don't need can help."),
            (100_000_000, "Your Mac has been short of memory for 5 minutes. Swap grew by 0.1 GB. Closing apps you don't need can help."),
            (nil, plain),
            (99_000_000, plain),
            (0, plain),
        ]
        for (growth, body) in cases {
            let f = Fixture(); defer { f.cleanup() }
            f.alerts.start()
            f.alerts.deliver(AlertEvent(id: 77, kind: .memoryPressure, value: growth, rule: AlertSettings().memoryPressure))
            let post = try XCTUnwrap(f.notifications.posts.first, "\(String(describing: growth))")
            XCTAssertEqual(post.identifier, Self.memoryID)
            XCTAssertEqual(post.title, "Memory pressure is high")
            XCTAssertEqual(post.body, body, "\(String(describing: growth))")
        }
    }

    // MARK: - The card on the Alerts page

    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func find(_ root: NSView?, _ id: String) -> NSView? {
        all(root).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor }
    }
    private func text(_ root: NSView?, _ id: String) -> String? {
        guard let view = find(root, id) else { return nil }
        return (view as? NSTextField)?.stringValue ?? (view as? NSButton)?.title ?? view.accessibilityLabel()
    }
    private func fire(_ control: NSControl?, file: StaticString = #filePath, line: UInt = #line) {
        guard let control, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("Control has no action", file: file, line: line)
        }
        _ = target.perform(action, with: control)
    }
    private func flip(_ root: NSView?, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let toggle = find(root, id) as? NSSwitch else { return XCTFail("No switch \(id)", file: file, line: line) }
        toggle.state = toggle.state == .on ? .off : .on
        fire(toggle, file: file, line: line)
    }
    func testTheCardExplainsItself() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        let page = AlertsPageController(alerts: { f.alerts }, unit: { "celsius" }, formatTime: { _ in "10:41" },
                                        openSettings: {}, startTicker: { _, _ in {} })
        page.attach()
        defer { page.detach() }
        let root = page.view
        XCTAssertNotNil(find(root, "alerts.card.memoryPressure"))
        XCTAssertEqual(text(root, "alerts.memoryPressure.title"), "Memory Pressure")
        let toggle = try XCTUnwrap(find(root, "alerts.memoryPressure.enabled") as? NSSwitch)
        XCTAssertEqual(toggle.state, .off, "Off by default")
        XCTAssertEqual(text(root, "alerts.memoryPressure.detail"), "When macOS says memory is under pressure for 5 minutes.")
        XCTAssertEqual(text(root, "alerts.memoryPressure.reset"), "Ready again after 2 minutes back to normal.")
        XCTAssertEqual(text(root, "alerts.memoryPressure.last"), "Last alert: none yet")
        XCTAssertNil(find(root, "alerts.memoryPressure.threshold"), "No limit to choose")
        XCTAssertNil(find(root, "alerts.memoryPressure.dwell"), "No wait to choose")

        flip(root, "alerts.memoryPressure.enabled")
        XCTAssertTrue(f.alerts.settings.memoryPressure.enabled)
        XCTAssertEqual(f.alerts.reading, [.ram])
        f.memory(Self.warning, from: 0, through: 300)
        XCTAssertEqual(text(root, "alerts.memoryPressure.last"), "Last alert: 10:41, sent")
    }

    func testTheCardIsFirstInTheRightColumn() throws {
        let view = AlertsView()
        let memory = try XCTUnwrap(find(view, "alerts.card.memoryPressure"))
        let charger = try XCTUnwrap(find(view, "alerts.card.chargerDisconnected"))
        let column = try XCTUnwrap(charger.superview as? NSStackView)
        XCTAssertTrue(memory.superview === column, "The right column")
        let order = column.arrangedSubviews.map { $0.accessibilityIdentifier() }
        XCTAssertEqual(order.first, "alerts.card.memoryPressure", "First, before Charger Disconnected")
    }

    func testTheSwitchAsksForTheMemoryRule() throws {
        let view = AlertsView()
        var requests: [AlertsPageRequest] = []
        view.onRequest = { requests.append($0) }
        view.render(AlertsPageState(settings: AlertSettings(), permission: .authorized, mutedUntil: nil, records: [:],
                                    readOnly: false, unit: "celsius"))
        let toggle = try XCTUnwrap(find(view, "alerts.memoryPressure.enabled") as? NSSwitch)
        XCTAssertTrue(toggle.isEnabled)
        toggle.state = .on
        fire(toggle)
        XCTAssertEqual(requests, [.enabled(.memoryPressure, true)])
        var on = AlertSettings(); on.memoryPressure.enabled = true
        view.render(AlertsPageState(settings: on, permission: .authorized, mutedUntil: nil, records: [:], readOnly: false, unit: "celsius"))
        XCTAssertEqual(toggle.state, .on, "The switch shows the saved rule")
        view.render(AlertsPageState(settings: on, permission: .authorized, mutedUntil: nil, records: [:], readOnly: true, unit: "celsius"))
        XCTAssertFalse(toggle.isEnabled, "Read-only settings can't be changed")
    }

    /// Every control the window's Tab reaches, starting at the sidebar.
    private func tabOrder(_ root: NSView?) -> [String] {
        guard let start = all(root).first(where: { $0 is SidebarNavButton }) else { XCTFail("No sidebar"); return [] }
        var ids: [String] = []
        var next = start.nextKeyView, steps = 0
        while let view = next, view !== start, steps < 2_000 {
            ids.append(view.accessibilityIdentifier()); next = view.nextKeyView; steps += 1
        }
        return ids
    }

    // MARK: - The Alerts page in the window

    private final class Window {
        let notifications = FakeNotifications()
        let storage = Storage()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        var alerts: AlertsController!
        var window: MainWindowController!
        var root: NSView?
        init() {
            notifications.current = .notDetermined
            storage.data = try! JSONEncoder().encode(AlertSettings.withoutChargerGlow)
            alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
                                      clock: { 0 }, now: { Date(timeIntervalSince1970: 1_000_000) },
                                      processes: BusyAppAlertsTests.Sampler(), every: { _, _ in {} })
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                confirm: { _, _ in false })
            alerts.start()
            window.bindAlerts(alerts)
            window.open()
        }
        func cleanup() { window.shutdown(); alerts.shutdown(); runtime.shutdown() }
    }

    func testTabReachesTheMemorySwitchOnTheAlertsPage() {
        let w = Window(); defer { w.cleanup() }
        w.window.select(.alerts)
        let order = tabOrder(w.root)
        XCTAssertTrue(order.contains("alerts.heat.enabled"), "setup: the full page")
        XCTAssertTrue(order.contains("alerts.memoryPressure.enabled"), "Tab reaches the Memory Pressure switch")
    }

    func testLeavingTheAlertsPageLetsGoOfTheAlerts() {
        let w = Window(); defer { w.cleanup() }
        w.window.select(.settings)
        let baseline = w.alerts.observerCount
        w.window.select(.alerts)
        XCTAssertEqual(w.alerts.observerCount, baseline + 1, "The shown page follows the alerts")
        for _ in 0..<3 { w.window.select(.settings); w.window.select(.alerts) }
        w.window.select(.settings)
        XCTAssertEqual(w.alerts.observerCount, baseline, "Each visit lets go when the page is left")
    }
}

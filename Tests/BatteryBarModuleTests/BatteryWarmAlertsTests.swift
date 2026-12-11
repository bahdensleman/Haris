import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #379: the Battery Warm While Charging alert in the app. Synthetic
/// sensor and battery readings through the shared runtime, fake notifications
/// and a fake process sampler; nothing reads the Mac's sensors or battery or
/// posts a notification.
final class BatteryWarmAlertsTests: XCTestCase {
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
        let sampler = BusyAppAlertsTests.Sampler()
        var alerts: AlertsController!
        init(permission: NotificationPermission = .authorized) {
            storage.data = try! JSONEncoder().encode(AlertSettings.withoutChargerGlow)
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            runtime.configure(intervals: PreferencesSchema().intervals)
            notifications.current = permission
            alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
                                      clock: { self.now }, now: { self.date }, temperatureUnit: { self.unit },
                                      processes: sampler, every: { _, _ in {} })
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        var readSources: Set<SourceID> { Set(sources.filter { !$0.requests.isEmpty }.map(\.source)) }
        /// Finish every pending read of `id` with `detail`; nil is an unavailable reading.
        /// `captured` is when the reader took it, now unless given.
        func complete(_ id: SourceID, _ detail: ModuleDetail?, captured: Double? = nil) {
            let fake = source(id), captured = captured ?? now
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: captured, displayTime: wall)!
                }
                let details = request.details.map { kind in
                    DetailSample(kind: kind, state: detail.map { .available($0) } ?? .unavailable(.unsupported),
                                 capturedAt: captured, displayTime: wall, completeness: .complete)!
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
        /// At `time`: the battery read finishes first (when one is due, every 30 s), then the sensors read (every 5 s).
        func step(_ sensors: ModuleDetail?, _ charge: ModuleDetail?, at time: Double) {
            now = time
            runtime.pulse()
            complete(.batteryCharge, charge)
            complete(.sensors, sensors)
        }
        func steps(_ sensors: ModuleDetail?, _ charge: ModuleDetail?, from start: Double, through end: Double) {
            for t in stride(from: start, through: end, by: 5) { step(sensors, charge, at: t) }
        }
        /// Only the battery read finishes.
        func batteryOnly(_ charge: ModuleDetail?, at time: Double) {
            now = time
            runtime.pulse()
            complete(.batteryCharge, charge)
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

    static func sensors(battery: Double?, cpu: Double? = 50, hid: HIDCapability = .available) -> ModuleDetail {
        .sensors(SensorsDetail(hidCapability: hid, cpuMaximum: cpu.flatMap(FiniteNumber.init), cpuAverage: nil,
                               ssd: nil, battery: battery.flatMap(FiniteNumber.init), fans: [])!)
    }
    static func charge(charging: Bool?, source: PowerSourceState? = .adapter, presence: BatteryPresence = .present) -> ModuleDetail {
        .batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: presence == .absent ? nil : FiniteNumber(80),
                                           charging: charging, powerSource: source)!)
    }
    private static let hot = sensors(battery: 45), cool = sensors(battery: 31)
    private static let charging = charge(charging: true)
    private static let warmID = "batterybar.alert.batteryWarm"
    private static let body = "The battery is at 45 °C while it charges. Letting your Mac cool down can help, for example by closing heavy apps."

    // MARK: - What it reads

    func testTurningItOnReadsTheSensorsAndTheBattery() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.alerts.reading, [], "Off by default: nothing is read")
        try f.enable { $0.batteryWarm.enabled = true }
        XCTAssertEqual(f.alerts.reading, [.sensors, .battery], "The battery's temperature and whether it charges")
        XCTAssertEqual(f.readSources, [.sensors, .batteryCharge], "Never the battery health report")
        try f.enable { $0.batteryWarm.enabled = false }
        XCTAssertEqual(f.alerts.reading, [], "Off: the reads stop")
    }

    func testItSharesTheReadsOfTheHeatAndBatteryRules() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true; $0.lowBattery.enabled = true; $0.batteryWarm.enabled = true }
        XCTAssertEqual(f.alerts.reading, [.sensors, .battery])
        try f.enable { $0.heat.enabled = false; $0.lowBattery.enabled = false }
        XCTAssertEqual(f.alerts.reading, [.sensors, .battery], "Still read for the warm rule alone")
        try f.enable { $0.batteryWarm.enabled = false; $0.heat.enabled = true }
        XCTAssertEqual(f.alerts.reading, [.sensors], "Heat alone needs only the sensors")
    }

    // MARK: - The join: a warm battery while it actually charges

    func testAWarmBatteryWhileChargingPostsAfterTwoMinutes() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.steps(Self.hot, Self.charging, from: 0, through: 115)
        XCTAssertEqual(f.notifications.posts.count, 0, "Under two minutes")
        f.step(Self.hot, Self.charging, at: 120)
        XCTAssertEqual(f.identifiers, [Self.warmID])
        let post = try XCTUnwrap(f.notifications.posts.first)
        XCTAssertEqual(post.title, "Battery warm while charging")
        XCTAssertEqual(post.body, Self.body)
        XCTAssertEqual(f.alerts.last(.batteryWarm)?.outcome, .sent)
        XCTAssertNil(f.alerts.last(.heat), "Not the CPU heat rule")
    }

    func testPluggedInButNotChargingNeverCounts() throws {
        let cases: [(String, ModuleDetail)] = [
            ("on the charger, not charging", Self.charge(charging: false, source: .adapter)),
            ("charging unknown", Self.charge(charging: nil, source: .adapter)),
            ("on battery", Self.charge(charging: false, source: .battery)),
        ]
        for (name, charge) in cases {
            let f = Fixture(); defer { f.cleanup() }
            f.alerts.start()
            try f.enable { $0.batteryWarm.enabled = true }
            f.steps(Self.hot, charge, from: 0, through: 295)
            XCTAssertEqual(f.notifications.posts.count, 0, "\(name): only charging counts")
            f.steps(Self.hot, Self.charging, from: 300, through: 415)
            XCTAssertEqual(f.notifications.posts.count, 0, "\(name): the wait started when charging did, at 300")
            f.step(Self.hot, Self.charging, at: 420)
            XCTAssertEqual(f.identifiers, [Self.warmID], name)
        }
    }

    func testAHotCPUWithACoolBatteryNeverCounts() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.steps(Self.sensors(battery: 31, cpu: 99), Self.charging, from: 0, through: 595)
        XCTAssertEqual(f.notifications.posts.count, 0, "The rule reads the battery's temperature, not the CPU's")
        f.steps(Self.sensors(battery: 45, cpu: 40), Self.charging, from: 600, through: 715)
        XCTAssertEqual(f.notifications.posts.count, 0)
        f.step(Self.sensors(battery: 45, cpu: 40), Self.charging, at: 720)
        XCTAssertEqual(f.identifiers, [Self.warmID], "A warm battery with a cool CPU counts")
    }

    func testAChargingValueOlderThanTwoBatteryIntervalsIsIgnored() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        let notCharging = Self.charge(charging: false)
        f.steps(Self.hot, notCharging, from: 0, through: 85)
        // The battery read at 90 brings a value the reader took at 35. The battery is
        // read every 30 s, so it counts only until 95 (60 s after it was taken).
        f.now = 90
        f.runtime.pulse()
        f.complete(.batteryCharge, Self.charging, captured: 35)
        f.complete(.sensors, Self.hot)
        f.steps(Self.hot, notCharging, from: 95, through: 115)
        f.steps(Self.hot, Self.charging, from: 120, through: 235)
        XCTAssertEqual(f.notifications.posts.count, 0, "Not at 210: from 100 the value taken at 35 was too old to count")
        f.step(Self.hot, Self.charging, at: 240)
        XCTAssertEqual(f.identifiers, [Self.warmID], "The wait started again with the fresh value at 120")
    }

    func testMissingSensorsOrBatteryReadingsRestartTheWait() throws {
        let cases: [(String, ModuleDetail?, ModuleDetail?)] = [
            ("sensors unreadable", nil, Self.charging),
            ("no battery temperature", Self.sensors(battery: nil, cpu: 99), Self.charging),
            ("no battery", Self.hot, Self.charge(charging: true, presence: .absent)),
            ("battery unreadable", Self.hot, nil),
        ]
        for (name, sensors, charge) in cases {
            let f = Fixture(); defer { f.cleanup() }
            f.alerts.start()
            try f.enable { $0.batteryWarm.enabled = true }
            f.steps(Self.hot, Self.charging, from: 0, through: 85)
            f.steps(sensors, charge, from: 90, through: 115)
            f.steps(Self.hot, Self.charging, from: 120, through: 235)
            XCTAssertEqual(f.notifications.posts.count, 0, "\(name): no alert at 120; the wait started again at 120")
            f.step(Self.hot, Self.charging, at: 240)
            XCTAssertEqual(f.identifiers, [Self.warmID], name)
        }
    }

    func testWithoutABatteryOrItsTemperatureNothingIsEverPosted() throws {
        let cases: [(String, ModuleDetail?, ModuleDetail?)] = [
            ("no battery temperature", Self.sensors(battery: nil, cpu: 99), Self.charging),
            ("no battery", Self.sensors(battery: nil, cpu: 99), Self.charge(charging: nil, source: .adapter, presence: .absent)),
            ("nothing readable", nil, nil),
        ]
        for (name, sensors, charge) in cases {
            let f = Fixture(); defer { f.cleanup() }
            f.alerts.start()
            try f.enable { $0.batteryWarm.enabled = true; $0.heat.enabled = true }
            f.steps(sensors, charge, from: 0, through: 600)
            XCTAssertEqual(f.identifiers.filter { $0 == Self.warmID }, [], name)
            XCTAssertNil(f.alerts.last(.batteryWarm), name)
        }
    }

    /// The charging value kept from before cannot carry an old wait past these.
    func testWakeOrTurningTheRuleOffForgetsTheChargingValue() throws {
        for action in ["wake", "rule off"] {
            let f = Fixture(); defer { f.cleanup() }
            f.alerts.start()
            // Heat and Low Battery keep both reads going while the warm rule is off; neither fires here.
            try f.enable { $0.batteryWarm.enabled = true; $0.heat.enabled = true; $0.lowBattery.enabled = true }
            f.steps(Self.hot, Self.charging, from: 0, through: 100)
            f.now = 101
            switch action {
            case "wake":
                // The alerts' own wake only: the runtime's wake would read the battery again at once.
                f.alerts.wake()
            default:
                try f.enable { $0.batteryWarm.enabled = false }
                try f.enable { $0.batteryWarm.enabled = true }
            }
            // Until the next battery read at 120, the value kept from 90 must not count.
            f.steps(Self.hot, Self.charging, from: 105, through: 235)
            XCTAssertEqual(f.notifications.posts.count, 0, "\(action): the wait started at 120, with a fresh charging value")
            f.step(Self.hot, Self.charging, at: 240)
            XCTAssertEqual(f.identifiers, [Self.warmID], action)
        }
    }

    // MARK: - The notification text

    func testTheNotificationTextInCelsiusAndFahrenheit() throws {
        let cases: [(String, String)] = [
            ("celsius", "The battery is at 42.5 °C while it charges. Letting your Mac cool down can help, for example by closing heavy apps."),
            ("fahrenheit", "The battery is at 108.5 °F while it charges. Letting your Mac cool down can help, for example by closing heavy apps."),
        ]
        for (unit, body) in cases {
            let f = Fixture(); defer { f.cleanup() }
            f.unit = unit
            f.alerts.start()
            f.alerts.deliver(AlertEvent(id: 77, kind: .batteryWarm, value: 42.5, rule: AlertSettings().batteryWarm))
            let post = try XCTUnwrap(f.notifications.posts.first, unit)
            XCTAssertEqual(post.identifier, Self.warmID)
            XCTAssertEqual(post.title, "Battery warm while charging")
            XCTAssertEqual(post.body, body, unit)
            let words = (post.title + " " + post.body).lowercased()
            for claim in ["damage", "lifetime", "lifespan", "health", "fail", "wear", "degrad", "danger", "unsafe"] {
                XCTAssertFalse(words.contains(claim), "\(unit): no diagnosis (\(claim))")
            }
        }
    }

    // MARK: - Whether this Mac reports a battery temperature

    func testItLearnsWhetherThisMacReportsABatteryTemperature() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable, "Not known before any reading")
        try f.enable { $0.batteryWarm.enabled = true }
        f.step(Self.sensors(battery: nil, cpu: 50), Self.charging, at: 0)
        XCTAssertTrue(f.alerts.batteryTemperatureUnavailable, "A sensors reading without a battery temperature")
        f.step(Self.cool, Self.charging, at: 5)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable, "A battery temperature")
        f.read(.sensors, nil, at: 10)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable, "A failed read says nothing about this Mac")
        f.batteryOnly(Self.charge(charging: nil, source: .adapter, presence: .absent), at: 30)
        XCTAssertTrue(f.alerts.batteryTemperatureUnavailable, "A Mac without a battery")
    }

    // MARK: - Review r1 P2: only a real absence says "unavailable"

    func testAFailedSensorReaderNeverSaysTheBatteryTemperatureIsMissing() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.step(Self.sensors(battery: nil, cpu: nil, hid: .unavailable), Self.charging, at: 0)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable, "The HID reader failed: nothing is known about the battery sensor")
        f.read(.sensors, Self.sensors(battery: nil, cpu: nil, hid: .unavailable), at: 5)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable)
    }

    func testOneMissedBatteryReadingAfterASeenOneDoesNotFlipIt() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.step(Self.cool, Self.charging, at: 0)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable)
        f.read(.sensors, Self.sensors(battery: nil, cpu: 50), at: 5)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable, "This Mac has shown a battery temperature; one miss (say after waking) is not an absence")
        f.read(.sensors, Self.sensors(battery: nil, cpu: 50), at: 10)
        XCTAssertFalse(f.alerts.batteryTemperatureUnavailable)
    }

    func testNoBatterySensorFromTheStartOrNoBatterySaysUnavailable() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.read(.sensors, Self.sensors(battery: nil, cpu: 50), at: 0)
        XCTAssertTrue(f.alerts.batteryTemperatureUnavailable, "The HID reader works and reports no battery sensor")

        let g = Fixture(); defer { g.cleanup() }
        g.alerts.start()
        try g.enable { $0.batteryWarm.enabled = true }
        g.step(Self.cool, Self.charging, at: 0)
        XCTAssertFalse(g.alerts.batteryTemperatureUnavailable)
        g.batteryOnly(Self.charge(charging: nil, source: .adapter, presence: .absent), at: 30)
        XCTAssertTrue(g.alerts.batteryTemperatureUnavailable, "A Mac without a battery, even after a temperature was seen")
    }

    // MARK: - Review r1 P3: availability is learned from the other rules' reads

    func testAvailabilityIsLearnedWhileTheWarmRuleIsOff() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        let page = AlertsPageController(alerts: { f.alerts }, unit: { "celsius" }, formatTime: { _ in "10:41" },
                                        openSettings: {}, startTicker: { _, _ in {} })
        page.attach()
        defer { page.detach() }
        try f.enable { $0.heat.enabled = true }
        XCTAssertEqual(f.alerts.reading, [.sensors], "setup: only the heat rule reads")
        f.read(.sensors, Self.sensors(battery: nil, cpu: 50), at: 0)
        XCTAssertTrue(f.alerts.batteryTemperatureUnavailable, "Learned from the heat rule's sensors reading")
        XCTAssertEqual(text(page.view, "alerts.batteryWarm.unavailable"), Self.unavailableText)
        let toggle = try XCTUnwrap(find(page.view, "alerts.batteryWarm.enabled") as? NSSwitch)
        XCTAssertFalse(toggle.isEnabled, "Off and can't run: disabled before it is ever turned on")

        let g = Fixture(); defer { g.cleanup() }
        g.alerts.start()
        try g.enable { $0.lowBattery.enabled = true }
        XCTAssertEqual(g.alerts.reading, [.battery], "setup: only the Low Battery rule reads")
        g.batteryOnly(Self.charge(charging: nil, source: .adapter, presence: .absent), at: 0)
        XCTAssertTrue(g.alerts.batteryTemperatureUnavailable, "Learned from the Low Battery rule's charge reading")
    }

    // MARK: - Review r1 P3: the kept charging state follows capture order and wake

    func testAChargeReadingTakenBeforeWakeDoesNotResumeAWait() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.steps(Self.hot, Self.charging, from: 0, through: 85)
        f.now = 90
        f.runtime.pulse()
        f.complete(.sensors, Self.hot)
        // The battery read started at 90 finishes after waking at 92, with a value taken at 90.
        f.now = 92
        f.alerts.wake()
        f.now = 93
        f.complete(.batteryCharge, Self.charging, captured: 90)
        f.steps(Self.hot, Self.charging, from: 95, through: 235)
        XCTAssertEqual(f.notifications.posts.count, 0, "Not at 215: the value taken before waking does not count; the wait started at 120")
        f.step(Self.hot, Self.charging, at: 240)
        XCTAssertEqual(f.identifiers, [Self.warmID])
    }

    func testAnOlderChargeCaptureArrivingLaterDoesNotReplaceANewerOne() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.batteryWarm.enabled = true }
        f.steps(Self.hot, Self.charging, from: 0, through: 100)
        // Within one generation the runtime itself drops an older capture. A new
        // generation (the runtime's own wake) lets one through: the read it starts
        // brings a value taken at 85, older than the one kept from 90.
        f.now = 101
        f.runtime.wake(epoch: 1)
        f.now = 105
        f.runtime.pulse()
        f.complete(.batteryCharge, Self.charge(charging: false), captured: 85)
        f.complete(.sensors, Self.hot)
        f.steps(Self.hot, Self.charging, from: 110, through: 120)
        XCTAssertEqual(f.identifiers, [Self.warmID], "Still charging as of 90: the older value is ignored and the wait completes at 120")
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
    private static func state(_ settings: AlertSettings = AlertSettings(), unit: String = "celsius", unavailable: Bool = false,
                              readOnly: Bool = false) -> AlertsPageState {
        AlertsPageState(settings: settings, permission: .authorized, mutedUntil: nil, records: [:], readOnly: readOnly, unit: unit,
                        batteryTemperatureUnavailable: unavailable)
    }
    private static let unavailableText = "This Mac doesn't report a battery temperature, so this alert can't run."

    func testTheCardExplainsItselfWithoutControlsForItsValues() throws {
        let view = AlertsView()
        view.formatTime = { _ in "10:41" }
        view.render(Self.state())
        XCTAssertNotNil(find(view, "alerts.card.batteryWarm"))
        XCTAssertEqual(text(view, "alerts.batteryWarm.title"), "Battery Warm While Charging")
        XCTAssertNil(find(view, "alerts.batteryWarm.free"), "No badge")
        let toggle = try XCTUnwrap(find(view, "alerts.batteryWarm.enabled") as? NSSwitch)
        XCTAssertEqual(toggle.state, .off, "Off by default")
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertEqual(text(view, "alerts.batteryWarm.detail"), "When the battery stays above 40 °C for 2 minutes while it charges.")
        XCTAssertEqual(text(view, "alerts.batteryWarm.reset"), "Ready again below 38 °C. A reminder, not a sign of damage.")
        XCTAssertEqual(text(view, "alerts.batteryWarm.last"), "Last alert: none yet")
        XCTAssertNil(find(view, "alerts.batteryWarm.threshold"), "No limit to choose")
        XCTAssertNil(find(view, "alerts.batteryWarm.dwell"), "No wait to choose")
        XCTAssertNil(find(view, "alerts.batteryWarm.unavailable"), "Not said while the battery temperature isn't known to be missing")

        var records: [AlertKind: AlertRecord] = [:]
        records[.batteryWarm] = AlertRecord(at: Date(timeIntervalSince1970: 1_000_000), outcome: .sent, value: 42)
        view.render(AlertsPageState(settings: AlertSettings(), permission: .authorized, mutedUntil: nil, records: records,
                                    readOnly: false, unit: "celsius"))
        XCTAssertEqual(text(view, "alerts.batteryWarm.last"), "Last alert: 10:41, sent")
    }

    func testTheTextsFollowTheTemperatureUnit() {
        let view = AlertsView()
        view.render(Self.state(unit: "fahrenheit"))
        XCTAssertEqual(text(view, "alerts.batteryWarm.detail"), "When the battery stays above 104 °F for 2 minutes while it charges.")
        XCTAssertEqual(text(view, "alerts.batteryWarm.reset"), "Ready again below 100.4 °F. A reminder, not a sign of damage.")
        view.render(Self.state(unit: "celsius"))
        XCTAssertEqual(text(view, "alerts.batteryWarm.detail"), "When the battery stays above 40 °C for 2 minutes while it charges.")
        XCTAssertEqual(text(view, "alerts.batteryWarm.reset"), "Ready again below 38 °C. A reminder, not a sign of damage.")
    }

    func testTheCardIsInTheLeftColumnAfterLowBattery() throws {
        let view = AlertsView()
        let warm = try XCTUnwrap(find(view, "alerts.card.batteryWarm"))
        let heat = try XCTUnwrap(find(view, "alerts.card.heat"))
        let column = try XCTUnwrap(heat.superview as? NSStackView)
        XCTAssertTrue(warm.superview === column, "The left column")
        XCTAssertEqual(column.arrangedSubviews.map { $0.accessibilityIdentifier() },
                       ["alerts.card.heat", "alerts.card.diskSpace", "alerts.card.lowBattery", "alerts.card.batteryWarm",
                        "alerts.card.driveHealth"])
    }

    func testWhenThisMacHasNoBatteryTemperatureTheCardSaysSo() throws {
        let view = AlertsView()
        view.render(Self.state(unavailable: true))
        XCTAssertEqual(text(view, "alerts.batteryWarm.unavailable"), Self.unavailableText)
        let toggle = try XCTUnwrap(find(view, "alerts.batteryWarm.enabled") as? NSSwitch)
        XCTAssertFalse(toggle.isEnabled, "Off and can't run: it can't be turned on")
        XCTAssertTrue(try XCTUnwrap(find(view, "alerts.heat.enabled") as? NSSwitch).isEnabled, "Other rules are unaffected")

        var on = AlertSettings(); on.batteryWarm.enabled = true
        view.render(Self.state(on, unavailable: true))
        XCTAssertEqual(text(view, "alerts.batteryWarm.unavailable"), Self.unavailableText)
        XCTAssertTrue(toggle.isEnabled, "On: it can still be turned off")
        XCTAssertEqual(toggle.state, .on)

        view.render(Self.state(on, unavailable: true, readOnly: true))
        XCTAssertFalse(toggle.isEnabled, "Read-only settings still can't be changed")

        view.render(Self.state(unavailable: false))
        XCTAssertNil(find(view, "alerts.batteryWarm.unavailable"), "A battery temperature was seen")
        XCTAssertTrue(toggle.isEnabled)
    }

    func testTheSwitchAsksForTheWarmRule() throws {
        let view = AlertsView()
        var requests: [AlertsPageRequest] = []
        view.onRequest = { requests.append($0) }
        view.render(Self.state())
        let toggle = try XCTUnwrap(find(view, "alerts.batteryWarm.enabled") as? NSSwitch)
        toggle.state = .on
        fire(toggle)
        XCTAssertEqual(requests, [.enabled(.batteryWarm, true)])
        var on = AlertSettings(); on.batteryWarm.enabled = true
        view.render(Self.state(on))
        XCTAssertEqual(toggle.state, .on, "The switch shows the saved rule")
        toggle.state = .off
        fire(toggle)
        XCTAssertEqual(requests, [.enabled(.batteryWarm, true), .enabled(.batteryWarm, false)])
    }

    func testThePageTurnsTheRuleOnAndShowsWhatItLearns() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        let page = AlertsPageController(alerts: { f.alerts }, unit: { "celsius" }, formatTime: { _ in "10:41" },
                                        openSettings: {}, startTicker: { _, _ in {} })
        page.attach()
        defer { page.detach() }
        let root = page.view
        flip(root, "alerts.batteryWarm.enabled")
        XCTAssertTrue(f.alerts.settings.batteryWarm.enabled, "The switch turns on the real rule")
        XCTAssertEqual(f.alerts.reading, [.sensors, .battery])
        XCTAssertNil(find(root, "alerts.batteryWarm.unavailable"))

        f.steps(Self.hot, Self.charging, from: 0, through: 120)
        XCTAssertEqual(text(root, "alerts.batteryWarm.last"), "Last alert: 10:41, sent")

        // Review r1 P2: a battery temperature was seen, so only a missing battery says this Mac can't run it.
        f.step(Self.sensors(battery: nil, cpu: 50), Self.charge(charging: nil, presence: .absent), at: 150)
        XCTAssertEqual(text(root, "alerts.batteryWarm.unavailable"), Self.unavailableText, "Shown as soon as it is learned")
        let toggle = try XCTUnwrap(find(root, "alerts.batteryWarm.enabled") as? NSSwitch)
        XCTAssertTrue(toggle.isEnabled, "On: it can be turned off")
        flip(root, "alerts.batteryWarm.enabled")
        XCTAssertFalse(f.alerts.settings.batteryWarm.enabled)
        XCTAssertFalse(toggle.isEnabled, "Off and can't run on this Mac")
        XCTAssertEqual(text(root, "alerts.batteryWarm.unavailable"), Self.unavailableText)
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

    private final class Window {
        let notifications = FakeNotifications()
        let storage = Storage()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        var alerts: AlertsController!
        var window: MainWindowController!
        var root: NSView?
        init() {
            notifications.current = .notDetermined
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

    func testTabReachesTheWarmSwitchRightAfterLowBattery() throws {
        let w = Window(); defer { w.cleanup() }
        w.window.select(.alerts)
        let order = tabOrder(w.root)
        let low = try XCTUnwrap(order.firstIndex(of: "alerts.lowBattery.dwell"), "setup: the full page")
        let warm = try XCTUnwrap(order.firstIndex(of: "alerts.batteryWarm.enabled"), "Tab reaches the warm switch")
        XCTAssertEqual(warm, low + 1, "In card order, right after Low Battery")
    }

    func testTheSwitchHasAVoiceOverName() throws {
        let view = AlertsView()
        let toggle = try XCTUnwrap(find(view, "alerts.batteryWarm.enabled") as? NSSwitch)
        XCTAssertEqual(toggle.accessibilityLabel(), "Battery Warm While Charging alert")
    }
}

import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// US3 Battery page, fed by the shared runtime with synthetic battery, health and
/// sensor readings. Nothing here reads the owner's battery.
final class BatteryPageTests: XCTestCase {
    private final class Fixture {
        var now: Double = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        var app: AppDelegate!
        var page: BatteryPageController!
        var window: MainWindowController?
        var root: NSView?
        var tickers: [(seconds: Double, tick: () -> Void)] = []
        var tickerCancels = 0
        var settingsOpened = 0
        init(withWindow: Bool = false) {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            if withWindow {
                window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { self.root = $0 },
                    showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { self.now }, deliverOnMain: { $0() })
            }
            app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], mainWindow: window)
            XCTAssertNoThrow(try app.startMonitoring())
            if !withWindow {
                page = BatteryPageController(runtime: runtime, commands: { [weak self] in self?.app.topbarCommands }, formatTime: { _ in "10:41" },
                    startTicker: { [weak self] seconds, tick in
                        self?.tickers.append((seconds, tick))
                        return { self?.tickerCancels += 1 }
                    }, openBatterySettings: { [weak self] in self?.settingsOpened += 1 })
            }
        }
        var pageView: NSView { root ?? page.view }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        /// Finish every pending read of `id` with `detail` (nil = unavailable), then deliver.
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
        /// One full round of battery, health and sensor readings.
        func deliver(charge: ModuleDetail?, health: ModuleDetail? = BatteryPageTests.health(), sensors: ModuleDetail? = BatteryPageTests.sensors()) {
            runtime.pulse()
            complete(.batteryCharge, charge); complete(.batteryHealth, health); complete(.sensors, sensors)
        }
        func cleanup() {
            page?.detach(); window?.shutdown()
            (app.topbarCommands as? TopbarController)?.shutdown()
            runtime.shutdown()
        }
    }

    static func charge(_ source: PowerSourceState?, charging: Bool?, percent: Double? = 80, time: BatteryTimeEstimate? = nil,
                       watts: UInt32? = nil, live: Double? = nil, presence: BatteryPresence = .present) -> ModuleDetail {
        .batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: percent.flatMap(FiniteNumber.init), charging: charging,
            powerSource: source, timeRemaining: time, adapterWatts: watts, livePowerWatts: live.flatMap(FiniteNumber.init))!)
    }
    static func health() -> ModuleDetail {
        .batteryHealth(BatteryHealthDetail(presence: .present, cycles: 123, rawCondition: "Good", rawMaximumCapacity: "92%", capacitySource: .macOS)!)
    }
    static func sensors(battery: Double? = 31.5) -> ModuleDetail {
        .sensors(SensorsDetail(hidCapability: .available, cpuMaximum: nil, cpuAverage: nil, ssd: nil,
                               battery: battery.flatMap(FiniteNumber.init), fans: [])!)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func label(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSTextField? {
        let found = descendants(f.pageView).first { $0.accessibilityIdentifier() == id } as? NSTextField
        if found == nil { XCTFail("Missing label \(id)", file: file, line: line) }
        return found
    }
    private func text(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        label(f, id, file: file, line: line)?.stringValue ?? ""
    }
    private func visible(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard let found = label(f, id, file: file, line: line) else { return false }
        return !found.isHiddenOrHasHiddenAncestor
    }
    private static let valueIDs = ["battery.charge.percent", "battery.charge.state", "battery.charge.mah", "battery.time.value",
                                   "battery.health.capacity", "battery.health.cycles", "battery.health.condition",
                                   "battery.health.full", "battery.health.design", "battery.health.temperature",
                                   "battery.power.source", "battery.power.charger", "battery.power.live",
                                   "battery.power.system", "battery.power.voltage", "battery.power.current"]

    // MARK: - Criteria 1 and 2: details, charger and live power kept separate

    func testChargingShowsChargeHealthChargerAndLivePowerSeparately() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.adapter, charging: true, time: BatteryTimeEstimate(direction: .untilFull, minutes: 45), watts: 96, live: 25))
        XCTAssertEqual(text(f, "battery.charge.percent"), "80%")
        XCTAssertEqual(text(f, "battery.charge.state"), "Charging")
        XCTAssertEqual(text(f, "battery.health.capacity"), "92%")
        XCTAssertEqual(text(f, "battery.health.cycles"), "123")
        XCTAssertEqual(text(f, "battery.health.condition"), "Normal")
        XCTAssertEqual(text(f, "battery.health.temperature"), "32 °C")
        XCTAssertEqual(text(f, "battery.power.source"), "Charger connected")
        XCTAssertEqual(text(f, "battery.power.charger"), "96 W", "The charger's rating")
        XCTAssertEqual(text(f, "battery.power.live"), "25.0 W into the battery", "Measured power, separate from the rating")
        XCTAssertTrue(text(f, "battery.updated").contains("10:41"))
    }

    func testOnBatteryShowsDrawAndNoCharger() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.battery, charging: false, percent: 64, time: BatteryTimeEstimate(direction: .untilEmpty, minutes: 185), live: -18))
        XCTAssertEqual(text(f, "battery.charge.state"), "On battery")
        XCTAssertEqual(text(f, "battery.power.source"), "Battery")
        XCTAssertEqual(text(f, "battery.power.charger"), "Not connected")
        XCTAssertEqual(text(f, "battery.power.live"), "18.0 W from the battery")
    }

    func testMissingFieldsSayNotAvailableAndAreNeverGuessed() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(nil, charging: nil, percent: nil), health: nil, sensors: Self.sensors(battery: nil))
        for id in ["battery.charge.percent", "battery.health.capacity", "battery.health.cycles", "battery.health.condition",
                   "battery.health.temperature", "battery.power.source", "battery.power.charger", "battery.power.live"] {
            XCTAssertEqual(text(f, id), "Not available", id)
        }
        XCTAssertFalse(text(f, "battery.time.value").contains(where: \.isNumber), "No invented estimate")

        f.now = 40
        print("DBG before", f.source(.batteryCharge).requests.count, f.source(.batteryCharge).finished)
        f.runtime.pulse()
        print("DBG after pulse", f.source(.batteryCharge).requests.count, f.source(.batteryCharge).startTimes)
        f.deliver(charge: Self.charge(.adapter, charging: false, percent: 100, watts: nil, live: 0))
        XCTAssertEqual(text(f, "battery.charge.state"), "Plugged in, not charging")
        XCTAssertEqual(text(f, "battery.power.charger"), "Not available", "Charger connected but its rating is unknown")
        XCTAssertEqual(text(f, "battery.power.live"), "0.0 W")
    }

    // MARK: - Criterion 3: only macOS estimates, labeled

    func testTimeIsAnEstimateFromMacOSAndCalculatingShowsNoNumber() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.battery, charging: false, time: BatteryTimeEstimate(direction: .untilEmpty, minutes: 185)))
        XCTAssertEqual(text(f, "battery.time.value"), "3 h 05 min until empty")
        let note = text(f, "battery.time.note")
        XCTAssertTrue(note.contains("Estimate") && note.contains("macOS") && note.contains("10:41"), note)

        f.now = 40
        print("DBG before", f.source(.batteryCharge).requests.count, f.source(.batteryCharge).finished)
        f.runtime.pulse()
        print("DBG after pulse", f.source(.batteryCharge).requests.count, f.source(.batteryCharge).startTimes)
        f.deliver(charge: Self.charge(.adapter, charging: true, time: BatteryTimeEstimate(direction: .untilFull, minutes: 45)))
        XCTAssertEqual(text(f, "battery.time.value"), "45 min until full")

        f.now = 80
        f.deliver(charge: Self.charge(.battery, charging: false, time: BatteryTimeEstimate(direction: .untilEmpty, minutes: nil)))
        XCTAssertEqual(text(f, "battery.time.value"), "Calculating…")
        XCTAssertFalse(text(f, "battery.time.value").contains(where: \.isNumber))
    }

    // MARK: - Criterion 4: no battery

    func testNoBatteryShowsAMessageAndNoValues() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(nil, charging: nil, percent: nil, presence: .absent), health: nil)
        XCTAssertTrue(visible(f, "battery.none"))
        XCTAssertTrue(text(f, "battery.none").contains("no battery"), text(f, "battery.none"))
        for id in Self.valueIDs { XCTAssertFalse(visible(f, id), "\(id) is hidden without a battery") }

        f.now = 40
        print("DBG before", f.source(.batteryCharge).requests.count, f.source(.batteryCharge).finished)
        f.runtime.pulse()
        print("DBG after pulse", f.source(.batteryCharge).requests.count, f.source(.batteryCharge).startTimes)
        f.deliver(charge: Self.charge(.battery, charging: false))
        XCTAssertFalse(visible(f, "battery.none"), "A battery reading brings the details back")
        XCTAssertTrue(visible(f, "battery.charge.percent"))
    }

    // MARK: - Criterion 5: shared readings, live while shown

    func testPageUsesTheSharedReadingsUpdatesWhileShownAndStopsWhenLeft() {
        let f = Fixture(); defer { f.cleanup() }
        let menu = ModuleController(module: BatteryModule(driver: f.runtime), runtime: f.runtime, ui: ModuleUIRecorder().hooks)
        defer { menu.shutdown() }
        menu.start()
        f.runtime.pulse()
        f.complete(.batteryCharge, Self.charge(.adapter, charging: true, watts: 96, live: 25)); f.complete(.batteryHealth, Self.health())
        let reads = f.source(.batteryCharge).requests.count
        XCTAssertEqual(reads, 1)

        f.page.attach()
        XCTAssertEqual(text(f, "battery.charge.percent"), "80%", "Opening the page shows the menu's current reading at once")
        f.runtime.pulse()
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(text(f, "battery.health.temperature"), "32 °C")
        XCTAssertEqual(f.source(.batteryCharge).requests.count, reads, "No second battery read")

        f.now = 40; f.runtime.pulse()
        f.complete(.batteryCharge, Self.charge(.adapter, charging: true, percent: 81, watts: 96, live: 24))
        XCTAssertEqual(text(f, "battery.charge.percent"), "81%", "Updates while shown")

        _ = try? f.app.topbarCommands.map { try $0.setTemperatureUnit(.fahrenheit, expectedRevision: $0.snapshot.revision) }
        XCTAssertTrue(text(f, "battery.health.temperature").hasPrefix("89 °F"), "Follows the shared temperature unit (the reading is 40 s old, so it is also marked)")

        f.complete(.sensors, Self.sensors())  // nothing left in flight, so only the subscription can start a read
        f.page.detach()
        let sensorReads = f.source(.sensors).requests.count
        f.now = 80; f.runtime.pulse()
        f.complete(.batteryCharge, Self.charge(.adapter, charging: true, percent: 82, watts: 96, live: 24))
        XCTAssertNotEqual(text(f, "battery.charge.percent"), "82%", "A left page no longer updates")
        f.now = 200; f.runtime.pulse()
        XCTAssertEqual(f.source(.sensors).requests.count, sensorReads, "Sensors the page alone wanted stop being read")
    }

    // MARK: - Criterion 6: window, VoiceOver, appearance

    func testWindowShowsTheBatteryPageWithLabelsAndBothAppearances() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.battery)
        XCTAssertTrue(descendants(f.pageView).contains { $0 is BatteryView }, "The window composes the Battery page")
        XCTAssertFalse(descendants(f.pageView).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("not available yet") })
        // Reads the Overview started were cancelled when it was left. The fake source
        // ends them late (rejected), then the next round starts and is delivered.
        f.now = 40
        f.deliver(charge: nil, health: nil, sensors: nil)
        f.deliver(charge: Self.charge(.adapter, charging: true, watts: 96, live: 25))
        XCTAssertEqual(text(f, "battery.charge.percent"), "80%", "The window page reads the shared runtime")
        for id in Self.valueIDs {
            XCTAssertFalse((label(f, id)?.accessibilityLabel() ?? "").isEmpty, "\(id) has a VoiceOver label")
        }

        let g = Fixture(); defer { g.cleanup() }
        let page = g.page.view
        page.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
        var backgrounds: [NSColor] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            page.appearance = NSAppearance(named: name)
            page.layoutSubtreeIfNeeded()
            guard let rep = page.bitmapImageRepForCachingDisplay(in: page.bounds) else { return XCTFail("No bitmap") }
            page.cacheDisplay(in: page.bounds, to: rep)
            backgrounds.append(rep.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB) ?? .clear)
        }
        XCTAssertGreaterThan(backgrounds[0].brightnessComponent, 0.8, "Light page background")
        XCTAssertLessThan(backgrounds[1].brightnessComponent, 0.3, "Dark page background")
    }

    // MARK: - Codex r1 on 8f764af

    func testOpeningThePageDuringAMenuReadReceivesThatReadWithoutAnotherOne() {
        let f = Fixture(); defer { f.cleanup() }
        let menu = ModuleController(module: BatteryModule(driver: f.runtime), runtime: f.runtime, ui: ModuleUIRecorder().hooks)
        defer { menu.shutdown() }
        menu.start()
        f.runtime.pulse()
        // Health is read once a charge reading confirms a battery; it shares the charge's read slot.
        f.complete(.batteryCharge, Self.charge(.battery, charging: false))
        XCTAssertEqual(f.source(.batteryHealth).requests.count, 1, "The menu's health read is in flight")
        f.page.attach()
        f.complete(.batteryHealth, Self.health())
        XCTAssertEqual(text(f, "battery.health.capacity"), "92%", "The page joins the read already in flight")
        XCTAssertEqual(text(f, "battery.charge.percent"), "80%")
        XCTAssertEqual(f.source(.batteryHealth).requests.count, 1, "No second health read")
        XCTAssertEqual(f.source(.batteryCharge).requests.count, 1, "No second charge read")
    }

    func testOutOfDateHealthAndTemperatureAreMarkedSeparatelyFromAFreshCharge() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.battery, charging: false))
        XCTAssertFalse(text(f, "battery.health.temperature").contains("out of date"))
        XCTAssertFalse(text(f, "battery.health.updated").contains("out of date"))
        XCTAssertTrue(text(f, "battery.health.updated").contains("10:41"), text(f, "battery.health.updated"))

        f.now = 40; f.runtime.pulse()
        f.complete(.batteryCharge, Self.charge(.battery, charging: false, percent: 79))
        XCTAssertEqual(text(f, "battery.charge.percent"), "79%")
        XCTAssertTrue(text(f, "battery.health.temperature").contains("out of date"), "A temperature older than its pace is marked")
        XCTAssertFalse(text(f, "battery.health.updated").contains("out of date"), "Health is still within its once-a-day pace")

        // Over two days later (twice its pace) the health report is due and in flight; until it lands the old one is out of date.
        f.now = 173_000; f.runtime.pulse()
        f.complete(.sensors, Self.sensors())  // the read started at 40 ends too late and is rejected
        f.complete(.sensors, Self.sensors())  // the fresh one lands
        XCTAssertFalse(text(f, "battery.health.temperature").contains("out of date"), "Temperature is fresh again")
        XCTAssertTrue(text(f, "battery.health.updated").contains("out of date"), "The old health report is marked on its own")
        f.complete(.batteryHealth, Self.health())
        XCTAssertFalse(text(f, "battery.health.updated").contains("out of date"), "A new health report clears the mark")
    }

    func testUnknownChargingStateIsNotGuessed() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.adapter, charging: nil, watts: 96))
        XCTAssertEqual(text(f, "battery.charge.state"), "Not available", "Charger connected says nothing about charging")
        f.now = 40
        f.deliver(charge: Self.charge(nil, charging: nil))
        XCTAssertEqual(text(f, "battery.charge.state"), "Not available")
    }

    func testWithdrawnReadingsLeaveThePageAtOnce() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.battery, charging: false, time: BatteryTimeEstimate(direction: .untilEmpty, minutes: 185), live: -18))
        XCTAssertEqual(text(f, "battery.charge.percent"), "80%")
        f.runtime.wake(epoch: 1)
        XCTAssertEqual(text(f, "battery.charge.percent"), "Measuring…", "Readings from before sleep are withdrawn, not kept")
        XCTAssertFalse(text(f, "battery.time.value").contains(where: \.isNumber), "No old estimate after waking")
        XCTAssertEqual(text(f, "battery.health.temperature"), "Measuring…")
    }

    // MARK: - Owner check on the installed build: values were cut off ("Not…", "8.7…")

    func testEveryValueShowsInFullAfterItGrowsLonger() {
        let f = Fixture(); defer { f.cleanup() }
        let page = f.page.view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 756, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = page
        f.page.attach()
        // Short texts first (as on the owner's Mac with the charger plugged in) ...
        f.deliver(charge: Self.charge(.adapter, charging: false, watts: 100, live: 0))
        page.layoutSubtreeIfNeeded()
        // ... then longer ones after unplugging.
        f.now = 40
        f.deliver(charge: Self.charge(.battery, charging: false, time: BatteryTimeEstimate(direction: .untilEmpty, minutes: nil), live: -8.7))
        page.layoutSubtreeIfNeeded()
        XCTAssertEqual(text(f, "battery.power.charger"), "Not connected")
        for id in Self.valueIDs + ["battery.time.note", "battery.health.updated", "battery.updated"] {
            guard let field = label(f, id) else { continue }
            let needed = ceil(field.attributedStringValue.size().width)
            XCTAssertGreaterThanOrEqual(field.frame.width + 0.5, needed, "\(id) \"\(field.stringValue)\" is cut off")
        }
        // A one-line value must ask for its whole text, whatever width it had before.
        for id in Self.valueIDs {
            guard let field = label(f, id) else { continue }
            let needed = ceil(field.attributedStringValue.size().width)
            XCTAssertGreaterThanOrEqual(field.intrinsicContentSize.width + 0.5, needed, "\(id) \"\(field.stringValue)\" asks for less than its text")
        }
        window.contentView = nil
    }

    // MARK: - Owner check: plugging or unplugging the charger took up to 30 s to show

    func testPluggingOrUnpluggingReadsChargeAndPowerAtOnceWithoutHealth() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.adapter, charging: false, watts: 100, live: 0))
        let charges = f.source(.batteryCharge).requests.count, healths = f.source(.batteryHealth).requests.count
        f.now = 3  // long before the next 30 s read
        f.app.powerSourceChanged()
        XCTAssertEqual(f.source(.batteryCharge).requests.count, charges + 1, "macOS's power-change signal starts a charge read at once")
        XCTAssertEqual(f.source(.batteryHealth).requests.count, healths, "The slow health report is not re-run")
        XCTAssertEqual(text(f, "battery.power.source"), "Charger connected", "The old reading stays until the new one lands")
        f.complete(.batteryCharge, Self.charge(.battery, charging: false, live: -8.7))
        XCTAssertEqual(text(f, "battery.power.source"), "Battery")
        XCTAssertEqual(text(f, "battery.power.live"), "8.7 W from the battery")
    }

    func testOpenPageReadsChargeAndPowerEveryFiveSecondsAndStopsWhenLeft() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        XCTAssertEqual(f.tickers.map(\.seconds), [5], "One 5-second tick while the page is shown")
        f.deliver(charge: Self.charge(.battery, charging: false, live: -8.7))
        let charges = f.source(.batteryCharge).requests.count, healths = f.source(.batteryHealth).requests.count
        f.now = 5; f.tickers.last?.tick()
        XCTAssertEqual(f.source(.batteryCharge).requests.count, charges + 1, "A fresh charge read every 5 s, not 30")
        XCTAssertEqual(f.source(.batteryHealth).requests.count, healths, "Health keeps its own pace")
        XCTAssertEqual(text(f, "battery.power.live"), "8.7 W from the battery", "Nothing blanks between reads")
        f.complete(.batteryCharge, Self.charge(.battery, charging: false, live: -9.4))
        XCTAssertEqual(text(f, "battery.power.live"), "9.4 W from the battery")

        f.page.detach()
        XCTAssertEqual(f.tickerCancels, 1, "Leaving the page stops the fast reads")
        let after = f.source(.batteryCharge).requests.count
        f.now = 10; f.tickers.last?.tick()
        XCTAssertEqual(f.source(.batteryCharge).requests.count, after, "A late tick after leaving does nothing")
    }

    // MARK: - Codex r3 on db9fbd1: ticks must not discard a read that is still running

    func testASlowReadSurvivesTicksAndIsShown() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.battery, charging: false, live: -8.7))
        f.now = 5; f.tickers.last?.tick()
        let started = f.source(.batteryCharge).requests.count
        f.now = 10; f.tickers.last?.tick()   // the read started at 5 is still running
        XCTAssertEqual(f.source(.batteryCharge).requests.count, started, "A tick joins the running read instead of starting another")
        f.now = 11
        f.complete(.batteryCharge, Self.charge(.battery, charging: false, live: -9.9))
        XCTAssertEqual(text(f, "battery.power.live"), "9.9 W from the battery", "A 6-second read is still accepted after a tick")
    }

    func testEveryControlHasAVoiceOverNameAndTabReachesIt() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.battery)
        f.now = 40
        f.deliver(charge: Self.charge(.adapter, charging: true, watts: 96, live: 25))
        assertLabelledAndReachableWithTab(f.pageView, page: "battery", minimum: 1)
    }

    // MARK: - Charge Limit card (#228)

    private func view(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        let found = descendants(f.pageView).first { $0.accessibilityIdentifier() == id }
        if found == nil { XCTFail("Missing view \(id)", file: file, line: line) }
        return found
    }

    func testChargeLimitCardSaysMacOSDecidesAndGuessesNoNumber() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.adapter, charging: false))
        XCTAssertTrue(visible(f, "battery.card.limit.title"))
        XCTAssertEqual(text(f, "battery.card.limit.title"), "Charge Limit")
        XCTAssertEqual(text(f, "battery.limit.note"),
                       "macOS decides how far your Mac charges. You can change it in Battery settings.")
    }

    func testOpenBatterySettingsButtonAsksOnce() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(.battery, charging: false))
        let button = view(f, "battery.limit.open") as? NSButton
        XCTAssertEqual(button?.title, "Open Battery Settings…")
        XCTAssertFalse(button?.isHiddenOrHasHiddenAncestor ?? true)
        XCTAssertEqual(f.settingsOpened, 0, "Nothing opens until the button is pressed")
        button?.performClick(nil)
        XCTAssertEqual(f.settingsOpened, 1)
    }

    func testTabStillReachesTheButtonAfterAnotherPageAndSkipsItWithoutABattery() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.battery)
        f.window?.select(.settings)
        f.window?.select(.battery)
        // Reads started before the page was shown end late and are rejected, as in the window test above.
        f.now = 40
        f.deliver(charge: nil, health: nil, sensors: nil)
        f.deliver(charge: Self.charge(.adapter, charging: true, watts: 96, live: 25))
        XCTAssertEqual(text(f, "battery.charge.percent"), "80%")
        assertLabelledAndReachableWithTab(f.pageView, page: "battery", minimum: 1)

        f.now = 80
        f.deliver(charge: Self.charge(nil, charging: nil, percent: nil, presence: .absent), health: nil)
        XCTAssertTrue(visible(f, "battery.none"))
        XCTAssertEqual(view(f, "battery.limit.open")?.isHiddenOrHasHiddenAncestor, true)
        assertLabelledAndReachableWithTab(f.pageView, page: "battery", minimum: 0)
    }

    func testTheLiveOpenerOpensMacOSBatterySettings() {
        var urls: [String] = []
        BatteryPageController.openBatterySettings { urls.append($0.absoluteString); return true }
        XCTAssertEqual(urls, ["x-apple.systempreferences:com.apple.Battery-Settings.extension"])
    }

    func testChargeLimitIsHiddenWithoutABattery() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.charge(nil, charging: nil, percent: nil, presence: .absent), health: nil)
        XCTAssertFalse(view(f, "battery.limit.open")?.isHiddenOrHasHiddenAncestor == false, "No battery, no charge limit")
    }

    func testChargeLimitSitsUnderHealth() {
        let f = Fixture(); defer { f.cleanup() }
        let page = f.page.view
        page.frame = NSRect(x: 0, y: 0, width: 856, height: 900)
        page.layoutSubtreeIfNeeded()
        guard let health = view(f, "battery.card.health"), let limit = view(f, "battery.card.limit"),
              let charge = view(f, "battery.card.charge") else { return }
        let h = health.convert(health.bounds, to: page), l = limit.convert(limit.bounds, to: page)
        let c = charge.convert(charge.bounds, to: page)
        XCTAssertEqual(l.minX, h.minX, accuracy: 1, "Same left edge as Health")
        XCTAssertGreaterThan(h.minX, c.maxX, "To the right of Charge")
        XCTAssertGreaterThanOrEqual(l.minY, h.maxY, "Below Health")
    }

    // MARK: - Issue #423: two aligned rows (owner design A)

    /// Card and card-title frames in page coordinates after laying the page out `width` wide with a full round of
    /// readings; `timeNote` replaces the Charge card's note to make that card the taller one in its row.
    private func cardFrames(width: CGFloat, timeNote: String? = nil,
                            file: StaticString = #filePath, line: UInt = #line) -> [String: NSRect] {
        let f = Fixture(); defer { f.cleanup() }
        let page = f.page.view
        page.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        f.page.attach()
        f.deliver(charge: Self.charge(.adapter, charging: true, watts: 96, live: 25))
        if let timeNote { page.render(BatteryPageContent(percent: "80%", timeNote: timeNote)) }
        page.layoutSubtreeIfNeeded()
        var frames: [String: NSRect] = [:]
        for name in ["charge", "health", "power", "limit"] {
            for id in ["battery.card." + name, "battery.card." + name + ".title"] {
                guard let found = view(f, id, file: file, line: line) else { continue }
                frames[String(id.dropFirst("battery.card.".count))] = found.convert(found.bounds, to: page)
            }
        }
        return frames
    }

    func testChargeAndHealthShareTheFirstRowWithTheSameTopAndHeight() {
        for width: CGFloat in [700, 1100] {
            let c = cardFrames(width: width)
            guard let charge = c["charge"], let health = c["health"] else { return XCTFail("Missing cards at \(width)") }
            XCTAssertEqual(charge.minY, health.minY, accuracy: 0.5, "Same top at \(width)")
            XCTAssertEqual(charge.height, health.height, accuracy: 0.5, "Same height at \(width)")
            XCTAssertGreaterThan(health.minX, charge.maxX, "Health to the right of Charge at \(width)")
        }
    }

    func testPowerAndChargeLimitShareTheSecondRowWithTheSameTopAndHeight() {
        for width: CGFloat in [700, 1100] {
            let c = cardFrames(width: width)
            guard let power = c["power"], let limit = c["limit"] else { return XCTFail("Missing cards at \(width)") }
            XCTAssertEqual(power.minY, limit.minY, accuracy: 0.5, "Same top at \(width)")
            XCTAssertEqual(power.height, limit.height, accuracy: 0.5, "Same height at \(width)")
            XCTAssertGreaterThan(limit.minX, power.maxX, "Charge Limit to the right of Power at \(width)")
        }
    }

    func testTheRowsStackWithEqualGapsAndSharedEdges() {
        for width: CGFloat in [700, 1100] {
            let c = cardFrames(width: width)
            guard let charge = c["charge"], let health = c["health"], let power = c["power"], let limit = c["limit"] else {
                return XCTFail("Missing cards at \(width)")
            }
            let rowGap = power.minY - max(charge.maxY, health.maxY), columnGap = health.minX - charge.maxX
            XCTAssertEqual(rowGap, 16, accuracy: 0.5, "Gap between the rows at \(width)")
            XCTAssertEqual(columnGap, 16, accuracy: 0.5, "Gap between the columns at \(width)")
            XCTAssertEqual(power.minX, charge.minX, accuracy: 0.5, "Power under Charge at \(width)")
            XCTAssertEqual(limit.minX, health.minX, accuracy: 0.5, "Charge Limit under Health at \(width)")
            XCTAssertEqual(charge.width, health.width, accuracy: 0.5, "Equal columns at \(width)")
            XCTAssertEqual(power.width, limit.width, accuracy: 0.5, "Equal columns in the second row at \(width)")
            XCTAssertEqual(power.maxX, charge.maxX, accuracy: 0.5, "Power ends where Charge ends at \(width)")
            XCTAssertEqual(limit.maxX, health.maxX, accuracy: 0.5, "Charge Limit ends where Health ends at \(width)")
        }
    }

    func testTheRowStaysAlignedWhenChargeIsTheTallerCard() {
        let note = Array(repeating: "macOS gives no time estimate right now.", count: 12).joined(separator: " ")
        let before = cardFrames(width: 700), after = cardFrames(width: 700, timeNote: note)
        guard let charge = after["charge"], let health = after["health"], let chargeBefore = before["charge"] else {
            return XCTFail("Missing cards")
        }
        XCTAssertGreaterThan(charge.height, chargeBefore.height, "The long note makes Charge the taller card")
        XCTAssertEqual(charge.minY, health.minY, accuracy: 0.5, "Same top")
        XCTAssertEqual(charge.height, health.height, accuracy: 0.5, "Health grows with Charge")
    }

    func testContentStaysAtTheTopOfTheStretchedCard() {
        for (width, note) in [(CGFloat(700), nil), (700, String(repeating: "A long note. ", count: 40))] {
            let c = cardFrames(width: width, timeNote: note)
            for (left, right) in [("charge", "health"), ("power", "limit")] {
                guard let l = c[left], let r = c[right], let lt = c[left + ".title"], let rt = c[right + ".title"] else {
                    return XCTFail("Missing cards")
                }
                XCTAssertEqual(lt.minY - l.minY, rt.minY - r.minY, accuracy: 0.5, "\(left) and \(right) titles on one line")
            }
        }
    }

    // MARK: - B9 US2: every value macOS gives, in the approved rows (owner mockup, 2026-10-26)

    static func richCharge(_ source: PowerSourceState? = .adapter, charging: Bool? = false, percent: Double? = 72, watts: UInt32? = 60,
                           live: Double? = 0, remaining: UInt32? = 3_600, full: UInt32? = 5_000, voltage: UInt32? = 12_340,
                           current: Int32? = 0, system: UInt32? = 24_500, adapterVolts: UInt32? = 20_000,
                           adapterAmps: UInt32? = 3_000) -> ModuleDetail {
        .batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: percent.flatMap(FiniteNumber.init), charging: charging,
            powerSource: source, adapterWatts: watts, livePowerWatts: live.flatMap(FiniteNumber.init),
            remainingCapacityMilliampHours: remaining, fullChargeCapacityMilliampHours: full, voltageMillivolts: voltage,
            currentMilliamps: current, systemPowerMilliwatts: system, adapterVoltageMillivolts: adapterVolts,
            adapterCurrentMilliamps: adapterAmps)!)
    }
    static func richHealth(_ source: CapacitySource? = .macOS, capacity: String? = "100%", design: UInt32? = 5_200) -> ModuleDetail {
        .batteryHealth(BatteryHealthDetail(presence: .present, cycles: 42, rawCondition: "Good", rawMaximumCapacity: capacity,
                                           capacitySource: source, designCapacityMilliampHours: design)!)
    }
    private func pageWords(_ f: Fixture) -> [String] {
        descendants(f.pageView).compactMap { ($0 as? NSTextField).flatMap { $0.isHiddenOrHasHiddenAncestor ? nil : $0.stringValue } }
    }

    func testEveryValueMacOSGivesIsShownInTheApprovedRows() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.richCharge(), health: Self.richHealth())
        XCTAssertEqual(text(f, "battery.charge.percent"), "72%")
        XCTAssertEqual(text(f, "battery.charge.mah.label"), "Charge now")
        XCTAssertEqual(text(f, "battery.charge.mah"), "3,600 mAh")
        XCTAssertEqual(text(f, "battery.power.source"), "Charger connected")
        XCTAssertEqual(text(f, "battery.power.charger"), "60 W · 20 V · 3 A")
        XCTAssertEqual(text(f, "battery.power.live.label"), "Battery power", "Renamed from Live Power")
        XCTAssertEqual(text(f, "battery.power.live"), "0.0 W")
        XCTAssertEqual(text(f, "battery.power.system.label"), "Mac power use")
        XCTAssertEqual(text(f, "battery.power.system"), "24.5 W")
        XCTAssertEqual(text(f, "battery.power.voltage"), "12.34 V")
        XCTAssertEqual(text(f, "battery.power.current"), "0.00 A")
        XCTAssertEqual(text(f, "battery.health.capacity.label"), "Maximum Capacity")
        XCTAssertEqual(text(f, "battery.health.capacity"), "100%")
        XCTAssertEqual(text(f, "battery.health.explanation"), "Apple's figure, read from macOS once a day.")
        XCTAssertTrue(visible(f, "battery.health.explanation"))
        XCTAssertEqual(text(f, "battery.health.condition"), "Normal")
        XCTAssertEqual(text(f, "battery.health.cycles"), "42")
        XCTAssertEqual(text(f, "battery.health.full.label"), "Full charge capacity")
        XCTAssertEqual(text(f, "battery.health.full"), "5,000 mAh")
        XCTAssertEqual(text(f, "battery.health.design.label"), "Design capacity")
        XCTAssertEqual(text(f, "battery.health.design"), "5,200 mAh")
        let words = pageWords(f)
        XCTAssertFalse(words.contains { $0.contains("of 1000") || $0.contains("1000 cycles") || $0.contains("1,000 cycles") },
                       "Cycles alone, never against a design limit")
    }

    func testTheCapacityRowIsNamedByWhereItsFigureCameFrom() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.richCharge(), health: Self.richHealth(.estimate, capacity: "96.15%"))
        XCTAssertEqual(text(f, "battery.health.capacity.label"), "Raw capacity estimate")
        XCTAssertEqual(label(f, "battery.health.capacity")?.accessibilityLabel(), "Raw capacity estimate", "VoiceOver says the same name")
        XCTAssertEqual(text(f, "battery.health.capacity"), "96.15%")
        XCTAssertEqual(text(f, "battery.health.explanation"), "Read from macOS once a day. Not Apple's official health figure.")
        XCTAssertTrue(visible(f, "battery.health.explanation"))

        let g = Fixture(); defer { g.cleanup() }
        g.page.attach()
        g.deliver(charge: Self.richCharge(), health: Self.richHealth(nil, capacity: nil))
        XCTAssertEqual(text(g, "battery.health.capacity.label"), "Maximum Capacity", "Neutral name without a figure")
        XCTAssertEqual(text(g, "battery.health.capacity"), "Not available")
        XCTAssertFalse(visible(g, "battery.health.explanation"), "No figure, nothing to explain")
    }

    func testEachMissingValueSaysNotAvailableAndLeavesTheRestAlone() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.richCharge(remaining: nil, full: nil, voltage: nil, current: nil, system: nil, adapterVolts: nil, adapterAmps: nil),
                  health: Self.richHealth(design: nil))
        for id in ["battery.charge.mah", "battery.health.full", "battery.health.design", "battery.power.system",
                   "battery.power.voltage", "battery.power.current"] {
            XCTAssertEqual(text(f, id), "Not available", id)
        }
        XCTAssertEqual(text(f, "battery.charge.percent"), "72%")
        XCTAssertEqual(text(f, "battery.health.capacity"), "100%")
        XCTAssertEqual(text(f, "battery.power.charger"), "60 W", "The rating alone when volts or amps are missing")

        f.now = 40
        f.deliver(charge: Self.richCharge(watts: nil))
        XCTAssertEqual(text(f, "battery.power.charger"), "Not available", "Volts and amps without the rating are not shown")
    }

    func testOnBatteryShowsTheDrawTheCurrentAndNoMacPowerUseYet() {
        let f = Fixture(); defer { f.cleanup() }
        f.page.attach()
        f.deliver(charge: Self.richCharge(.battery, watts: nil, live: -18, voltage: 12_000, current: -1_500, system: 20_000,
                                          adapterVolts: nil, adapterAmps: nil))
        XCTAssertEqual(text(f, "battery.power.live"), "18.0 W from the battery")
        XCTAssertEqual(text(f, "battery.power.current"), "-1.50 A")
        XCTAssertEqual(text(f, "battery.power.voltage"), "12.00 V")
        XCTAssertEqual(text(f, "battery.power.charger"), "Not connected")
        XCTAssertEqual(text(f, "battery.power.system"), "Not available", "R8: shown on battery only once checked on a real Mac")
    }

    /// The A2 rows hold with the new rows at the window's narrowest and widest sizes.
    func testTheTwoRowsStayAlignedWithTheNewRows() {
        for width: CGFloat in [940, 1280] {
            let c = cardFrames(width: width)
            guard let charge = c["charge"], let health = c["health"], let power = c["power"], let limit = c["limit"] else {
                return XCTFail("Missing cards at \(width)")
            }
            XCTAssertEqual(charge.height, health.height, accuracy: 0.5, "First row at \(width)")
            XCTAssertEqual(power.height, limit.height, accuracy: 0.5, "Second row at \(width)")
            XCTAssertEqual(power.minX, charge.minX, accuracy: 0.5); XCTAssertEqual(limit.minX, health.minX, accuracy: 0.5)
        }
    }

    /// Owner's try (B8, 2026-10-26): the Charge Limit button floated in the middle of its stretched card.
    func testTheChargeLimitButtonSitsRightUnderItsNote() {
        for width: CGFloat in [940, 1280] {
            let f = Fixture(); defer { f.cleanup() }
            let page = f.page.view
            page.frame = NSRect(x: 0, y: 0, width: width, height: 900)
            f.page.attach()
            f.deliver(charge: Self.richCharge(), health: Self.richHealth())
            page.layoutSubtreeIfNeeded()
            guard let note = view(f, "battery.limit.note"), let button = view(f, "battery.limit.open"),
                  let limit = view(f, "battery.card.limit") else { return }
            let n = note.convert(note.bounds, to: page), b = button.convert(button.bounds, to: page), l = limit.convert(limit.bounds, to: page)
            XCTAssertGreaterThan(l.height, b.maxY - l.minY + 40, "The card is stretched to Power's height at \(width)")
            XCTAssertLessThanOrEqual(b.minY - n.maxY, 14, "The button follows its note at \(width)")
            XCTAssertGreaterThanOrEqual(b.minY - n.maxY, 0)
            XCTAssertGreaterThan(l.maxY - b.maxY, 40, "The card's extra height sits below the button, not inside the note at \(width)")
        }
    }
}

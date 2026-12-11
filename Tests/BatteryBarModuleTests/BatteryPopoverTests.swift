import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 1: the battery menu-bar popover in the approved layout. Readings are
/// synthetic; nothing here reads the owner's battery, processes or Reports file.
final class BatteryPopoverTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    // MARK: - Content

    private func frame(_ source: SourceID, _ kind: DetailKind, _ detail: ModuleDetail?, stale: Bool = false) -> MonitoringDelivery {
        let state: DetailState<ModuleDetail> = detail.map { stale ? .stale($0) : .available($0) } ?? .unavailable(.unsupported)
        let sample = DetailSample(kind: kind, state: state, capturedAt: 10, displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!
        return MonitoringDelivery(source: source, acquisitionID: 1, generation: 1, samples: [], details: [sample])!
    }

    private func content(charge: ModuleDetail?, chargeStale: Bool = false, health: ModuleDetail? = BatteryPageTests.health(),
                         sensors: ModuleDetail? = BatteryPageTests.sensors(battery: 31), processes: ModuleDetail? = nil,
                         history: [ReportPoint] = [], unit: TemperatureUnit = .celsius) -> BatteryPopoverContent {
        BatteryPopoverContent.make(
            battery: [frame(.batteryCharge, .batteryCharge, charge, stale: chargeStale), frame(.batteryHealth, .batteryHealth, health)],
            sensors: [frame(.sensors, .sensors, sensors)],
            processes: processes.map { [frame(.processDetail, .processes, $0)] } ?? [],
            history: history, now: now, unit: unit)
    }

    private func charge(_ source: PowerSourceState?, charging: Bool?, percent: Double? = 80, minutes: UInt32? = nil,
                        direction: BatteryTimeEstimate.Direction = .untilEmpty, watts: UInt32? = nil, live: Double? = nil,
                        presence: BatteryPresence = .present) -> ModuleDetail {
        let time = minutes.flatMap { BatteryTimeEstimate(direction: direction, minutes: $0) }
        return BatteryPageTests.charge(source, charging: charging, percent: percent, time: time, watts: watts, live: live, presence: presence)
    }

    static func processes(_ list: [(String, Double)]) -> ModuleDetail {
        .processes(ProcessDetail(records: list.map { ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber($0.1)!)! })!)
    }

    func testOnBatteryShowsChargeStateTimeLeftAndTheDraw() {
        let c = content(charge: charge(.battery, charging: false, percent: 82, minutes: 310, live: -8.1))
        XCTAssertEqual(c.percent, "82%")
        XCTAssertEqual(c.state, "On battery")
        XCTAssertEqual(c.time, "5 h 10 min left")
        XCTAssertEqual(c.power, "8.1 W drawing from battery")
        XCTAssertEqual(c.tone, .good)
        XCTAssertFalse(c.noBattery)
    }

    func testChargingShowsTimeToFullAndPowerIntoTheBatteryWithTheAdapter() {
        let c = content(charge: charge(.adapter, charging: true, percent: 64, minutes: 65, direction: .untilFull, watts: 70, live: 24))
        XCTAssertEqual(c.state, "Charging")
        XCTAssertEqual(c.time, "1 h 05 min to full")
        XCTAssertEqual(c.power, "+24.0 W into battery · 70 W adapter")
        XCTAssertEqual(c.tone, .charging)
        XCTAssertEqual(content(charge: charge(.adapter, charging: true, percent: 64, minutes: 45, direction: .untilFull, live: 24)).time,
                       "45 min to full")
        XCTAssertEqual(content(charge: charge(.adapter, charging: true, percent: 64, live: 24)).power, "+24.0 W into battery",
                       "No adapter rating: none is guessed")
    }

    func testPluggedInWithoutChargingSaysSoAndFullOnlyAtOneHundred() {
        let plugged = content(charge: charge(.adapter, charging: false, percent: 80, watts: 70))
        XCTAssertEqual(plugged.state, "Plugged in")
        XCTAssertEqual(plugged.power, "On 70 W adapter")
        XCTAssertEqual(content(charge: charge(.adapter, charging: false, percent: 80)).power, "On power adapter")
        XCTAssertEqual(content(charge: charge(.adapter, charging: false, percent: 99, watts: 70)).state, "Plugged in")
        XCTAssertEqual(content(charge: charge(.adapter, charging: false, percent: 100, watts: 70)).state, "Battery full")
    }

    func testUnknownValuesAreLeftOutNeverGuessed() {
        let c = content(charge: charge(nil, charging: nil, percent: nil))
        XCTAssertEqual(c.percent, "–")
        XCTAssertEqual(c.state, "")
        XCTAssertEqual(c.time, "")
        XCTAssertEqual(c.power, "")
        XCTAssertEqual(c.tone, .unknown)
        let calculating = content(charge: charge(.battery, charging: false, percent: 70, minutes: nil, live: -5))
        XCTAssertEqual(calculating.time, "", "No estimate from macOS: no time")
        let pending = content(charge: .batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: FiniteNumber(70), charging: false,
            powerSource: .battery, timeRemaining: BatteryTimeEstimate(direction: .untilEmpty, minutes: nil), adapterWatts: nil, livePowerWatts: nil)!))
        XCTAssertEqual(pending.time, "Calculating…", "macOS is still working out its estimate")
        XCTAssertEqual(pending.power, "", "No live power reading: no power line")
        let empty = content(charge: nil, health: nil, sensors: nil)
        XCTAssertEqual(empty.percent, "–")
        XCTAssertEqual(empty.health, "")
    }

    func testLowAndCriticalChargeChangeTheTone() {
        XCTAssertEqual(content(charge: charge(.battery, charging: false, percent: 21)).tone, .good)
        XCTAssertEqual(content(charge: charge(.battery, charging: false, percent: 20)).tone, .low)
        XCTAssertEqual(content(charge: charge(.battery, charging: false, percent: 11)).tone, .low)
        XCTAssertEqual(content(charge: charge(.battery, charging: false, percent: 10)).tone, .critical)
        XCTAssertEqual(content(charge: charge(.adapter, charging: true, percent: 5)).tone, .charging)
    }

    func testAnOutOfDateChargeSaysSo() {
        let c = content(charge: charge(.battery, charging: false, percent: 82, minutes: 310, live: -8.1), chargeStale: true)
        XCTAssertEqual(c.state, "On battery · out of date")
        XCTAssertEqual(c.percent, "82%")
    }

    func testTheHealthLineNamesTheEstimateAndNeverSaysHealth() {
        // B9 US4: macOS's figure is its maximum capacity; only Haris's own figure is called an estimate.
        let c = content(charge: charge(.battery, charging: false))
        XCTAssertEqual(c.health, "Maximum capacity 92% · 123 cycles · 31 °C")
        XCTAssertFalse(c.health.lowercased().contains("health"))
        XCTAssertEqual(content(charge: charge(.battery, charging: false), unit: .fahrenheit).health, "Maximum capacity 92% · 123 cycles · 88 °F")
        XCTAssertEqual(content(charge: charge(.battery, charging: false), sensors: nil).health, "Maximum capacity 92% · 123 cycles")
        let estimate = BatteryHealthDetail(presence: .present, cycles: 123, rawCondition: "Good", rawMaximumCapacity: "92%", capacitySource: .estimate)!
        XCTAssertEqual(content(charge: charge(.battery, charging: false), health: .batteryHealth(estimate)).health,
                       "92% raw capacity estimate · 123 cycles · 31 °C")
        let noCapacity = BatteryHealthDetail(presence: .present, cycles: 8, rawCondition: nil, rawMaximumCapacity: nil)!
        XCTAssertEqual(content(charge: charge(.battery, charging: false), health: .batteryHealth(noCapacity)).health, "8 cycles · 31 °C")
    }

    func testTheTopThreeProcessesByCPUWithSanitizedNames() {
        let c = content(charge: charge(.battery, charging: false),
                        processes: Self.processes([("Music", 3), ("kernel_task", 1), ("Safari", 12), ("Xco\u{202E}de", 9.44)]))
        XCTAssertEqual(c.apps.map(\.name), ["Safari", "Xcode", "Music"])
        XCTAssertEqual(c.apps.map(\.value), ["12%", "9.4%", "3.0%"])
        XCTAssertEqual(c.apps.map(\.fraction), [1, 9.44 / 12, 3.0 / 12])
        XCTAssertEqual(content(charge: charge(.battery, charging: false)).apps, [], "No process reading yet: no rows")
        XCTAssertEqual(content(charge: charge(.battery, charging: false), processes: Self.processes([("idle", 0)])).apps.map(\.fraction), [0],
                       "An idle list has no bar, and never divides by zero")
    }

    func testTheChartKeepsTheLastTwoHoursAndBreaksAtGaps() {
        func point(_ minutesAgo: Double, _ charge: Double?, resumed: Bool? = nil) -> ReportPoint {
            ReportPoint(at: now.addingTimeInterval(-minutesAgo * 60), charge: charge, charging: false, onCharger: false,
                        cpu: nil, memory: nil, temperature: nil, resumed: resumed)
        }
        let history = [point(150, 99), point(-3, 50), point(110, 90), point(105, 89), point(100, nil), point(95, 88),
                       point(90, 87, resumed: true), point(5, 70)]
        let c = content(charge: charge(.battery, charging: false), history: history)
        XCTAssertEqual(c.chart.map(\.minutesAgo), [110, 105, 95, 90, 5], "Oldest first, inside the last 2 hours only")
        XCTAssertEqual(c.chart.map(\.percent), [90, 89, 88, 87, 70])
        let segments = c.chart.map(\.segment)
        guard segments.count == 5 else { return XCTFail("Five points expected") }
        XCTAssertEqual(segments[0], segments[1], "Neighbouring points join")
        XCTAssertNotEqual(segments[1], segments[2], "A missing charge breaks the line")
        XCTAssertNotEqual(segments[2], segments[3], "A restart or wake breaks the line")
        XCTAssertNotEqual(segments[3], segments[4], "A long gap breaks the line")
    }

    // MARK: - Codex r1 on 81bec0f

    func testOneMissingPointBreaksTheChartLikeReports() {
        func point(_ minutesAgo: Double, _ charge: Double) -> ReportPoint {
            ReportPoint(at: now.addingTimeInterval(-minutesAgo * 60), charge: charge, charging: false, onCharger: false,
                        cpu: nil, memory: nil, temperature: nil)
        }
        let c = content(charge: charge(.battery, charging: false), history: [point(20, 90), point(15, 89), point(5, 88)])
        XCTAssertEqual(c.chart.map(\.minutesAgo), [20, 15, 5])
        let segments = c.chart.map(\.segment)
        guard segments.count == 3 else { return XCTFail("Three points expected") }
        XCTAssertEqual(segments[0], segments[1], "Points 5 minutes apart join")
        XCTAssertNotEqual(segments[1], segments[2], "One missing point (10 minutes) breaks the line, as on the Reports page")
    }

    func testAnOutOfDateChargeSaysSoEvenWithoutAState() {
        let c = content(charge: charge(nil, charging: nil, percent: 82), chargeStale: true)
        XCTAssertEqual(c.percent, "82%")
        XCTAssertEqual(c.state, "Out of date", "An old percentage is never shown as current")
    }

    func testTheUpdateRowFollowsTheUpdaterWhileOpen() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let updates = UpdatesTests.FakeUpdates()
        f.popover.view.actions.updates = { updates }
        updates.canCheck = false
        f.popover.attach()
        let row = descendants(f.popover.view).first { $0.accessibilityIdentifier() == "battery.popover.action.updates" } as? NSButton
        XCTAssertEqual(row?.isEnabled, false, "A check is under way as it opens")
        updates.canCheck = true; updates.updateFound = true
        updates.changed()
        XCTAssertEqual(row?.isEnabled, true, "The check finished while it was open")
        XCTAssertEqual(row?.title, "Update Available…")
        f.popover.detach()
        updates.canCheck = false
        updates.changed()
        XCTAssertEqual(row?.isEnabled, true, "Closed: it no longer follows the updater")
    }

    private final class CountingUpdates: AppUpdates {
        var automaticallyChecks = true, canCheck = true, updateFound = false
        var live: Set<UInt64> = [], next: UInt64 = 0
        func checkNow() {}
        func observe(_ changed: @escaping () -> Void) -> UInt64 { next += 1; live.insert(next); return next }
        func removeObserver(_ token: UInt64) { live.remove(token) }
    }

    func testClosingStopsFollowingTheUpdater() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let updates = CountingUpdates()
        f.popover.view.actions.updates = { updates }
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1)
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1, "Reopening never adds a second observer")
        f.popover.detach()
        XCTAssertEqual(updates.live, [], "Closing removes the observer")
    }

    func testNoBatteryIsSaid() {
        XCTAssertTrue(content(charge: charge(nil, charging: nil, percent: nil, presence: .absent)).noBattery)
    }

    // MARK: - View

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        let found = descendants(root).first { $0.accessibilityIdentifier() == id }
        if found == nil { XCTFail("No view \(id)", file: file, line: line) }
        return found
    }
    private func text(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        (find(root, id, file: file, line: line) as? NSTextField)?.stringValue ?? ""
    }
    private func visible(_ view: NSView?) -> Bool {
        var current = view
        while let v = current { if v.isHidden { return false }; current = v.superview }
        return view != nil
    }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = BatteryPopoverView(version: "1.2.0")
        let c = content(charge: charge(.battery, charging: false, percent: 82, minutes: 310, live: -8.1),
                        processes: Self.processes([("Safari", 12), ("Xcode", 9.44), ("Music", 3)]))
        view.render(c)
        XCTAssertEqual(text(view, "battery.popover.percent"), "82%")
        XCTAssertEqual(text(view, "battery.popover.state"), "On battery")
        XCTAssertEqual(text(view, "battery.popover.time"), "5 h 10 min left")
        XCTAssertEqual(text(view, "battery.popover.power"), "8.1 W drawing from battery")
        XCTAssertEqual(text(view, "battery.popover.apps.title"), "Using the most CPU")
        XCTAssertEqual((0..<3).map { text(view, "battery.popover.app.\($0).name") }, ["Safari", "Xcode", "Music"])
        XCTAssertEqual((0..<3).map { text(view, "battery.popover.app.\($0).value") }, ["12%", "9.4%", "3.0%"])
        XCTAssertEqual(text(view, "battery.popover.health"), "Maximum capacity 92% · 123 cycles · 31 °C")
        XCTAssertEqual(text(view, "battery.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "battery.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Battery", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: header, chart, power, apps, health line, actions, version.
        view.layoutSubtreeIfNeeded()
        let order = ["battery.popover.percent", "battery.popover.chart", "battery.popover.power", "battery.popover.apps.title",
                     "battery.popover.health", "battery.popover.action.open", "battery.popover.version"]
        let tops = order.compactMap { id in find(view, id).map { $0.convert($0.bounds, to: view).minY } }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
        XCTAssertFalse(descendants(view).compactMap { ($0 as? NSTextField)?.stringValue }.contains { $0.lowercased().contains("health") },
                       "Nothing calls the estimate health")
    }

    func testTheChartGetsItsPointsOnAFixedScale() {
        let view = BatteryPopoverView(version: "1.2.0")
        var c = BatteryPopoverContent()
        c.chart = [.init(minutesAgo: 60, percent: 90, segment: 0), .init(minutesAgo: 0, percent: 80, segment: 0)]
        view.render(c)
        let chart = find(view, "battery.popover.chart") as? BatteryChargeChartView
        XCTAssertEqual(chart?.points, c.chart)
        XCTAssertEqual(chart?.scale, 0...100, "A fixed 0–100 axis")
        XCTAssertEqual(chart?.minutes, BatteryPopoverContent.chartMinutes)
        XCTAssertEqual(text(view, "battery.popover.chart.caption"), "Last 2 hours")
    }

    func testEmptyPartsAreHiddenOrSayWhyAndNoBatterySaysSo() {
        let view = BatteryPopoverView(version: "1.2.0")
        view.render(content(charge: charge(.battery, charging: false, percent: 50)))
        XCTAssertFalse(visible(find(view, "battery.popover.power")), "No power reading: the line is hidden")
        XCTAssertFalse(visible(find(view, "battery.popover.app.0.name")), "No app rows without a process reading")
        XCTAssertEqual(text(view, "battery.popover.apps.empty"), "Measuring…")
        XCTAssertTrue(visible(find(view, "battery.popover.apps.empty")))
        var none = BatteryPopoverContent(); none.noBattery = true
        view.render(none)
        XCTAssertEqual(text(view, "battery.popover.none"), "This Mac has no battery.")
        XCTAssertTrue(visible(find(view, "battery.popover.none")))
        XCTAssertFalse(visible(find(view, "battery.popover.percent")))
        XCTAssertTrue(visible(find(view, "battery.popover.action.quit")), "The actions stay without a battery")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = BatteryPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = BatteryPopoverActions(openBattery: { done.append("battery") }, openSettings: { done.append("settings") },
                                             quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "battery.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "battery", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "battery.popover.summary") as? BatteryPopoverView.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "battery"], "The header, chart, power line and apps open the Battery page")
    }

    func testTheUpdateRowFollowsTheUpdater() {
        let view = BatteryPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        view.actions.updates = { updates }
        let row = find(view, "battery.popover.action.updates") as? NSButton
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual(row?.title, "Update Available…")
        updates.canCheck = false
        view.refreshUpdateRow()
        XCTAssertEqual(row?.isEnabled, false, "Waits while a check is under way")
        view.actions.updates = { nil }
        view.refreshUpdateRow()
        XCTAssertEqual(row?.title, "Check for Updates…")
        XCTAssertEqual(row?.isEnabled, false, "No updater: nothing to check")
    }

    // MARK: - Controller

    private final class Fixture {
        var now: Double = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        var tickers: [(seconds: Double, tick: () -> Void)] = []
        var tickerCancels = 0
        var history: [ReportPoint] = []
        var popover: BatteryPopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = BatteryPopoverController(runtime: runtime, history: { [unowned self] in self.history },
                now: { Date(timeIntervalSince1970: 2_000_000) }, version: "1.2.0",
                startTicker: { [unowned self] seconds, tick in
                    self.tickers.append((seconds, tick))
                    return { [unowned self] in self.tickerCancels += 1 }
                })
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func pending(_ id: SourceID) -> Int { source(id).requests.indices.filter { !source(id).finished.contains($0) }.count }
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
    }

    func testOpenReadsChargeSensorsAndProcessesAndShowsThem() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.batteryCharge), 0, "Charge and power are read")
        XCTAssertGreaterThan(f.pending(.sensors), 0, "The battery temperature is read")
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The top processes are read")
        f.complete(.batteryCharge, charge(.battery, charging: false, percent: 82, minutes: 310, live: -8.1))
        f.complete(.batteryHealth, BatteryPageTests.health())
        f.complete(.sensors, BatteryPageTests.sensors(battery: 31))
        f.complete(.processDetail, Self.processes([("Safari", 12)]))
        XCTAssertEqual(text(f.popover.view, "battery.popover.percent"), "82%")
        XCTAssertEqual(text(f.popover.view, "battery.popover.health"), "Maximum capacity 92% · 123 cycles · 31 °C")
        XCTAssertEqual(text(f.popover.view, "battery.popover.app.0.name"), "Safari")
    }

    /// #531: a quick reopen shows the last list at once; one more than 20 s old is not shown.
    func testAQuickReopenShowsTheLastListAtOnceUntilItIsOld() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.batteryCharge, charge(.battery, charging: false, percent: 82, minutes: 310, live: -8.1))
        f.complete(.batteryHealth, BatteryPageTests.health())
        f.complete(.sensors, BatteryPageTests.sensors(battery: 31))
        f.complete(.processDetail, Self.processes([("Safari", 12)]))
        f.popover.detach()
        f.now += 3
        f.popover.attach()
        XCTAssertEqual(text(f.popover.view, "battery.popover.app.0.name"), "Safari", "The last list shows at once")
        XCTAssertFalse(visible(find(f.popover.view, "battery.popover.apps.empty")))
        f.popover.detach()
        f.now += 18
        f.popover.attach()
        XCTAssertEqual(text(f.popover.view, "battery.popover.apps.empty"), "Measuring…", "21 s old: measured again")
        XCTAssertTrue(visible(find(f.popover.view, "battery.popover.apps.empty")))
    }

    func testChargeIsReadEveryFiveSecondsOnlyWhileOpen() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        // Health shares the charge family, so both finish before the tick.
        f.complete(.batteryCharge, charge(.battery, charging: false))
        f.complete(.batteryHealth, BatteryPageTests.health())
        XCTAssertEqual(f.tickers.map(\.seconds), [5])
        let charges = f.source(.batteryCharge).requests.count, healths = f.source(.batteryHealth).requests.count
        f.now = 5
        f.tickers.last?.tick()
        XCTAssertEqual(f.source(.batteryCharge).requests.count, charges + 1, "A tick reads charge and power again")
        XCTAssertEqual(f.source(.batteryHealth).requests.count, healths, "Health keeps its own pace")
        f.complete(.batteryCharge, charge(.battery, charging: false))
        f.popover.detach()
        XCTAssertEqual(f.tickerCancels, 1)
        let before = (f.source(.batteryCharge).requests.count, f.source(.processDetail).requests.count, f.source(.sensors).requests.count)
        f.now = 600
        f.runtime.pulse()
        XCTAssertEqual(before.0, f.source(.batteryCharge).requests.count, "Closed: no more charge reads")
        XCTAssertEqual(before.1, f.source(.processDetail).requests.count, "Closed: no more process reads")
        XCTAssertEqual(before.2, f.source(.sensors).requests.count, "Closed: no more sensor reads")
    }

    func testTheChartComesFromTheSavedReportsPoints() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        let at = Date(timeIntervalSince1970: 2_000_000)
        f.history = [ReportPoint(at: at.addingTimeInterval(-600), charge: 90, charging: false, onCharger: false, cpu: nil, memory: nil, temperature: nil),
                     ReportPoint(at: at.addingTimeInterval(-300), charge: 88, charging: false, onCharger: false, cpu: nil, memory: nil, temperature: nil)]
        f.popover.attach()
        let chart = descendants(f.popover.view).first { $0.accessibilityIdentifier() == "battery.popover.chart" } as? BatteryChargeChartView
        XCTAssertEqual(chart?.points.map(\.percent), [90, 88])
    }

    // MARK: - Menu-bar item

    private final class FakePopover: ModulePopover {
        let contentView = NSView()
        var dismiss: () -> Void = {}
        var attached = 0, detached = 0
        func attach() { attached += 1 }
        func detach() { detached += 1 }
    }

    private func item(popover: ModulePopover?, shown: @escaping (NSView) -> Void = { _ in }, closed: @escaping () -> Void = {},
                      menus: @escaping (NSMenu) -> Void = { _ in }) -> (ModuleController, MenuMonitoringRuntime) {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        var ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
        ui.popover = StatusPopoverHost(show: shown, close: closed, showMenu: menus)
        return (ModuleController(module: BatteryModule(driver: runtime), runtime: runtime, ui: ui, popover: popover), runtime)
    }

    func testALeftClickTogglesThePopoverAndARightClickOpensTheMenu() {
        let popover = FakePopover()
        var shown: [NSView] = [], closes = 0, menus: [NSMenu] = []
        let (controller, runtime) = item(popover: popover, shown: { shown.append($0) }, closed: { closes += 1 }, menus: { menus.append($0) })
        defer { controller.shutdown(); runtime.shutdown() }
        controller.statusClicked(rightClick: false)
        XCTAssertTrue(shown.last === popover.contentView)
        XCTAssertEqual(popover.attached, 1, "Readings start as it opens")
        XCTAssertTrue(controller.isPopoverShown)
        controller.statusClicked(rightClick: false)
        XCTAssertEqual(closes, 1, "A second click closes it")
        XCTAssertEqual(popover.detached, 1, "Readings stop once it closes")
        XCTAssertFalse(controller.isPopoverShown)
        controller.statusClicked(rightClick: true)
        XCTAssertTrue(menus.last === controller.statusMenu, "A right-click opens the menu")
        XCTAssertTrue(controller.statusMenu.items.contains { $0.title == "Contact Support…" })
        XCTAssertTrue(controller.statusMenu.items.contains { $0.title == "Report a Problem…" })
        XCTAssertEqual(shown.count, 1, "A right-click never opens the popover")
    }

    func testClosingByItselfHidingOrQuittingStopsThePopover() {
        let popover = FakePopover()
        var closes = 0
        let (controller, runtime) = item(popover: popover, closed: { closes += 1 })
        defer { runtime.shutdown() }
        controller.statusClicked(rightClick: false)
        controller.popoverDidClose()
        XCTAssertEqual(popover.detached, 1, "A click elsewhere closed it")
        XCTAssertFalse(controller.isPopoverShown)
        controller.popoverDidClose()
        XCTAssertEqual(popover.detached, 1, "Closing twice stops once")
        controller.statusClicked(rightClick: false)
        popover.dismiss()
        XCTAssertEqual(closes, 1, "A row's action closes it")
        XCTAssertEqual(popover.detached, 2)
        controller.statusClicked(rightClick: false)
        controller.setShown(false)
        XCTAssertEqual(popover.detached, 3, "Hiding the item closes it")
        XCTAssertEqual(closes, 2)
        controller.setShown(true)
        controller.statusClicked(rightClick: false)
        controller.shutdown()
        XCTAssertEqual(popover.detached, 4, "Quitting closes it")
        controller.statusClicked(rightClick: false)
        XCTAssertEqual(popover.attached, 4, "Nothing opens after quitting")
    }

    func testTheCPUMemoryAndBatteryItemsHaveAPopover() {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        var pages: [WindowPage] = []
        let made = AppDelegate.makeModules(driver: runtime, identify: nil).map {
            (title: $0.title, popover: AppDelegate.popover(for: $0, runtime: runtime, commands: { nil }, history: { [] },
                                                         actions: PopoverActions(openPage: { pages.append($0) }), version: "1.2.0",
                                                         naming: .raw))
        }
        XCTAssertEqual(made.filter { $0.popover != nil }.map(\.title), ["CPU", "GPU", "RAM", "Disk", "Network", "Sensors", "Battery"])
        XCTAssertTrue(made.first { $0.title == "CPU" }?.popover is CPUPopoverController)
        XCTAssertTrue(made.first { $0.title == "GPU" }?.popover is GPUPopoverController, "The GPU item opens the GPU popover")
        XCTAssertTrue(made.first { $0.title == "RAM" }?.popover is MemoryPopoverController, "The RAM item opens the memory popover")
        XCTAssertTrue(made.first { $0.title == "Disk" }?.popover is DiskPopoverController, "The Disk item opens the disk popover")
        XCTAssertTrue(made.first { $0.title == "Network" }?.popover is NetworkPopoverController, "The Network item opens the network popover")
        XCTAssertTrue(made.first { $0.title == "Battery" }?.popover is BatteryPopoverController)
        XCTAssertTrue(made.first { $0.title == "Sensors" }?.popover is TemperaturePopoverController,
                      "The Sensors item opens the temperature popover")
        let battery = made.first { $0.title == "Battery" }?.popover as? BatteryPopoverController
        battery?.view.actions.openBattery()
        XCTAssertEqual(pages, [.battery], "Open Battery opens the Battery page")
        let disk = made.first { $0.title == "Disk" }?.popover as? DiskPopoverController
        disk?.view.actions.openPage(.disk)
        XCTAssertEqual(pages, [.battery, .disk], "The disk popover's rows reach the app's pages")
        var shown = 0
        let (controller, other) = item(popover: nil, shown: { _ in shown += 1 })
        defer { controller.shutdown(); other.shutdown() }
        controller.statusClicked(rightClick: false)
        XCTAssertEqual(shown, 0, "Without a popover the item keeps its menu")
    }
}

import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Task 9: the Reports page and its 30-day local history. Readings are synthetic
/// and the history file is a fake; nothing reads the owner's sensors, battery,
/// preferences or saved history.
final class ReportsPageTests: XCTestCase {
    final class Storage: ReportsPersistence {
        var data: Data?
        var failSave = false
        var saves = 0
        func load() throws -> Data? { data }
        func save(_ data: Data) throws {
            if failSave { throw CocoaError(.fileWriteNoPermission) }
            saves += 1
            self.data = data
        }
        var saved: ReportsHistory? { data.flatMap { try? JSONDecoder().decode(ReportsHistory.self, from: $0) } }
    }

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    static func at(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }
    /// 2026-10-18 08:00 UTC.
    static let base = at(18, 8)

    final class Fixture {
        var now: Double = 0
        var date = ReportsPageTests.base
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        let storage = Storage()
        var timers: [TimeInterval] = []
        var tick: () -> Void = {}
        var stoppedTimers = 0
        var recorder: ReportsRecorder!
        var owner: TopbarController?
        init(saved: ReportsHistory? = nil) {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            runtime.configure(intervals: PreferencesSchema().intervals)
            if let saved { storage.data = try! JSONEncoder().encode(saved) }
            recorder = makeRecorder()
        }
        func makeRecorder() -> ReportsRecorder {
            ReportsRecorder(runtime: runtime, persistence: storage, now: { self.date }, calendar: ReportsPageTests.calendar,
                            every: { seconds, tick in
                                self.timers.append(seconds); self.tick = tick
                                return { self.stoppedTimers += 1 }
                            })
        }
        /// Moves both clocks on, starts due reads and finishes every pending one.
        func read(after seconds: Double = 2, cpu: Double? = 20, used: Double? = 4e9, total: Double? = 16e9,
                  temp: Double? = 50, charge: Double? = 80, charging: Bool? = false, adapter: Bool = false,
                  battery: BatteryPresence = .present, capacity: Double? = 95, cycles: Double? = 300,
                  handOver: Bool = true, refreshHealth: Bool = false) {
            now += seconds; date = date.addingTimeInterval(seconds)
            // Health is read once a day; a second read the same day comes from a wake or a manual refresh.
            if refreshHealth { runtime.readSoon(.batteryHealth) }
            runtime.pulse()
            let values: [String: Double?] = ["cpu.usage": cpu, "memory.used": used, "memory.total": total,
                                             "sensors.temperature": temp, "battery.charge": charge,
                                             "battery.health": capacity, "battery.cycles": cycles]
            let present = battery == .present
            let details: [DetailKind: ModuleDetail] = [
                .batteryCharge: .batteryCharge(BatteryChargeDetail(presence: battery, chargePercent: charge.flatMap(FiniteNumber.init),
                    charging: present ? charging : nil, powerSource: adapter ? .adapter : (present ? .battery : nil))!),
                .batteryHealth: .batteryHealth(BatteryHealthDetail(presence: battery, cycles: cycles.map { UInt32($0) },
                                                                   rawCondition: nil, rawMaximumCapacity: nil)!)]
            // Health is read after charge, so finish reads until none is left.
            var finishing = true
            while finishing {
                finishing = false
                for fake in sources {
                    for index in fake.requests.indices where !fake.finished.contains(index) {
                        finishing = true
                        fake.finished.insert(index)
                        let request = fake.requests[index]
                        let samples = request.metrics.map { id -> MetricSample in
                            let value = values[id.rawValue] ?? nil
                            return MetricSample(id: id, unit: FakeSource.unit(id),
                                                state: value.flatMap(FiniteNumber.init).map { .available($0) } ?? .unavailable(.unsupported),
                                                capturedAt: now, displayTime: date)!
                        }
                        let built = request.details.map { kind in
                            DetailSample(kind: kind, state: details[kind].map { .available($0) } ?? .unavailable(.unsupported),
                                         capturedAt: now, displayTime: date, completeness: .complete)!
                        }
                        _ = fake.terminals[index](MonitoringResult(samples: samples, details: built)!)
                    }
                }
                // Without handing over, finished readings wait in the runtime.
                if !handOver { break }
                runtime.pulse()
            }
        }
        /// The timer fires `seconds` after the last reading.
        func fire(after seconds: Double = 300) {
            now += seconds; date = date.addingTimeInterval(seconds)
            tick()
        }
        func cleanup() { recorder.shutdown(); owner?.shutdown(); runtime.shutdown() }

        // Page
        var page: ReportsPageController?
        func show() -> ReportsPageController {
            let page = ReportsPageController(recorder: { self.recorder }, commands: { self.owner },
                                             now: { self.date }, calendar: ReportsPageTests.calendar)
            self.page = page
            page.attach()
            return page
        }
        func useOwner(_ schema: PreferencesSchema = PreferencesSchema()) throws {
            let store = PreferencesStore(persistence: FakePreferencesStorage(schema))
            try store.open()
            owner = TopbarController(store: store, runtime: runtime, projectVisibility: { _ in })
        }
    }

    static func point(_ at: Date, charge: Double? = 80, charging: Bool? = false, onCharger: Bool? = false,
                      cpu: Double? = 20, memory: Double? = 30, temperature: Double? = 50, plugIns: Int? = nil) -> ReportPoint {
        ReportPoint(at: at, charge: charge, charging: charging, onCharger: onCharger, cpu: cpu, memory: memory,
                    temperature: temperature, plugIns: plugIns)
    }

    /// Four points this morning and two yesterday, with health a month apart.
    static var sample: ReportsHistory {
        var history = ReportsHistory()
        history.points = [
            point(at(17, 12, 0), cpu: 50, temperature: 80), point(at(17, 12, 5), cpu: 70, temperature: 90),
            point(at(18, 6, 0), charge: 90, cpu: 10, temperature: 50),
            point(at(18, 6, 5), charge: 88, cpu: 20, temperature: 60),
            point(at(18, 6, 10), charge: 86, cpu: 30, temperature: 55),
            point(at(18, 6, 15), charge: 87, charging: true, onCharger: true, cpu: 40, temperature: 45, plugIns: 1)]
        history.health = [ReportHealth(day: at(1, 0), capacity: 100, cycles: 412),
                          ReportHealth(day: at(17, 0), capacity: 99, cycles: 431)]
        return history
    }

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func find(_ root: NSView, _ id: String) -> NSView? { descendants(root).first { $0.accessibilityIdentifier() == id } }
    func click(_ button: NSButton?) {
        if let button, let action = button.action { _ = button.target?.perform(action, with: button) }
    }
    func choose(_ period: ReportsPeriod, in page: ReportsPageController) {
        let control = find(page.view, "reports.period") as? NSSegmentedControl
        XCTAssertNotNil(control, "The period is chosen on the page")
        control?.selectedSegment = period.rawValue
        if let control, let action = control.action { _ = control.target?.perform(action, with: control) }
    }

    // MARK: - Criterion 1: recording

    func testEveryFiveMinutesAPointSavesTheAverageUseTheHighestTemperatureAndTheLastCharge() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        XCTAssertEqual(f.timers, [300], "One point every 5 minutes")
        f.read(cpu: 10, used: 2e9, temp: 60, charge: 80)
        f.read(after: 60, cpu: 30, used: 6e9, temp: 40, charge: 78, charging: true, adapter: true)
        f.fire()
        let point = f.recorder.history.points.last
        XCTAssertEqual(f.recorder.history.points.count, 1)
        XCTAssertEqual(point?.at, f.date)
        XCTAssertEqual(point?.cpu ?? 0, 20, accuracy: 0.001, "The average of the CPU readings")
        XCTAssertEqual(point?.memory ?? 0, 25, accuracy: 0.001, "The average memory use in percent")
        XCTAssertEqual(point?.temperature, 60, "The highest temperature")
        XCTAssertEqual(point?.charge, 78, "The last charge")
        XCTAssertEqual(point?.charging, true)
        XCTAssertEqual(point?.onCharger, true)
        XCTAssertEqual(f.storage.saved?.points, f.recorder.history.points, "Saved on this Mac")
    }

    func testNoPointIsSavedWithoutANewReading() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 0)
        f.read()
        f.fire()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 1, "The second tick had no reading of its own")
    }

    func testTheSameDeliveryCountsOnce() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        func cpu(_ value: Double, acquisition: UInt64) -> MonitoringDelivery {
            let id = MetricCatalog.standard.resolve("cpu.usage")!
            let sample = MetricSample(id: id, unit: .percent, state: .available(FiniteNumber(value)!), capturedAt: 1, displayTime: f.date)!
            return MonitoringDelivery(source: .cpuFast, acquisitionID: acquisition, generation: 1, samples: [sample], details: [])!
        }
        f.recorder.receive([cpu(10, acquisition: 1)])
        f.recorder.receive([cpu(10, acquisition: 1)])
        f.recorder.receive([cpu(40, acquisition: 2)])
        f.fire()
        XCTAssertEqual(f.recorder.history.points.last?.cpu, 25, "10 and 40, with the repeated 10 counted once")
    }

    func testReadingsFromBeforeSleepDontCount() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read(cpu: 90)
        f.recorder.wake()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 0)
        f.read(cpu: 10)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.last?.cpu, 10)
    }

    func testBatteryHealthIsSavedOncePerDay() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read(capacity: 95, cycles: 300)
        f.fire()
        f.read(after: 3600, capacity: 94, cycles: 301, refreshHealth: true)
        f.fire()
        XCTAssertEqual(f.recorder.history.health, [ReportHealth(day: Self.at(18, 0), capacity: 94, cycles: 301)])
        f.date = Self.at(19, 9); f.now += 86_400
        f.read(capacity: 94, cycles: 302)
        f.fire()
        XCTAssertEqual(f.recorder.history.health.map(\.cycles), [301, 302])
        XCTAssertEqual(f.storage.saved?.health, f.recorder.history.health)
    }

    func testAHealthReadingIsNeverSavedForALaterDay() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read(capacity: 95, cycles: 300)
        f.fire()
        f.date = Self.at(19, 9); f.now += 86_400
        f.read(capacity: nil, cycles: nil)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 2)
        XCTAssertEqual(f.recorder.history.health.map(\.day), [Self.at(18, 0)], "Yesterday's reading isn't today's")
    }

    func testHealthBelongsToTheDayItWasRead() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.date = Self.at(19, 0, 1)
        let health = ["battery.health": 95.0, "battery.cycles": 300.0].map { name, value in
            MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: FakeSource.unit(MetricCatalog.standard.resolve(name)!),
                         state: .available(FiniteNumber(value)!), capturedAt: 1, displayTime: Self.at(18, 23, 59))!
        }
        let cpu = MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
                               state: .available(FiniteNumber(20)!), capturedAt: 2, displayTime: f.date)!
        f.recorder.receive([MonitoringDelivery(source: .batteryHealth, acquisitionID: 1, generation: 1, samples: health, details: [])!,
                            MonitoringDelivery(source: .cpuFast, acquisitionID: 2, generation: 1, samples: [cpu], details: [])!])
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 1)
        XCTAssertEqual(f.recorder.history.health.map(\.day), [], "Read at 23:59, so not today's health")
    }

    func testAHealthReadingBeforeMidnightIsNotSavedAfterIt() {
        let f = Fixture(); defer { f.cleanup() }
        f.date = Self.at(18, 23, 50)
        f.recorder.start()
        f.read(capacity: 95, cycles: 300)
        f.fire()
        f.read(after: 240)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.last.map { Self.calendar.startOfDay(for: $0.at) }, Self.at(19, 0))
        XCTAssertEqual(f.recorder.history.health.map(\.day), [Self.at(18, 0)], "Health isn't read again until 10 minutes later")
    }

    func testPlugInsBetweenPointsAreCounted() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read(adapter: false)
        f.read(after: 31, adapter: true)
        f.read(after: 31, adapter: false)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.last?.plugIns, 1, "Plugged in and out again within 5 minutes")
        XCTAssertEqual(f.recorder.history.points.last?.onCharger, false)
        f.read(after: 31, adapter: true)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.last?.plugIns, 1, "Plugged in since the last point")
        XCTAssertEqual(ReportsModel.summary(f.recorder.history.points).plugIns, 2)
        f.read(after: 31, adapter: true)
        f.read(after: 31, adapter: true)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.last?.plugIns, 0, "Still plugged in is not plugged in again")
    }

    func testAShortSleepOrRestartStillBreaksTheLine() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read()
        f.fire()
        f.read()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.map(\.resumed), [true, nil], "Only the first point after a start")
        f.recorder.wake()
        f.read()
        f.fire(after: 60)
        XCTAssertEqual(f.recorder.history.points.last?.resumed, true)
        XCTAssertEqual(ReportsModel.segments(f.recorder.history.points) { $0.cpu }.count, 2, "Woke 1 minute later: still a break")
        f.recorder.shutdown()
        f.recorder = f.makeRecorder()
        f.recorder.start()
        f.read()
        f.fire(after: 60)
        XCTAssertEqual(f.recorder.history.points.map(\.resumed), [true, nil, true, true])
        XCTAssertEqual(ReportsModel.segments(f.recorder.history.points) { $0.cpu }.count, 3, "Reopened 1 minute later: still a break")
    }

    func testAMacWithoutABatteryRecordsNoChargeAndNoHealth() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read(charge: nil, charging: nil, adapter: true, battery: .absent, capacity: nil, cycles: nil)
        f.fire()
        let point = f.recorder.history.points.last
        XCTAssertNotNil(point)
        XCTAssertNil(point?.charge); XCTAssertNil(point?.onCharger); XCTAssertNil(point?.charging)
        XCTAssertEqual(point?.cpu, 20)
        XCTAssertEqual(f.recorder.history.health, [])
    }

    // MARK: - Criterion 2: retention and the saved file

    func testTheHistorySurvivesReopeningAndKeepsOnlyThe30LastDays() {
        var saved = ReportsHistory()
        saved.points = [Self.point(Self.base.addingTimeInterval(-31 * 86_400)), Self.point(Self.base.addingTimeInterval(-29 * 86_400))]
        saved.health = [ReportHealth(day: Self.at(17, 0, month: 9), capacity: 99, cycles: 1),
                        ReportHealth(day: Self.at(17, 0), capacity: 98, cycles: 2)]
        let f = Fixture(saved: saved); defer { f.cleanup() }
        f.recorder.start()
        XCTAssertEqual(f.recorder.history.points.map(\.at), [Self.base.addingTimeInterval(-29 * 86_400)])
        XCTAssertEqual(f.recorder.history.health.map(\.cycles), [2])
        f.read()
        f.fire()
        XCTAssertEqual(f.storage.saved?.points.count, 2, "The old point is gone from the file too")
        f.recorder.shutdown()
        let reopened = f.makeRecorder()
        reopened.start()
        defer { reopened.shutdown() }
        XCTAssertEqual(reopened.history, f.recorder.history, "Reopening shows the same history")
    }

    func testAHistoryFromANewerVersionIsShownButNeverOverwritten() throws {
        var newer = Self.sample
        newer.version = ReportsHistory.currentVersion + 1
        let f = Fixture(saved: newer); defer { f.cleanup() }
        let before = f.storage.data
        f.recorder.start()
        XCTAssertTrue(f.recorder.readOnly)
        XCTAssertEqual(f.timers, [], "A history that is only shown isn't recorded into")
        XCTAssertEqual(f.recorder.history.points.count, newer.points.count)
        f.read()
        f.fire()
        XCTAssertThrowsError(try f.recorder.clear())
        XCTAssertEqual(f.storage.saves, 0)
        XCTAssertEqual(f.storage.data, before)
    }

    func testAnUnreadableFileIsKeptUntilClearedInSettings() throws {
        let f = Fixture(); defer { f.cleanup() }
        let unreadable = Data("not a history".utf8)
        f.storage.data = unreadable
        f.recorder.start()
        XCTAssertTrue(f.recorder.loadFailed)
        XCTAssertEqual(f.timers, [], "Nothing is recorded over a file that couldn't be read")
        f.read()
        f.fire()
        XCTAssertEqual(f.storage.data, unreadable)
        XCTAssertEqual(f.storage.saves, 0)
        let page = f.show()
        XCTAssertEqual(page.model?.note, "Couldn't read the saved history on this Mac. Clear Reports History in Settings to start again.")
        try f.recorder.clear()
        XCTAssertFalse(f.recorder.loadFailed)
        XCTAssertEqual(f.storage.saved?.points, [])
        XCTAssertEqual(f.timers, [300], "Recording starts once the history is cleared")
        f.read()
        f.fire()
        XCTAssertEqual(f.storage.saved?.points.count, 1)
    }

    func testAFailedSaveKeepsThePointAndSaysSo() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.storage.failSave = true
        f.read()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 1)
        XCTAssertTrue(f.recorder.saveFailed)
        let page = f.show()
        XCTAssertEqual(page.model?.note, "Couldn't save the history on this Mac. What's shown is kept until Haris quits.")
        f.storage.failSave = false
        f.read()
        f.fire()
        XCTAssertFalse(f.recorder.saveFailed)
        XCTAssertEqual(f.storage.saved?.points.count, 2)
    }

    func testClearRemovesEverythingAndTellsThePage() throws {
        let f = Fixture(saved: Self.sample); defer { f.cleanup() }
        f.recorder.start()
        var told = 0
        f.recorder.observe { told += 1 }
        try f.recorder.clear()
        XCTAssertEqual(f.recorder.history.points, [])
        XCTAssertEqual(f.recorder.history.health, [])
        XCTAssertEqual(f.storage.saved?.points, [])
        XCTAssertEqual(told, 1)
    }

    func testShutdownStopsRecording() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        f.read()
        f.recorder.shutdown()
        XCTAssertEqual(f.stoppedTimers, 1)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 0)
    }

    // MARK: - Calculations

    func testPeriodsFollowCalendarDays() {
        let c = Self.calendar, now = Self.base
        XCTAssertEqual(ReportsModel.range(.today, now: now, calendar: c), DateInterval(start: Self.at(18, 0), end: Self.at(19, 0)))
        XCTAssertEqual(ReportsModel.range(.yesterday, now: now, calendar: c), DateInterval(start: Self.at(17, 0), end: Self.at(18, 0)))
        XCTAssertEqual(ReportsModel.range(.week, now: now, calendar: c), DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now))
        XCTAssertEqual(ReportsModel.range(.month, now: now, calendar: c), DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now))
        let today = ReportsModel.points(Self.sample, in: ReportsModel.range(.today, now: now, calendar: c))
        XCTAssertEqual(today.map(\.at), [Self.at(18, 6, 0), Self.at(18, 6, 5), Self.at(18, 6, 10), Self.at(18, 6, 15)])
    }

    func testAGapOrAMissingReadingBreaksTheLineAndChargingIsShaded() {
        let points = [Self.point(Self.at(18, 1, 0)), Self.point(Self.at(18, 1, 5)), Self.point(Self.at(18, 1, 10)),
                      Self.point(Self.at(18, 2, 0), charging: true), Self.point(Self.at(18, 2, 5), charging: true),
                      Self.point(Self.at(18, 2, 10), charge: nil), Self.point(Self.at(18, 2, 15))]
        let segments = ReportsModel.segments(points) { $0.charge }
        XCTAssertEqual(segments.map(\.count), [3, 2, 1], "Asleep or closed between 1:10 and 2:00, no charge at 2:10")
        let slower = ReportsModel.segments(points, interval: 600) { $0.charge }
        XCTAssertEqual(slower.map(\.count), [3, 2, 1], "A missing reading breaks the line even without a gap in time")
        XCTAssertEqual(ReportsModel.chargingBands(points), [DateInterval(start: Self.at(18, 1, 55), end: Self.at(18, 2, 5))])
    }

    func testTheSummaryCountsTimeOnBatteryPlugInsTheAverageAndTheHottest() {
        let plugs = [false, false, true, true, false, true]
        let points = plugs.enumerated().map { index, on in
            Self.point(Self.at(18, 1, index * 5), onCharger: on, cpu: Double(index * 10), temperature: Double(40 + index),
                       plugIns: [nil, 0, 1, 0, nil, 1][index])
        }
        let summary = ReportsModel.summary(points)
        XCTAssertEqual(summary.onBattery, 900)
        XCTAssertEqual(summary.plugIns, 2)
        XCTAssertEqual(summary.cpuAverage ?? 0, 25, accuracy: 0.001)
        XCTAssertEqual(summary.hottest, 45)
        let noBattery = points.map { var p = $0; p.onCharger = nil; p.charge = nil; p.temperature = nil; return p }
        let none = ReportsModel.summary(noBattery)
        XCTAssertNil(none.onBattery); XCTAssertNil(none.plugIns); XCTAssertNil(none.hottest)
        XCTAssertEqual(ReportsModel.summary([]), ReportsSummary())
    }

    // MARK: - Criteria 3–5: the page

    func testThePageShowsTheChosenPeriodInTheChosenTemperatureUnit() throws {
        let f = Fixture(saved: Self.sample); defer { f.cleanup() }
        try f.useOwner()
        f.recorder.start()
        let page = f.show()
        XCTAssertEqual(page.model?.period, .today)
        XCTAssertEqual(page.model?.cards, ["15 m", "1 time", "25%", "60 °C"])
        XCTAssertEqual(page.model?.charge.map(\.count), [4])
        XCTAssertEqual(page.model?.chargingBands, [DateInterval(start: Self.at(18, 6, 10), end: Self.at(18, 6, 15))])
        XCTAssertEqual((find(page.view, "reports.card.cpu.value") as? NSTextField)?.stringValue, "25%", "Shown on the page")
        choose(.yesterday, in: page)
        XCTAssertEqual(page.model?.cards, ["10 m", "0 times", "60%", "90 °C"])
        let owner = try XCTUnwrap(f.owner)
        try owner.setTemperatureUnit(.fahrenheit, expectedRevision: owner.snapshot.revision)
        XCTAssertEqual(page.model?.cards[3], "194 °F")
        XCTAssertEqual(page.model?.temperature.first?.map(\.value), [176, 194])
    }

    func testWithNoHistoryThePageSaysSo() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        let page = f.show()
        XCTAssertEqual(page.model?.note, "No history yet. Haris records a point every 5 minutes while it runs.")
        XCTAssertEqual(page.model?.cards, ["—", "—", "—", "—"])
        XCTAssertEqual((find(page.view, "reports.note") as? NSTextField)?.isHidden, false)
        let f2 = Fixture(saved: Self.sample); defer { f2.cleanup() }
        f2.recorder.start()
        f2.date = Self.at(25, 8)
        let later = f2.show()
        XCTAssertEqual(later.model?.note, "Nothing was recorded in this period.")
    }

    func testAReadingThisMacDoesntHaveSaysNotAvailable() {
        var history = ReportsHistory()
        history.points = [Self.point(Self.at(18, 6, 0), charge: nil, charging: nil, onCharger: nil, temperature: nil),
                          Self.point(Self.at(18, 6, 5), charge: nil, charging: nil, onCharger: nil, temperature: nil)]
        let f = Fixture(saved: history); defer { f.cleanup() }
        f.recorder.start()
        let page = f.show()
        XCTAssertEqual(page.model?.cards, ["Not available", "Not available", "20%", "Not available"])
        XCTAssertEqual(page.model?.chargeNote, "Not available on this Mac")
        XCTAssertEqual(page.model?.temperatureNote, "Not available on this Mac")
        XCTAssertEqual(page.model?.healthText, "Not available on this Mac")
    }

    func testBatteryHealthShowsTheFirstAndLastOfTheLast30Days() {
        let f = Fixture(saved: Self.sample); defer { f.cleanup() }
        f.recorder.start()
        let page = f.show()
        XCTAssertEqual(page.model?.healthText, "Battery capacity 100% → 99% · Cycles 412 → 431")
        XCTAssertEqual(page.model?.health.map { $0.map(\.value) }, [[100], [99]], "The missing days separate the two readings")
        choose(.yesterday, in: page)
        XCTAssertEqual(page.model?.healthText, "Battery capacity 100% → 99% · Cycles 412 → 431", "Always the last 30 days")
    }

    func testANewPointShowsWhileThePageIsOpen() {
        let f = Fixture(); defer { f.cleanup() }
        f.recorder.start()
        let page = f.show()
        f.read(cpu: 50)
        f.fire()
        XCTAssertEqual(page.model?.cards[2], "50%")
        page.detach()
        XCTAssertEqual(f.recorder.observerCount, 0, "A closed page stops following the history")
        f.read(cpu: 10)
        f.fire()
        XCTAssertEqual(page.model?.cards[2], "50%", "A page that isn't shown isn't updated")
    }

    func testTheReportsPageSitsUnderBatteryInTheWindow() {
        let f = Fixture(); defer { f.cleanup() }
        // The composed page counts "today" on the real clock, so record a point just now.
        f.date = Date().addingTimeInterval(-2)
        f.recorder.start()
        var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: f.runtime, clock: { 0 }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        window.bindReports(f.recorder)
        window.open()
        XCTAssertEqual(WindowPage.allCases.map(\.title),
                       ["Overview", "Menu Bar", "Battery", "Reports", "Disk", "Apps", "Extensions", "Alerts", "Settings"])
        window.select(.reports)
        XCTAssertNotNil(root.flatMap { find($0, "reports.root") }, "The Reports page is shown")
        f.read(after: 0, cpu: 25)
        f.fire()
        XCTAssertEqual(window.reportsPage?.model?.cards[2], "25%")
    }

    func testSettingsClearsTheHistoryOnlyAfterConfirmation() throws {
        let f = Fixture(saved: Self.sample); defer { f.cleanup() }
        f.recorder.start()
        var asked: [String] = [], answer = false
        let settings = SettingsPageController(commands: { nil }, login: { nil },
                                              reports: { f.recorder }, confirm: { question, _ in asked.append(question); return answer })
        settings.attach()
        let text = find(settings.view, "settings.reports.text") as? NSTextField
        XCTAssertEqual(text?.stringValue, "2 days recorded on this Mac")
        let clear = find(settings.view, "settings.reports.clear") as? NSButton
        XCTAssertEqual(clear?.isEnabled, true)
        click(clear)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(f.recorder.history.points.count, 6, "Declined: nothing is removed")
        answer = true
        click(clear)
        XCTAssertEqual(f.recorder.history.points, [])
        XCTAssertEqual(text?.stringValue, "Nothing recorded yet")
        XCTAssertEqual(clear?.isEnabled, false)
    }

    func testTheAppStartsRecordingAndPassesWakeOn() throws {
        let f = Fixture(); defer { f.cleanup() }
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: f.runtime, controllers: [], reports: f.recorder)
        try app.startMonitoring()
        defer { (app.topbarCommands as? TopbarController)?.shutdown() }
        XCTAssertEqual(f.timers, [300], "Recording starts with the app")
        f.read(cpu: 90)
        app.handleWake()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.count, 0, "The app's wake reaches the recorder")
        f.read(cpu: 70)
        f.fire()
        XCTAssertEqual(f.recorder.history.points.map(\.cpu), [70])
        // A reading finished before sleep but not yet handed over arrives during wake.
        f.read(cpu: 50, handOver: false)
        app.handleWake()
        f.fire()
        XCTAssertEqual(f.recorder.history.points.map(\.cpu), [70], "A reading from before sleep doesn't count after it")
    }

    func testPeriodThenExportAreReachableWithTab() throws {
        let f = Fixture(saved: Self.sample); defer { f.cleanup() }
        f.recorder.start()
        var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: f.runtime, clock: { 0 }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        window.bindReports(f.recorder)
        window.open()
        window.select(.reports)
        let page = try XCTUnwrap(window.reportsPage)
        let period = try XCTUnwrap(find(page.view, "reports.period"))
        let export = try XCTUnwrap(find(page.view, "reports.export"), "Reports must include Export CSV in its Tab loop")
        XCTAssertTrue(page.view.firstControl === period)
        XCTAssertTrue(period.nextKeyView === export, "Export immediately follows the period")
        XCTAssertNotNil(page.view.exitKeyView)
        XCTAssertTrue(export.nextKeyView === page.view.exitKeyView, "Export returns to the window Tab loop")
    }
}

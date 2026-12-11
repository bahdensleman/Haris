import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBarPlatform
@testable import BatteryBar

/// Issue #242 / Phase 1.0. Every native primitive and persistence effect is injected.
/// The health samples below come from ModuleNativeReaders through ModuleSourceSet,
/// never from a fabricated finished battery.health reading.
final class ReportsHonestyTests: XCTestCase {
    private static let title = "Raw capacity estimate"
    private static let explanation = "Read from macOS once a day. Not Apple's official health figure."
    /// B9 US4: saved Reports points carry no source, so Reports names the figure for both.
    private static let reportsTitle = "Battery capacity"
    private static let reportsExplanation = "Apple's maximum capacity when macOS gives it, otherwise Haris's raw estimate. Read once a day."
    private static let calendar = ReportsPageTests.calendar
    private static func at(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        ReportsPageTests.at(day, hour, minute)
    }

    private final class NativeFixture {
        var data: Data?
        var present = true
        var nominal: NativeValue? = .number(4700)
        var design: NativeValue? = .number(5000)
        var nextEntry = false
        var shellCalls = 0
        var propertyReads: [String] = []
        var capture: Double = 10
        var date = ReportsHonestyTests.at(18, 12)
        lazy var reader = ModuleNativeReaders(operations: operations())
        lazy var adapters = ModuleSourceSet(clock: { self.capture }, wallClock: { self.date },
            acquire: { request, state, capture, wall, cancelled in
                self.reader.read(request, state: state, capture: capture, wall: wall, cancelled: cancelled)
            })

        init(_ primary: Any? = "94%", cycles: Any = 321) {
            var health: [String: Any] = ["sppower_battery_cycle_count": cycles, "sppower_battery_health": "Good"]
            health["sppower_battery_health_maximum_capacity"] = primary
            data = try! JSONSerialization.data(withJSONObject: ["SPPowerDataType": [
                ["_name": "spbattery_information", "sppower_battery_health_info": health]]])
        }

        private func unexpected<T>(_ name: String) -> T {
            fatalError("Unexpected native operation in synthetic capacity fixture: \(name)")
        }
        private func operations() -> NativeOperations {
            NativeOperations(
                host: { self.unexpected("host") }, releaseHost: { _ in self.unexpected("releaseHost") },
                cpuInfo: { _ in self.unexpected("cpuInfo") }, copyCPU: { _, _ in self.unexpected("copyCPU") },
                releaseCPU: { _, _ in self.unexpected("releaseCPU") }, vmInfo: { _ in self.unexpected("vmInfo") },
                loadAverage: { self.unexpected("loadAverage") }, sysctlSize: { _ in self.unexpected("sysctlSize") },
                sysctlRead: { _, _ in self.unexpected("sysctlRead") }, ioEntry: { _ in self.unexpected("ioEntry") },
                ioChildren: { _, _ in self.unexpected("ioChildren") },
                ioIterator: { name in
                    XCTAssertEqual(name, "AppleSmartBattery")
                    self.nextEntry = self.present
                    return 10
                },
                ioNext: { _ in
                    guard self.nextEntry else { return nil }
                    self.nextEntry = false
                    return 11
                }, ioIdentity: { _ in self.unexpected("ioIdentity") },
                ioProperty: { _, key in
                    self.propertyReads.append(key)
                    let value: NativeValue?
                    switch key {
                    case "NominalChargeCapacity": value = self.nominal
                    case "DesignCapacity": value = self.design
                    case "BatteryInstalled", "IsPresent": value = .number(NSNumber(value: self.present))
                    default: value = nil
                    }
                    return value.map { NativeOwnedValue(100, $0) }
                }, release: { _ in },
                powerSnapshot: { 30 }, powerList: { _ in (32, self.present ? 1 : 0) },
                powerItem: { _, _ in self.present ? 31 : nil },
                powerDescription: { _, _ in .dictionary(["Type": .string("InternalBattery"),
                    "Is Present": .number(NSNumber(value: self.present)),
                    "Current Capacity": .number(80), "Max Capacity": .number(100)]) },
                powerAdapter: { self.unexpected("powerAdapter") }, volume: { _ in self.unexpected("volume") },
                statFS: { self.unexpected("statFS") }, interfaceList: { self.unexpected("interfaceList") },
                interfaceRead: { _ in self.unexpected("interfaceRead") }, interfaceNext: { _ in self.unexpected("interfaceNext") },
                freeInterfaces: { _ in self.unexpected("freeInterfaces") }, numericAddress: { _ in self.unexpected("numericAddress") },
                scGlobal: { self.unexpected("scGlobal") }, scInterfaces: { self.unexpected("scInterfaces") },
                scInterface: { _, _ in self.unexpected("scInterface") }, hidOpen: { self.unexpected("hidOpen") },
                hidCreateClient: { _ in self.unexpected("hidCreateClient") }, hidServices: { _ in self.unexpected("hidServices") },
                hidItem: { _, _ in self.unexpected("hidItem") }, hidName: { _ in self.unexpected("hidName") },
                hidEvent: { _ in self.unexpected("hidEvent") }, hidTemperature: { _ in self.unexpected("hidTemperature") },
                hidCloseLibrary: { _ in self.unexpected("hidCloseLibrary") }, smcService: { self.unexpected("smcService") },
                smcOpen: { _ in self.unexpected("smcOpen") }, smcCall: { _, _ in self.unexpected("smcCall") },
                smcClose: { _ in self.unexpected("smcClose") },
                shell: { path, args, timeout, limit in
                    XCTAssertEqual(path, "/usr/sbin/system_profiler")
                    XCTAssertEqual(args, ["SPPowerDataType", "-json"])
                    XCTAssertEqual(timeout, 10)
                    XCTAssertEqual(limit, 1_048_576)
                    self.shellCalls += 1
                    return self.data
                })
        }
    }

    private final class RecordingFixture {
        var date = ReportsHonestyTests.at(18, 12)
        let storage = ReportsPageTests.Storage()
        let sources = SourceID.allCases.map { FakeSource($0) }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { 10 }),
                                                 startPulse: { _ in {} }, clock: { 10 })
        lazy var recorder = makeRecorder()
        private var acquisition: UInt64 = 100
        func makeRecorder() -> ReportsRecorder {
            ReportsRecorder(runtime: runtime, persistence: storage, now: { self.date },
                            calendar: ReportsHonestyTests.calendar, every: { _, _ in {} })
        }
        /// A real recorder requires a non-health point before it persists the day's health.
        func record(_ health: MonitoringDelivery? = nil) {
            acquisition += 1
            if let health { recorder.receive([health]) }
            let cpu = MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
                state: .available(FiniteNumber(20)!), capturedAt: 10, displayTime: date)!
            recorder.receive([MonitoringDelivery(source: .cpuFast, acquisitionID: acquisition, generation: 1,
                                                  samples: [cpu], details: [])!])
            recorder.record()
        }
        func close() { recorder.shutdown(); runtime.shutdown() }
    }

    /// The actual adapter validates and publishes the actual native reader's result.
    private func acquire(_ f: NativeFixture, id: UInt64 = 1) -> SourceOutcome {
        let request = RichAcquisitionRequest(source: .batteryHealth, acquisitionID: id, generation: 1,
            metrics: Set(["battery.health", "battery.cycles"].map { MetricCatalog.standard.resolve($0)! }),
            details: [.batteryHealth])!
        let done = expectation(description: "Synthetic native health delivered")
        let lock = NSLock()
        var received: SourceOutcome = .failed(.readFailed)
        let start = f.adapters.sources.first { $0.source == .batteryHealth }!.beginResult(request) { outcome in
            lock.lock(); received = outcome; lock.unlock()
            done.fulfill()
            return true
        }
        guard case .started = start else { XCTFail("Synthetic health adapter refused the request"); return received }
        wait(for: [done], timeout: 3)
        f.adapters.waitUntilReleased(.batteryHealth)
        lock.lock(); defer { lock.unlock() }
        return received
    }
    private func numeric(_ outcome: SourceOutcome, _ name: String = "battery.health") -> Double? {
        guard case .result(let result) = outcome,
              case .available(let value)? = result.samples.first(where: { $0.id.rawValue == name })?.state else { return nil }
        return value.value
    }
    private func delivery(_ f: NativeFixture, id: UInt64 = 1) throws -> MonitoringDelivery {
        let outcome = acquire(f, id: id)
        guard case .result(let result) = outcome else {
            XCTFail("Native health should publish a field-level result, got \(outcome)")
            throw FixtureError.noResult
        }
        return try XCTUnwrap(MonitoringDelivery(source: .batteryHealth, acquisitionID: id, generation: 1,
                                                samples: result.samples, details: result.details))
    }
    private enum FixtureError: Error { case noResult }

    func testPrimaryRawCapacityReachesRecordedDailyHistory() throws {
        let native = NativeFixture("94%"), f = RecordingFixture()
        defer { f.close() }
        f.recorder.start()
        let frame = try delivery(native)
        XCTAssertEqual(frame.samples.first { $0.id.rawValue == "battery.health" }?.state,
                       .available(FiniteNumber(94)!), "Primary 94% must become an available percent sample")
        XCTAssertTrue(frame.samples.allSatisfy { $0.capturedAt == 10 && $0.displayTime == native.date },
                      "Capacity and cycles preserve acquisition time through the adapter")
        f.recorder.receive([frame])
        f.recorder.record()
        XCTAssertEqual(f.storage.saves, 0, "Health alone is not a five-minute point")
        f.record()
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 94, "Native 94% must reach saved daily capacity")
        XCTAssertEqual(f.storage.saved?.health.last?.cycles, 321)
        XCTAssertEqual(f.storage.saved?.health.last?.day, Self.at(18))
        XCTAssertEqual(f.storage.saved?.points.last?.cpu, 20)
        XCTAssertEqual(native.shellCalls, 1)
    }

    func testCapacityFallbackRunsWhenPrimaryIsMissingInvalidOrReadFails() {
        let failed = NativeFixture(); failed.data = nil
        let badJSON = NativeFixture(); badJSON.data = Data("not JSON".utf8)
        let missingSection = NativeFixture(); missingSection.data = Data("{}".utf8)
        let cases: [(String, NativeFixture)] = [
            ("missing key", NativeFixture(nil)), ("invalid text", NativeFixture("94% nonsense")),
            ("Boolean primary", NativeFixture(true)), ("out-of-domain primary", NativeFixture("201%")),
            ("bounded command failure", failed), ("malformed JSON", badJSON), ("missing section", missingSection)]
        for (name, f) in cases {
            let outcome = acquire(f)
            XCTAssertEqual(numeric(outcome), 94, "\(name): nominal 4700 / design 5000 must yield 94%")
            XCTAssertTrue(f.propertyReads.contains("NominalChargeCapacity") && f.propertyReads.contains("DesignCapacity"),
                          "\(name): fallback must read the two injected capacity fields")
            if name != "bounded command failure" && name != "malformed JSON" && name != "missing section" {
                XCTAssertEqual(numeric(outcome, "battery.cycles"), 321, "\(name): valid cycles survive capacity fallback")
            }
        }
        let primary = NativeFixture("97.5%")
        XCTAssertEqual(numeric(acquire(primary)), 97.5, "A valid primary wins over the different 94% fallback")
    }

    func testInvalidCapacityNeverBecomesZeroOrClampedHealth() {
        let invalid: [Any] = ["", "bad", "94% trailing", "about 94%", "94%%", "9 4%", "94,5%", "1e2%",
                              "NaN", "Inf", "-Infinity", "0%", "-1%", "200.01%", 0, -1, 200.01, true, false, NSNull(),
                              [94], ["value": 94], String(repeating: "9", count: 200)]
        for raw in invalid {
            let f = NativeFixture(raw); f.nominal = nil; f.design = nil
            let outcome = acquire(f)
            XCTAssertNil(numeric(outcome), "Invalid primary \(raw) must stay unavailable, never zero/clamped")
            XCTAssertEqual(numeric(outcome, "battery.cycles"), 321, "Invalid primary \(raw) must not discard valid cycles")
        }
        let invalidRatios: [(String, NativeValue?, NativeValue?)] = [
            ("missing nominal", nil, .number(5000)), ("missing design", .number(4700), nil),
            ("zero design", .number(4700), .number(0)), ("negative design", .number(4700), .number(-5000)),
            ("zero nominal", .number(0), .number(5000)), ("negative nominal", .number(-1), .number(5000)),
            ("Boolean nominal", .number(NSNumber(value: true)), .number(5000)),
            ("Boolean design", .number(1), .number(NSNumber(value: true))),
            ("text nominal", .string("4700"), .number(5000)), ("text design", .number(4700), .string("5000")),
            ("NaN", .number(NSNumber(value: Double.nan)), .number(5000)),
            ("infinite design", .number(4700), .number(NSNumber(value: Double.infinity))),
            ("infinite nominal", .number(NSNumber(value: Double.infinity)), .number(5000)),
            ("overflow", .number(NSNumber(value: Double.greatestFiniteMagnitude)), .number(0.001)),
            ("above 200", .number(10001), .number(5000))]
        for (name, nominal, design) in invalidRatios {
            let f = NativeFixture(nil); f.nominal = nominal; f.design = design
            let outcome = acquire(f)
            XCTAssertNil(numeric(outcome), "\(name): invalid ratio must stay unavailable, never zero/clamped")
            XCTAssertEqual(numeric(outcome, "battery.cycles"), 321, "\(name): cycles remain independent")
        }
        let absent = NativeFixture(nil); absent.present = false
        absent.data = Data("{\"SPPowerDataType\":[]}".utf8)
        let outcome = acquire(absent)
        XCTAssertNil(numeric(outcome), "No battery must not invent capacity from fallback fields")
        XCTAssertNil(numeric(outcome, "battery.cycles"), "No battery must not invent cycles")
        // Positive controls make unsupported-for-everything and clamping fail this test too.
        XCTAssertEqual(numeric(acquire(NativeFixture("125%"))), 125, "A valid estimate over 100 is not clamped")
        let ratio = NativeFixture(nil); ratio.nominal = .number(10000)
        XCTAssertEqual(numeric(acquire(ratio)), 200, "The inclusive upper bound is not clamped")
    }

    func testStrictDecimalPrimaryDomainAndIndependentInvalidCycles() {
        for (raw, expected) in [("0.01%", 0.01), ("94.5", 94.5), ("100%", 100), ("200%", 200)] {
            let f = NativeFixture(raw, cycles: true); f.nominal = nil; f.design = nil
            let outcome = acquire(f)
            XCTAssertEqual(numeric(outcome), expected, "Strict decimal \(raw) is accepted without clamping")
            XCTAssertNil(numeric(outcome, "battery.cycles"), "Invalid cycles must not poison valid capacity")
        }
        XCTAssertEqual(numeric(acquire(NativeFixture(94.5))), 94.5, "A validated numeric JSON value is accepted")
    }

    func testNativeCapacityHonoursDayFreshnessAndReload() throws {
        let f = RecordingFixture(); defer { f.close() }
        // Real v1 JSON omits capacity rather than encoding a manufactured zero.
        f.storage.data = Data("{\"version\":1,\"points\":[],\"health\":[{\"day\":\(Self.at(17).timeIntervalSinceReferenceDate),\"cycles\":320}]}".utf8)
        f.date = Self.at(18, 23, 50)
        f.recorder.start()
        XCTAssertNil(f.recorder.history.health.first?.capacity, "Legacy omitted capacity stays nil")
        XCTAssertEqual(f.recorder.history.health.first?.cycles, 320, "The v1 row without a capacity remains readable")
        let first = NativeFixture("94%"); first.date = f.date
        f.record(try delivery(first, id: 1))
        let latest = NativeFixture("93.5%", cycles: 322); latest.date = Self.at(18, 23, 55)
        f.date = latest.date
        f.record(try delivery(latest, id: 2))
        XCTAssertEqual(f.recorder.history.health.filter { $0.day == Self.at(18) }.count, 1)
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 93.5, "Latest valid reading replaces the same day's capacity")
        let badSameDay = NativeFixture("bad", cycles: 322)
        badSameDay.nominal = nil; badSameDay.design = nil; badSameDay.date = Self.at(18, 23, 56)
        f.date = badSameDay.date; f.record(try delivery(badSameDay, id: 3))
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 93.5,
                       "A later invalid capacity must not erase today's latest valid estimate")
        // Stale state retains its old sample value/time; it is not a new valid reading.
        let old = try delivery(first, id: 4)
        let staleSamples = old.samples.map { sample -> MetricSample in
            let state: SampleState
            if case .available(let value) = sample.state { state = .stale(value) }
            else { state = sample.state }
            return MetricSample(id: sample.id, unit: sample.unit, state: state,
                                capturedAt: sample.capturedAt, displayTime: sample.displayTime)!
        }
        f.record(MonitoringDelivery(source: .batteryHealth, acquisitionID: 4, generation: 1,
                                    samples: staleSamples, details: old.details)!)
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 93.5, "A stale delivery cannot replace the latest valid capacity")
        f.date = Self.at(19, 0, 1)
        let delayed = NativeFixture("92%"); delayed.date = Self.at(18, 23, 59)
        f.record(try delivery(delayed, id: 5))
        XCTAssertFalse(f.recorder.history.health.contains { $0.day == Self.at(19) }, "Yesterday's acquisition is not today's reading")
        f.date = Self.at(19, 12)
        let invalid = NativeFixture("bad", cycles: NSNull()); invalid.nominal = nil; invalid.design = nil; invalid.date = f.date
        f.record(try delivery(invalid, id: 6))
        f.date = Self.at(20, 12); f.record()
        XCTAssertFalse(f.recorder.history.health.contains { $0.day == Self.at(19) || $0.day == Self.at(20) },
                       "Invalid and missing days are not backfilled")
        let next = NativeFixture("92%", cycles: 323); next.date = Self.at(21, 12)
        f.date = next.date; f.record(try delivery(next, id: 7))
        f.recorder.shutdown(); f.recorder = f.makeRecorder(); f.recorder.start()
        XCTAssertEqual(f.storage.saved?.version, 1, "No history schema migration")
        XCTAssertEqual(f.recorder.history.health.map(\.day), [Self.at(17), Self.at(18), Self.at(21)],
                       "Reopening keeps the legacy row and only the days actually measured")
        XCTAssertNil(f.recorder.history.health.first { $0.day == Self.at(17) }?.capacity)
        XCTAssertEqual(f.recorder.history.health.first { $0.day == Self.at(17) }?.cycles, 320)
        XCTAssertEqual(f.recorder.history.health.first { $0.day == Self.at(18) }?.capacity, 93.5)
        XCTAssertEqual(f.recorder.history.health.first { $0.day == Self.at(21) }?.capacity, 92, "Reopening preserves native capacity")
        XCTAssertEqual(f.recorder.history.health.first { $0.day == Self.at(21) }?.cycles, 323)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func text(_ root: NSView, _ id: String) -> String? {
        (descendants(root).first { $0.accessibilityIdentifier() == id } as? NSTextField)?.stringValue
    }
    private final class NoReadDriver: ModuleDriving {
        func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] { XCTFail("Presentation must not acquire"); return [] }
        func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] { XCTFail("Presentation must not acquire"); return [] }
    }

    func testRawEstimateLabelAndFallbackAgreeAcrossCapacitySurfaces() throws {
        for (name, native, expected) in [("primary", NativeFixture("94%"), "94%"),
                                          ("fallback", NativeFixture(nil), "94%"),
                                          ("invalid", NativeFixture("not a percent"), "Not available")] {
            if name == "invalid" { native.nominal = nil; native.design = nil }
            let frames = [try delivery(native)]
            let f = RecordingFixture(); defer { f.close() }
            f.recorder.start(); f.record(frames[0])
            let battery = BatteryView()
            battery.render(BatteryPageContent.make(battery: frames, sensors: [], unit: .celsius, formatTime: { _ in "12:00" }))
            // B9 US2: the Battery page names the row by the figure's source (Apple's figure, our estimate, or none).
            let pageTitle = name == "fallback" ? Self.title : "Maximum Capacity"
            let pageExplanation: String? = name == "primary" ? "Apple's figure, read from macOS once a day." : name == "fallback" ? Self.explanation : nil
            XCTAssertEqual(text(battery, "battery.health.capacity.label"), pageTitle, "\(name): Battery capacity label")
            let batteryLabels = descendants(battery).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
            if let pageExplanation { XCTAssertTrue(batteryLabels.contains(pageExplanation), "\(name): Battery explanation matches the source") }
            else { XCTAssertFalse(batteryLabels.contains { $0.contains("once a day") }, "\(name): no explanation without a figure") }
            if name != "primary" { XCTAssertFalse(batteryLabels.joined(separator: " ").lowercased().contains("apple's figure"), "\(name): only macOS's figure is called Apple's") }
            XCTAssertEqual(text(battery, "battery.health.capacity"), expected, "\(name): Battery capacity value")
            let overview = OverviewController(runtime: f.runtime, clock: { 10 }, specs: { DeviceSpecs() }, timeZone: Self.calendar.timeZone)
            overview.attach(); defer { overview.detach() }
            overview.receive(category: .battery, frames: frames)
            XCTAssertEqual(text(overview.view, "overview.battery.health.label"), pageTitle, "\(name): Overview names the row by its source")
            if name == "invalid" {
                if case .unavailable = overview.display.batteryMaximumCapacity {} else { XCTFail("Invalid raw text must be unavailable in Overview") }
            } else {
                XCTAssertEqual(text(overview.view, "overview.battery.health"), expected, "\(name): Overview capacity value")
            }
            let menu = BatteryModule(driver: NoReadDriver()).render(frames)
            XCTAssertTrue(menu.menuRows.contains { $0.hasPrefix(pageTitle + "\t") }, "\(name): the menu names the row by its source")
            XCTAssertEqual(menu.menuRows.contains(Self.explanation), name == "fallback", "\(name): the estimate line only for Haris's figure")
            if name == "invalid" {
                XCTAssertFalse(menu.menuRows.contains { $0.contains("not a percent") }, "Invalid native text is not a menu capacity")
            } else {
                XCTAssertTrue(menu.barText.contains("Health \(expected) · "), "\(name): the icon's tooltip and pages agree on capacity: \(menu.barText)")
            }
            let page = ReportsPageController(recorder: { f.recorder }, commands: { nil }, now: { f.date }, calendar: Self.calendar)
            page.attach(); defer { page.detach() }
            let reportCard = try XCTUnwrap(descendants(page.view).first { $0.accessibilityIdentifier() == "reports.card.health" })
            // B9 US4: Reports names "Battery capacity" for both sources; Overview follows the source (checked above).
            let overviewLabels = descendants(overview.view).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(overviewLabels.contains { $0.stringValue == Self.explanation }, name == "fallback",
                           "\(name): Overview explains only Haris's own figure as an estimate")
            for (surface, root) in [("Reports", reportCard), ("Overview", overview.view as NSView)] {
                let labels = descendants(root).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
                if surface == "Reports" {
                    XCTAssertTrue(labels.contains { $0.stringValue == Self.reportsTitle }, "Reports: the capacity title is visible")
                    XCTAssertTrue(labels.contains { $0.stringValue == Self.reportsExplanation }, "Reports: its explanation is always visible")
                }
                let claims = labels.map(\.stringValue).joined(separator: " ").lowercased()
                for forbidden in ["apple's figure", "guaranteed battery health", "remaining lifetime"] {
                    XCTAssertFalse(claims.contains(forbidden), "\(surface): no \(forbidden) claim")
                }
            }
            // Semantic reading order, not a coordinate/screen snapshot assertion.
            let reportLabels = descendants(reportCard).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
            if let titleIndex = reportLabels.firstIndex(where: { $0.stringValue == Self.reportsTitle }) {
                XCTAssertEqual(reportLabels.dropFirst(titleIndex + 1).first?.stringValue, Self.reportsExplanation,
                               "Reports explanation immediately follows the capacity title")
            }
            if name != "invalid" {
                XCTAssertTrue(page.model?.healthText.hasPrefix(Self.reportsTitle + " ") == true, "Reports summary names the battery capacity")
                XCTAssertEqual(page.model?.health.flatMap { $0 }.last?.value, 94, "Reports plots the same primary/fallback capacity")
            } else {
                XCTAssertTrue(page.model?.health.isEmpty == true, "Invalid capacity has no plotted value")
            }
        }
    }

    func testHealthChartDoesNotJoinMissingOrNilCapacityDays() throws {
        let f = RecordingFixture(); defer { f.close() }
        var history = ReportsHistory()
        history.health = [ReportHealth(day: Self.at(12), capacity: 98, cycles: 310),
                          ReportHealth(day: Self.at(13), capacity: 97, cycles: 311),
                          ReportHealth(day: Self.at(15), capacity: 96, cycles: 312),
                          ReportHealth(day: Self.at(16), capacity: nil, cycles: 313),
                          ReportHealth(day: Self.at(17), capacity: 94, cycles: 314),
                          ReportHealth(day: Self.at(18), capacity: 93, cycles: 315)]
        f.storage.data = try JSONEncoder().encode(history)
        f.recorder.start()
        let model = ReportsPageController.model(f.recorder, period: .today, unit: .celsius, now: f.date, calendar: Self.calendar)
        XCTAssertEqual(model.health.count, 3, "Missing day 14 and nil-capacity day 16 must each break the line")
        XCTAssertEqual(model.health.map { $0.map(\.value) }, [[98, 97], [96], [94, 93]], "Only consecutive measured days connect")
        let view = ReportsView(); view.apply(model)
        let chart = try XCTUnwrap(descendants(view).first { $0.accessibilityIdentifier() == "reports.chart.health" } as? ReportsChartView)
        XCTAssertEqual(chart.lines.first?.samples.count, 3, "The rendered chart receives the gaps")
    }

    // Generated display text: at most two decimals, trailing zeros trimmed, no
    // exponent. Positive estimates below 0.01% display as "<0.01%", never zero.
    // Primary text stays verbatim; numeric samples, v1 storage and plots stay exact.
    private func assertCapacityDisplay(_ native: NativeFixture, exact: Double, displayed: String,
                                       reportText: String? = nil, file: StaticString = #filePath,
                                       line: UInt = #line) throws {
        let frame = try delivery(native)
        let sample = try XCTUnwrap(frame.samples.first { $0.id.rawValue == "battery.health" }, file: file, line: line)
        guard case .available(let number) = sample.state else {
            XCTFail("Valid capacity must remain available", file: file, line: line)
            return
        }
        XCTAssertEqual(number.value.bitPattern, exact.bitPattern, "Sampling preserves the exact Double", file: file, line: line)
        let detail = try XCTUnwrap(frame.details.first { $0.kind == .batteryHealth }, file: file, line: line)
        guard case .available(.batteryHealth(let health)) = detail.state else {
            XCTFail("Valid capacity must publish its native detail", file: file, line: line)
            return
        }
        XCTAssertEqual(health.capacityEstimateText, displayed, "Native capacity display follows the decimal rule", file: file, line: line)
        let f = RecordingFixture(); defer { f.close() }
        f.recorder.start(); f.record(frame)
        XCTAssertEqual(f.storage.saved?.health.last?.capacity?.bitPattern, exact.bitPattern,
                       "v1 storage preserves the exact Double", file: file, line: line)
        let battery = BatteryView()
        battery.render(BatteryPageContent.make(battery: [frame], sensors: [], unit: .celsius, formatTime: { _ in "12:00" }))
        XCTAssertEqual(text(battery, "battery.health.capacity"), displayed, "Battery displays the valid estimate", file: file, line: line)
        let overview = OverviewController(runtime: f.runtime, clock: { 10 }, specs: { DeviceSpecs() }, timeZone: Self.calendar.timeZone)
        overview.attach(); defer { overview.detach() }
        overview.receive(category: .battery, frames: [frame])
        XCTAssertEqual(text(overview.view, "overview.battery.health"), displayed, "Overview agrees with Battery", file: file, line: line)
        let menu = BatteryModule(driver: NoReadDriver()).render([frame])
        XCTAssertTrue(menu.barText.contains("Health \(displayed) · "), "The icon's tooltip agrees with Battery: \(menu.barText)", file: file, line: line)
        let capacityRow = menu.menuRows.first { $0.hasPrefix("Maximum Capacity\t") || $0.hasPrefix(Self.title + "\t") }
        XCTAssertTrue(capacityRow?.contains(displayed) == true,
                      "Menu capacity row must contain \(displayed); got \(capacityRow ?? "missing")", file: file, line: line)
        let page = ReportsPageController(recorder: { f.recorder }, commands: { nil }, now: { f.date }, calendar: Self.calendar)
        page.attach(); defer { page.detach() }
        XCTAssertEqual(page.model?.health.flatMap { $0 }.last?.value.bitPattern, exact.bitPattern,
                       "Reports plots the exact estimate, not its display approximation", file: file, line: line)
        let summary = text(page.view, "reports.health.text")
        let expected = Self.reportsTitle + " " + (reportText ?? displayed)
        XCTAssertTrue(summary?.contains(expected) == true,
                      "Reports summary must contain \(expected); got \(summary ?? "missing")", file: file, line: line)
    }

    func testGeneratedCapacityDisplayRoundsAndTrimsWithoutChangingSampleOrHistory() throws {
        for (nominal, displayed) in [(4723.0, "94.46%"), (4725.0, "94.5%"), (4700.0, "94%")] {
            let exact = nominal / 5000 * 100
            let fallback = NativeFixture(nil)
            fallback.nominal = .number(NSNumber(value: nominal)); fallback.design = .number(5000)
            try assertCapacityDisplay(fallback, exact: exact, displayed: displayed)
            // Numeric profiler values and IOKit ratios share the display rule.
            try assertCapacityDisplay(NativeFixture(exact), exact: exact, displayed: displayed)
        }
    }

    func testTinyGeneratedCapacityRemainsVisibleAcrossSurfaces() throws {
        let fallback = NativeFixture(nil)
        fallback.nominal = .number(1); fallback.design = .number(10_000_000)
        try assertCapacityDisplay(fallback, exact: 1.0 / 10_000_000 * 100, displayed: "<0.01%")
        try assertCapacityDisplay(NativeFixture(0.00001), exact: 0.00001, displayed: "<0.01%")
    }

    func testPrimaryCapacityTextKeepsItsOriginalDisplay() throws {
        for raw in ["94%", "94.00%"] {
            try assertCapacityDisplay(NativeFixture(raw), exact: 94, displayed: raw, reportText: "94%")
        }
    }

    func testFutureAvailableHealthDoesNotReplaceTodaysNewerValue() throws {
        let f = RecordingFixture(); defer { f.close() }
        f.recorder.start(); f.record(try delivery(NativeFixture("94%", cycles: 321)))
        f.date = Self.at(18, 12, 5)
        let future = NativeFixture("80%", cycles: 999); future.date = Self.at(18, 12, 10)
        let frame = try delivery(future, id: 2)
        XCTAssertEqual(frame.samples.first { $0.id.rawValue == "battery.health" }?.state, .available(FiniteNumber(80)!))
        f.record(frame)
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 94, "Future-dated available capacity cannot replace today's accepted value")
        XCTAssertEqual(f.storage.saved?.health.last?.cycles, 321, "Future-dated cycles cannot replace today's accepted count")
        XCTAssertEqual(f.storage.saved?.health.count, 1)
    }

    func testOlderAvailableHealthDoesNotReplaceTodaysNewerValue() throws {
        let f = RecordingFixture(); defer { f.close() }
        f.recorder.start(); f.record(try delivery(NativeFixture("94%", cycles: 321)))
        f.date = Self.at(18, 12, 5)
        let older = NativeFixture("98%", cycles: 320); older.date = Self.at(18, 11, 55)
        let frame = try delivery(older, id: 2)
        XCTAssertEqual(frame.samples.first { $0.id.rawValue == "battery.health" }?.state, .available(FiniteNumber(98)!))
        f.record(frame)
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 94, "Older available capacity cannot replace a newer acquisition")
        XCTAssertEqual(f.storage.saved?.health.last?.cycles, 321, "Older available cycles cannot replace a newer acquisition")
        XCTAssertEqual(f.storage.saved?.health.count, 1)
    }

    func testReloadedV1CapacitySurvivesNewCyclesOnly() throws {
        let f = RecordingFixture(); defer { f.close() }
        f.recorder.start(); f.record(try delivery(NativeFixture("94%", cycles: 321)))
        f.recorder.shutdown(); f.recorder = f.makeRecorder(); f.recorder.start()
        XCTAssertEqual(f.recorder.history.version, 1)
        XCTAssertEqual(f.recorder.history.health.last?.capacity, 94)
        f.date = Self.at(18, 12, 5)
        let cyclesOnly = NativeFixture(nil, cycles: 322)
        cyclesOnly.nominal = nil; cyclesOnly.design = nil; cyclesOnly.date = f.date
        f.record(try delivery(cyclesOnly, id: 2))
        XCTAssertEqual(f.storage.saved?.version, 1)
        XCTAssertEqual(f.storage.saved?.health.count, 1, "Same-day merge updates the saved row")
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 94, "New cycles retain capacity loaded from v1")
        XCTAssertEqual(f.storage.saved?.health.last?.cycles, 322, "New valid cycles are merged after reload")
    }

    func testReloadedV1CyclesSurviveNewCapacityOnly() throws {
        let f = RecordingFixture(); defer { f.close() }
        f.recorder.start(); f.record(try delivery(NativeFixture("94%", cycles: 321)))
        f.recorder.shutdown(); f.recorder = f.makeRecorder(); f.recorder.start()
        XCTAssertEqual(f.recorder.history.version, 1)
        XCTAssertEqual(f.recorder.history.health.last?.cycles, 321)
        f.date = Self.at(18, 12, 5)
        let capacityOnly = NativeFixture("93.5%", cycles: NSNull()); capacityOnly.date = f.date
        f.record(try delivery(capacityOnly, id: 2))
        XCTAssertEqual(f.storage.saved?.version, 1)
        XCTAssertEqual(f.storage.saved?.health.count, 1, "Same-day merge updates the saved row")
        XCTAssertEqual(f.storage.saved?.health.last?.capacity, 93.5, "New valid capacity is merged after reload")
        XCTAssertEqual(f.storage.saved?.health.last?.cycles, 321, "New capacity retains cycles loaded from v1")
    }
}

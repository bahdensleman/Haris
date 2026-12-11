import AppKit
import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// T029 prospective tests. All sources, histories, clocks and delivery queues are synthetic.
final class OverviewControllerTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 1234)
    private func sample(_ name: String, _ value: Double = 25, unit: MetricUnit = .percent,
                        at: Double = 10, state: SampleState? = nil) -> MetricSample {
        MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: unit,
                     state: state ?? .available(FiniteNumber(value)!), capturedAt: at, displayTime: wall)!
    }
    private func frame(_ source: SourceID, _ samples: [MetricSample] = [], details: [DetailSample] = [],
                       id: UInt64 = 1, generation: UInt64 = 0) -> MonitoringDelivery {
        MonitoringDelivery(source: source, acquisitionID: id, generation: generation, samples: samples, details: details)!
    }
    private func detail(_ payload: ModuleDetail, at: Double = 10, stale: Bool = false,
                        completeness: DetailCompleteness = .complete) -> DetailSample {
        let kind: DetailKind
        switch payload {
        case .cpu: kind = .cpu
        case .gpu: kind = .gpu
        case .memory: kind = .memory
        case .diskCapacity: kind = .diskCapacity
        case .networkTraffic: kind = .networkTraffic
        case .networkInterface: kind = .networkInterface
        case .sensors: kind = .sensors
        case .batteryCharge: kind = .batteryCharge
        case .batteryHealth: kind = .batteryHealth
        case .processes: kind = .processes
        case .diskActivity: kind = .diskActivity
        }
        return DetailSample(kind: kind, state: stale ? .stale(payload) : .available(payload),
                     capturedAt: at, displayTime: wall, completeness: completeness)!
    }
    private typealias Source = FakeSource
    private final class Fixture {
        var now: Double = 10
        var queued: [() -> Void] = []
        var pulseStarts = 0, pulseStops = 0
        var onStart: (() -> Void)?
        let sources = SourceID.allCases.map(Source.init)
        let history = HistoryBuffer()
        lazy var service = MonitoringService(sources: sources, clock: { self.now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in
            self.pulseStarts += 1; self.onStart?()
            return { self.pulseStops += 1 }
        }, clock: { self.now }, history: history)
        func controller(navigate: @escaping (WindowPage) -> Void = { _ in }) -> OverviewController {
            OverviewController(runtime: runtime, clock: { self.now },
                               deliverOnMain: { self.queued.append($0) }, navigate: navigate)
        }
        func flush() { let work = queued; queued.removeAll(); work.forEach { $0() } }
        func requests(_ source: SourceID) -> Int { service.diagnostics(source).requests }
        func source(_ id: SourceID) -> Source { sources.first { $0.source == id }! }
    }
    private func cpuResult(_ value: Double = 25) -> MonitoringResult {
        let payload = CPUDetail(userPercent: FiniteNumber(value)!, systemPercent: FiniteNumber(0)!, idlePercent: FiniteNumber(100-value)!, loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!
        return MonitoringResult(samples: [sample("cpu.usage", value)], details: [detail(.cpu(payload))])!
    }
    private func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }
    private func graphs(_ c: OverviewController) -> [SparklineView] { allViews(c.view).compactMap { $0 as? SparklineView } }
    private func graph(_ c: OverviewController, _ name: String) -> SparklineView? {
        graphs(c).first { $0.accessibilityIdentifier() == "overview.sparkline.\(name)" }
    }
    /// A page subscribed to Network waits for its first connection read (Issue #439), hence `.measuring`.
    private func expected(_ readings: [String: OverviewReading], status: OverviewLiveStatus,
                          disk: OverviewDiskReading = .unavailable(.missingSource),
                          returnRefresh: ReturnRefreshState = .idle,
                          connection: OverviewConnection = .measuring) -> OverviewDisplay {
        let absent = OverviewReading.unavailable(.missingSource)
        return OverviewDisplay(liveStatus: status, cpu: readings["cpu"] ?? absent, gpu: readings["gpu"] ?? absent,
            memory: readings["memory"] ?? absent, temperature: readings["temperature"] ?? absent,
            fanRPM: readings["fan"] ?? absent, download: readings["download"] ?? absent, upload: readings["upload"] ?? absent,
            batteryCharge: readings["charge"] ?? absent, batteryHealth: readings["health"] ?? absent,
            batteryCycles: readings["cycles"] ?? absent, batteryTemperature: readings["batteryTemperature"] ?? absent,
            disk: disk, returnRefresh: returnRefresh, connection: connection)
    }
    private func reading(_ value: Double, stale: Bool = false) -> OverviewReading {
        .value(value, displayTime: wall, isStale: stale)
    }


    func testRetainedRefreshHiddenMenuControllerReturnKeepsNumberAndOriginalTimeThenAges() {
        let f = Fixture(); let c = f.controller()
        var releasedProcesses = 0
        func releaseProcessLease() {
            let source = f.source(.processDetail)
            while releasedProcesses < source.terminals.count {
                let terminal = source.terminals[releasedProcesses]; releasedProcesses += 1
                let missing = DetailSample(kind: .processes, state: .unavailable(.unsupported),
                    capturedAt: f.now, displayTime: wall, completeness: .complete)!
                _ = terminal(MonitoringResult(samples: [], details: [missing])!)
            }
        }
        c.attach(); f.runtime.pulse()
        XCTAssertEqual(f.source(.cpuFast).terminals.first?(cpuResult(42)), true)
        f.runtime.pulse(); releaseProcessLease(); f.runtime.pulse(); f.flush(); XCTAssertEqual(c.display.cpu, reading(42))
        c.detach(); XCTAssertEqual(f.requests(.cpuFast), 0)
        f.now = 11; c.attach(); f.flush()
        XCTAssertEqual(c.display.cpu, reading(42), "REACHED actual detach/attach with no menu donor")
        let starts = f.source(.cpuFast).starts
        c.attach(); f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.source(.cpuFast).starts, starts, "duplicate attach cannot force a physical read")
        f.now = 15; f.runtime.pulse(); f.flush()
        let measuring = MonitoringResult(samples: [sample("cpu.usage", at: 15, state: .measuring)], details: [DetailSample(kind: .cpu, state: .measuring, capturedAt: 15, displayTime: wall, completeness: .complete)!])!
        XCTAssertEqual(f.source(.cpuFast).terminals.last?(measuring), true)
        f.runtime.pulse(); releaseProcessLease(); f.runtime.pulse(); f.flush()
        XCTAssertEqual(c.display.cpu, reading(42, stale: true), "measuring receipt must retain original wall time and reproject age")
        if let request = f.source(.cpuFast).requests.last {
            c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", 99, at: 14)],
                id: request.acquisitionID, generation: request.generation)])
            f.flush()
            XCTAssertEqual(c.display.cpu, reading(42, stale: true), "older than genuine measuring cursor must not replace fallback")
        } else { XCTFail("measuring receipt fixture must have a real request") }
        f.now = 17; f.runtime.pulse()
        let available = MonitoringResult(samples: [sample("cpu.usage", 55, at: 17)], details: cpuResult(55).details.map { DetailSample(kind: $0.kind, state: $0.state, capturedAt: 17, displayTime: wall, completeness: .complete)! })!
        XCTAssertEqual(f.source(.cpuFast).terminals.last?(available), true)
        f.runtime.pulse(); releaseProcessLease(); f.runtime.pulse(); f.flush(); XCTAssertEqual(c.display.cpu, reading(55))
        f.now = 19; f.runtime.pulse()
        let failed = MonitoringResult(samples: [sample("cpu.usage", at: 19, state: .unavailable(.missingSource))], details: [DetailSample(kind: .cpu, state: .unavailable(.missingSource), capturedAt: 19, displayTime: wall, completeness: .complete)!])!
        XCTAssertEqual(f.source(.cpuFast).terminals.last?(failed), true)
        f.runtime.pulse(); f.flush()
        XCTAssertEqual(c.display.cpu, .unavailable(.missingSource), "actual accepted failure clears prior retained slot")
        c.detach(); f.runtime.shutdown()
    }


    private func completionSensors(at: Double = 10, battery: Double? = 30) -> MonitoringResult {
        let payload = SensorsDetail(hidCapability: .available, cpuMaximum: FiniteNumber(65),
            cpuAverage: FiniteNumber(60), ssd: FiniteNumber(40), battery: battery.map { FiniteNumber($0)! }, fans: [])!
        return MonitoringResult(samples: [sample("sensors.temperature", 65, unit: .celsius, at: at),
            sample("sensors.fan-speed", 0, unit: .count, at: at)], details: [detail(.sensors(payload), at: at)])!
    }
    private func completionMeasuringCPU(at: Double) -> MonitoringResult {
        MonitoringResult(samples: [sample("cpu.usage", at: at, state: .measuring)], details: [
            DetailSample(kind: .cpu, state: .measuring, capturedAt: at, displayTime: wall, completeness: .complete)!])!
    }
    private func completionReleaseProcesses(_ f: Fixture, cursor: inout Int) {
        let source = f.source(.processDetail)
        while cursor < source.terminals.count {
            let terminal = source.terminals[cursor]; cursor += 1
            let missing = DetailSample(kind: .processes, state: .unavailable(.unsupported),
                capturedAt: f.now, displayTime: wall, completeness: .complete)!
            XCTAssertEqual(terminal(MonitoringResult(samples: [], details: [missing])!), true)
        }
    }
    func testRetainedRefreshBatteryControllerWithoutMenuReturnsAllFieldsThenStaleAndMissingAreTruthful() {
        let f = Fixture(); let c = f.controller(); c.attach(); f.runtime.pulse()
        XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge()), true)
        XCTAssertEqual(f.source(.sensors).terminals.last?(completionSensors()), true)
        f.runtime.pulse()
        XCTAssertEqual(f.source(.batteryHealth).terminals.last?(returnHealth()), true)
        f.runtime.pulse(); f.flush()
        XCTAssertEqual(c.display.batteryCharge, reading(50)); XCTAssertEqual(c.display.batteryCycles, reading(75))
        XCTAssertEqual(c.display.batteryTemperature, reading(30))
        c.detach(); XCTAssertEqual(f.requests(.batteryCharge), 0); XCTAssertEqual(f.requests(.sensors), 0)
        f.now = 11; c.attach(); f.flush()
        XCTAssertEqual(c.display.batteryCharge, reading(50), "existing attach pipeline, no living menu donor")
        XCTAssertEqual(c.display.batteryCycles, reading(75))
        XCTAssertEqual(c.display.batteryMaximumCapacity, .value("91%", displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.batteryHealth, reading(91))
        XCTAssertEqual(c.display.batteryTemperature, reading(30))
        f.now = 71; f.runtime.pulse()
        let chargeMeasuring = MonitoringResult(samples: [sample("battery.charge", at: 71, state: .measuring)],
            details: [DetailSample(kind: .batteryCharge, state: .measuring, capturedAt: 71, displayTime: wall, completeness: .complete)!])!
        XCTAssertEqual(f.source(.batteryCharge).terminals.last?(chargeMeasuring), true)
        XCTAssertEqual(f.source(.sensors).terminals.last?(completionSensors(at: 71, battery: nil)), true)
        f.runtime.pulse(); f.flush()
        XCTAssertEqual(c.display.batteryCharge, reading(50, stale: true), "fallback age uses original capture and wall time")
        XCTAssertEqual(c.display.batteryTemperature, .unavailable(.missingSource), "new complete sensor detail with missing battery clears that slot")
        XCTAssertEqual(c.display.batteryCycles, reading(75)); c.detach(); f.runtime.shutdown()
    }

    func testRetainedRefreshDetachReattachPendingReadKeepsOnePhysicalStartAndRejectsOldQueuedSpinner() {
        let f = Fixture(); let donor = f.runtime.subscribe(category: .cpu) { _ in }!
        f.runtime.pulse(); XCTAssertEqual(f.source(.cpuFast).starts, 1)
        let c = f.controller(); var oldDelivery: [(NSView) -> Void] = []
        c.attach(deliver: { oldDelivery.append($0) }); f.flush()
        XCTAssertFalse(oldDelivery.isEmpty, "old controller work really passed first guard")
        c.detach(); c.attach(); f.flush(); f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.source(.cpuFast).starts, 1, "living donor retains compatible physical pending operation")
        XCTAssertEqual(c.display.returnRefresh, .refreshing, "new attachment owns its own awaiting ticket")
        let current = c.display.returnRefresh
        oldDelivery.forEach { $0(NSView()) }; f.flush()
        XCTAssertEqual(c.display.returnRefresh, current, "old ticket/delivery callback cannot stop new spinner")
        XCTAssertEqual(f.source(.cpuFast).terminals.last?(cpuResult(42)), true)
        f.runtime.pulse(); f.flush(); XCTAssertEqual(c.display.cpu, reading(42))
        c.detach(); f.runtime.unsubscribe(donor); f.runtime.shutdown()
    }

    func testRetainedRefreshReentrantScopedClearWithDormantFallbackAndQueuedPullPreservesBattery() {
        let f = Fixture(); let menu = acceptReturnBattery(f); f.runtime.unsubscribe(menu)
        let seed = f.runtime.subscribe(category: .cpu) { _ in }!
        f.runtime.pulse(); XCTAssertEqual(f.source(.cpuFast).terminals.last?(cpuResult(42)), true)
        f.runtime.pulse(); f.runtime.unsubscribe(seed)
        f.now = 11
        let c = f.controller(); var pending: [(NSView) -> Void] = []
        c.attach(deliver: { pending.append($0) }); f.flush()
        var reentered = false
        var armed = false
        var nested: UInt64?
        let clearer = f.runtime.subscribe(category: .cpu, receiveInvalidations: true) { frames in
            guard armed, frames.isEmpty, !reentered else { return }
            reentered = true
            nested = f.runtime.subscribe(category: .cpu) { _ in }
            if let nested {
                XCTAssertTrue(f.runtime.frames(for: nested).isEmpty)
                XCTAssertTrue(f.runtime.retainedFrames(for: nested).isEmpty)
            }
        }!
        armed = true; f.runtime.refresh(clearer)
        XCTAssertTrue(reentered, "clear callback actually reentered registration")
        f.flush(); let work = pending; pending.removeAll(); work.forEach { $0(NSView()) }
        XCTAssertEqual(c.display.cpu, .unavailable(.missingSource), "queued pull cannot resurrect dormant CPU")
        XCTAssertEqual(c.display.batteryCycles, reading(75), "scoped CPU clear preserves unrelated dormant battery")
        XCTAssertEqual(c.display.batteryMaximumCapacity, .value("91%", displayTime: wall, isStale: false))
        c.detach(); f.runtime.shutdown()
    }

    func testRetainedRefreshControllerActualTimeoutAfterMeasuringClearsFallbackAndFailsTicket() {
        let f = Fixture(); let c = f.controller(); var processes = 0
        c.attach(); f.runtime.pulse()
        XCTAssertEqual(f.source(.cpuFast).terminals.last?(cpuResult(42)), true)
        f.runtime.pulse(); completionReleaseProcesses(f, cursor: &processes); f.runtime.pulse(); f.flush()
        c.detach(); f.now = 12; c.attach(); f.runtime.pulse()
        XCTAssertEqual(f.source(.cpuFast).terminals.last?(completionMeasuringCPU(at: 12)), true)
        f.runtime.pulse(); completionReleaseProcesses(f, cursor: &processes); f.runtime.pulse(); f.flush()
        XCTAssertEqual(c.display.cpu, reading(42), "healthy measuring uses valid retained fallback")
        f.now = 14; f.runtime.pulse(); completionReleaseProcesses(f, cursor: &processes); f.runtime.pulse()
        XCTAssertEqual(f.service.diagnostics(.cpuFast).status, .reading)
        f.now = 24; f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.service.diagnostics(.cpuFast).status, .timedOut, "real Core pending operation exceeded ten seconds")
        XCTAssertEqual(c.display.cpu, .unavailable(.failed), "accepted timeout failure clears fallback")
        XCTAssertEqual(c.display.returnRefresh, .failed, "actual failure wins over measuring deadline defer")
        c.detach(); f.runtime.shutdown()
    }

    func testEveryScalarMappingAndExactWholeDisplay() {
        let rows: [(ModuleCategory, SourceID, String, MetricUnit, String, Double)] = [
            (.cpu, .cpuFast, "cpu.usage", .percent, "cpu", 25), (.gpu, .gpuFast, "gpu.usage", .percent, "gpu", 35),
            (.sensors, .sensors, "sensors.temperature", .celsius, "temperature", 42),
            (.sensors, .sensors, "sensors.fan-speed", .count, "fan", 1800),
            (.network, .networkFast, "network.download-rate", .bytesPerSecond, "download", 512),
            (.network, .networkFast, "network.upload-rate", .bytesPerSecond, "upload", 128),
            (.battery, .batteryCharge, "battery.charge", .percent, "charge", 80),
            (.battery, .batteryHealth, "battery.health", .percent, "health", 91),
            (.battery, .batteryHealth, "battery.cycles", .count, "cycles", 75)]
        for (category, source, metric, unit, key, value) in rows {
            for mode in 0...3 {
                let f = Fixture(); let c = f.controller(); c.attach()
                let state: SampleState = mode == 0 ? .available(FiniteNumber(value)!) : mode == 1 ? .measuring : mode == 2 ? .stale(FiniteNumber(value)!) : .unavailable(.unsupported)
                c.receive(category: category, frames: [frame(source, [sample(metric, value, unit: unit, state: state)])]); f.flush()
                let result: OverviewReading = mode == 0 ? reading(value) : mode == 1 ? .measuring : mode == 2 ? reading(value, stale: true) : .unavailable(.unsupported)
                XCTAssertEqual(c.display, expected([key: result], status: mode == 0 ? .live : mode == 1 ? .measuring : mode == 2 ? .stale : .notLive, returnRefresh: .refreshing), "\(metric) mode \(mode)")
                c.receive(category: category, frames: []); f.flush()
                XCTAssertEqual(c.display, expected([:], status: .notLive, returnRefresh: .refreshing), "empty category replaces previous \(metric)")
                c.detach()
            }
        }
    }
    func testSourceUnitDuplicateFutureAndRegressionFailClosed() {
        for malformed in 0...4 {
            let f = Fixture(); let c = f.controller(); c.attach()
            c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage")], id: 3, generation: 2)]); f.flush()
            XCTAssertEqual(c.display.cpu, reading(25))
            let frames: [MonitoringDelivery]
            switch malformed {
            case 0: frames = [frame(.gpuFast, [sample("cpu.usage")], id: 4, generation: 2)]
            case 1: frames = [frame(.cpuFast, [sample("cpu.usage", unit: .bytes)], id: 4, generation: 2)]
            case 2: frames = [frame(.cpuFast, [sample("cpu.usage")], id: 4, generation: 2), frame(.cpuFast, [sample("cpu.usage", 40)], id: 5, generation: 2)]
            case 3: frames = [frame(.cpuFast, [sample("cpu.usage", at: 11)], generation: 3)]
            default: frames = [frame(.cpuFast, [sample("cpu.usage")], id: 4, generation: 1)]
            }
            c.receive(category: .cpu, frames: frames); f.flush()
            if case .value = c.display.cpu { XCTFail("Rejected snapshot must revoke current CPU: \(malformed)") }
            c.detach()
        }
    }
    func testMemoryRatioBoundsCaptureAndHugeFiniteValues() {
        for (used, total, expectedValue) in [(1.0, 4.0, 25.0), (0, 0, -1), (5, 4, -1), (Double(UInt64.max)/4, Double(UInt64.max), 25)] {
            let f = Fixture(); let c = f.controller(); c.attach()
            c.receive(category: .ram, frames: [frame(.memoryFast, [sample("memory.used", used, unit: .bytes), sample("memory.total", total, unit: .bytes)])]); f.flush()
            if expectedValue >= 0 { XCTAssertEqual(c.display, expected(["memory": reading(expectedValue)], status: .live, returnRefresh: .refreshing)) }
            else { if case .value = c.display.memory { XCTFail("Invalid denominator/overflow must not display memory") } }
            c.detach()
        }
    }
    // ASTRA-T029-01: preserve nonnumeric complete detail states for a known-present battery.
    func testBatteryTemperatureCompleteMeasuringPreservesDeliveredState() {
        let f = Fixture(); let c = f.controller(); c.attach()
        defer { c.detach() }
        let present = detail(.batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: nil, charging: nil)!))
        c.receive(category: .battery, frames: [frame(.batteryCharge, details: [present])])
        let sensor = DetailSample(kind: .sensors, state: .measuring, capturedAt: 10,
                                  displayTime: wall, completeness: .complete)!
        c.receive(category: .sensors, frames: [frame(.sensors, details: [sensor])]); f.flush()
        XCTAssertEqual(c.display.batteryTemperature, .measuring)
    }
    func testBatteryTemperatureCompleteFailedPreservesDeliveredReason() {
        let f = Fixture(); let c = f.controller(); c.attach()
        defer { c.detach() }
        let present = detail(.batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: nil, charging: nil)!))
        c.receive(category: .battery, frames: [frame(.batteryCharge, details: [present])])
        let sensor = DetailSample(kind: .sensors, state: .unavailable(.failed), capturedAt: 10,
                                  displayTime: wall, completeness: .complete)!
        c.receive(category: .sensors, frames: [frame(.sensors, details: [sensor])]); f.flush()
        XCTAssertEqual(c.display.batteryTemperature, .unavailable(.failed))
    }
    func testBatteryTemperatureNonnumericDetailRequiresPresenceAndCompleteness() {
        for presence in [BatteryPresence.present, .absent, .unknown] {
            for state: DetailState<ModuleDetail> in [.measuring, .unavailable(.failed)] {
                for mode in 0...2 {
                    // Complete detail with absent/unknown battery, missing detail, and partial detail
                    // must not invent a battery temperature or propagate an unqualified state.
                    if presence == .present && mode == 0 { continue }
                    let f = Fixture(); let c = f.controller(); c.attach()
                    let battery = detail(.batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: nil, charging: nil)!))
                    c.receive(category: .battery, frames: [frame(.batteryCharge, details: [battery])])
                    let sensor = DetailSample(kind: .sensors, state: state, capturedAt: 10,
                                              displayTime: wall, completeness: mode == 2 ? .partial : .complete)!
                    c.receive(category: .sensors, frames: mode == 1 ? [] : [frame(.sensors, details: [sensor])]); f.flush()
                    XCTAssertEqual(c.display.batteryTemperature, .unavailable(.missingSource),
                                   "presence=\(presence), detail mode=\(mode), state=\(state)")
                    c.detach()
                }
            }
        }
    }
    func testDiskAndBatteryTemperatureCapabilityDetailsAndAbsence() {
        let f = Fixture(); let c = f.controller(); c.attach()
        let disk = detail(.diskCapacity(DiskCapacityDetail(used: 1, total: 4, free: 3)!))
        c.receive(category: .disk, frames: [frame(.diskCapacity, details: [disk])]); f.flush()
        XCTAssertEqual(c.display, expected([:], status: .live, disk: .capacity(used: 1, total: 4, free: 3, displayTime: wall, isStale: false, categories: []), returnRefresh: .refreshing))
        let present = detail(.batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: nil, charging: nil)!))
        let sensor = SensorsDetail(hidCapability: .available, cpuMaximum: nil, cpuAverage: nil, ssd: nil, battery: FiniteNumber(33), fans: [])!
        c.receive(category: .battery, frames: [frame(.batteryCharge, details: [present])])
        c.receive(category: .sensors, frames: [frame(.sensors, details: [detail(.sensors(sensor))])]); f.flush()
        XCTAssertEqual(c.display.batteryTemperature, reading(33))
        for presence in [BatteryPresence.unknown, .absent] {
            c.receive(category: .battery, frames: [frame(.batteryCharge, [sample("battery.charge", 80)], details: [detail(.batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: nil, charging: nil)!))], id: presence == .unknown ? 2 : 3)]); f.flush()
            if presence == .unknown { XCTAssertEqual(c.display.batteryCharge, reading(80)) }
            else { if case .value = c.display.batteryCharge { XCTFail("Absent battery revokes charge") }; if case .value = c.display.batteryTemperature { XCTFail("Absent battery revokes temperature") } }
        }
        c.detach()
    }
    private func processFrame(at: Double = 10, id: UInt64 = 1, generation: UInt64 = 0,
                              stale: Bool = false, partial: Bool = false) -> MonitoringDelivery {
        let payload = ProcessDetail(records: [ProcessRecord(rawExecutableName: "  Synthetic\nWorker\t ", cpuPercent: FiniteNumber(10)!)!])!
        return frame(.processDetail, details: [detail(.processes(payload), at: at, stale: stale, completeness: partial ? .partial : .complete)], id: id, generation: generation)
    }
    func testProcessNamesAndEveryRevocationPath() {
        for mode in 0...6 {
            let f = Fixture(); let c = f.controller(); c.attach()
            let cpu = frame(.cpuFast, [sample("cpu.usage")])
            c.receive(category: .cpu, frames: [cpu, processFrame()]); f.flush()
            XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"])
            XCTAssertFalse(ovFind(c.view, "overview.card.memory").map(allViews)?.compactMap { $0 as? NSTextField }.contains { ovShown($0) && $0.stringValue.contains("Synthetic Worker") } ?? false)
            let revoked: [MonitoringDelivery]
            switch mode {
            case 0: revoked = [cpu]
            case 1: revoked = [cpu, processFrame(stale: true)]
            case 2: revoked = [cpu, processFrame(partial: true)]
            case 3: f.now = 30.001; revoked = [cpu, processFrame()] // #429: two 10 s intervals
            case 4: revoked = [cpu, processFrame(at: 11)]
            case 5: revoked = [frame(.cpuFast, [sample("cpu.usage", state: .measuring)]), processFrame()]
            default: revoked = []
            }
            c.receive(category: .cpu, frames: revoked); f.flush()
            topCPUAssertUnavailable(c.view, "revocation \(mode)")
            c.detach()
        }
    }
    // Issue #429: the list is read every 10 s, so it stays shown for two intervals (20 s), as `exposed` does.
    func testProcessTwentySecondBoundaryQueuedExpiryAndCPUGenerationRevocation() {
        let f = Fixture(); let c = f.controller(); c.attach()
        let oldCPU = frame(.cpuFast, [sample("cpu.usage")])
        let cachedProcess = processFrame()
        f.now = 30
        c.receive(category: .cpu, frames: [oldCPU, cachedProcess]); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"], "exact 20 seconds allowed")
        c.receive(category: .cpu, frames: [oldCPU, cachedProcess]); f.now = 30.001; f.flush()
        topCPUAssertUnavailable(c.view, "expiry rechecked when queued work runs")
        f.now = 31
        let currentCPU = frame(.cpuFast, [sample("cpu.usage", at: 31)], id: 2, generation: 1)
        let freshProcess = processFrame(at: 31, id: 2)
        c.receive(category: .cpu, frames: [oldCPU, freshProcess]); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"])
        c.receive(category: .cpu, frames: [currentCPU, freshProcess]); f.flush()
        topCPUAssertUnavailable(c.view, "CPU generation change revokes cached process")
        c.receive(category: .cpu, frames: [currentCPU, freshProcess]); f.flush()
        topCPUAssertUnavailable(c.view, "repeated cache cannot reauthorize")
        c.receive(category: .cpu, frames: [currentCPU, processFrame(at: 31, id: 3)]); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"], "subsequent fresh process callback recovers")
        f.now = 51.001; c.selectWindow(.fiveMinutes); f.flush()
        topCPUAssertUnavailable(c.view, "duration action rechecks age")
        c.detach()
    }
    func testTheProcessListStaysShownBetweenTenSecondReads() {
        let f = Fixture(); let c = f.controller(); c.attach()
        let cpu = frame(.cpuFast, [sample("cpu.usage")])
        f.now = 10
        c.receive(category: .cpu, frames: [cpu, processFrame()]); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"])
        // Network renders every second; the next list may arrive a little after 10 s.
        f.now = 20.5
        c.selectWindow(.fiveMinutes); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"], "No blink while the next read is on its way")
        c.detach()
    }
    func testDuplicateAttachCategoryDemandCPUDetailAndIdempotentDetach() {
        let f = Fixture(); let c = f.controller(); c.attach(); c.attach()
        for source in SourceID.allCases {
            // The Network card's connection rows read the interface detail while shown (Issue #439).
            XCTAssertEqual(f.requests(source), 1, "category demand \(source)")
        }
        XCTAssertEqual(f.pulseStarts, 1)
        c.detach(); c.detach()
        for source in SourceID.allCases { XCTAssertEqual(f.requests(source), 0) }
        XCTAssertEqual(f.pulseStops, 1)
        XCTAssertEqual(c.display, .unavailable)
    }
    func testSynchronousDetachDuringSubscribeCancelsProvisionalTokens() {
        let f = Fixture(); let c = f.controller(); f.onStart = { c.detach() }
        c.attach()
        XCTAssertEqual(f.pulseStarts, 1, "fixture must actually enter subscribe hook")
        for source in SourceID.allCases { XCTAssertEqual(f.requests(source), 0, "obsolete returned token cancelled: \(source)") }
        c.detach(); XCTAssertEqual(c.display, .unavailable)
    }
    func testStoppedRuntimeNilSubscriptionIsHonestUnavailable() {
        let f = Fixture(); f.runtime.shutdown(); let c = f.controller(); c.attach(); f.flush()
        XCTAssertEqual(c.display, .unavailable)
        XCTAssertEqual(f.pulseStarts, 0)
        for source in SourceID.allCases { XCTAssertEqual(f.requests(source), 0) }
        c.detach()
    }
    func testQueuedObsoleteFramesRejectedAndReattachHasNewIdentity() {
        let f = Fixture(); let c = f.controller(); c.attach()
        c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage")])])
        c.detach(); c.attach(); f.flush()
        XCTAssertEqual(c.display, expected([:], status: .notLive, returnRefresh: .refreshing))
        c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", 40)], id: 2)]); f.flush()
        XCTAssertEqual(c.display.cpu, reading(40))
        c.detach(); c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", 50)], id: 3)]); f.flush()
        XCTAssertEqual(c.display, .unavailable)
    }
    func testMenuAndOverviewSharePhysicalAcquisitionAndMenuSurvivesClose() {
        let f = Fixture(); let menu = f.runtime.subscribe(category: .cpu) { _ in }
        let c = f.controller(); c.attach(); f.runtime.pulse()
        XCTAssertNotNil(menu); XCTAssertEqual(f.requests(.cpuFast), 2)
        XCTAssertEqual(f.source(.cpuFast).starts, 1)
        XCTAssertEqual(f.source(.processDetail).starts, 0, "CPU family remains occupied")
        let cpu = f.source(.cpuFast)
        XCTAssertEqual(cpu.terminals.count, 1)
        if let terminal = cpu.terminals.first {
            XCTAssertTrue(terminal(cpuResult()))
        }
        f.runtime.pulse()
        XCTAssertEqual(f.source(.processDetail).starts, 1)
        XCTAssertEqual(cpu.starts, 1, "menu and Overview must not duplicate acquisition")
        c.detach(); XCTAssertEqual(f.requests(.cpuFast), 1)
        XCTAssertEqual(f.source(.cpuFast).cancels, 0)
        XCTAssertEqual(f.pulseStops, 0)
        if let menu { f.runtime.unsubscribe(menu) }
        XCTAssertEqual(f.pulseStops, 1)
    }
    func testGraphsDenseCapWindowsAndSelectionDoesNotAcquire() {
        let f = Fixture(); f.now = 0
        for at in 0...300 {
            f.now = Double(at)
            XCTAssertEqual(f.history.append(sample("network.download-rate", Double(at), unit: .bytesPerSecond, at: Double(at)), now: f.now, effectiveInterval: 1), .accepted)
        }
        let c = f.controller(); c.attach(); f.flush()
        XCTAssertEqual(graphs(c).count, 4, "Issue #491: no temperature graph on the Overview")
        for (name, color) in zip(["cpu", "memory", "download", "upload"], [OverviewPalette.diskColors[0], OverviewPalette.diskColors[1], OverviewPalette.diskColors[2], OverviewPalette.diskColors[2]]) {
            XCTAssertEqual(graph(c, name)?.strokeColor, color, "installed \(name) graph palette")
        }
        XCTAssertEqual(graph(c, "download")?.segments.flatMap { $0 }.map(\.at), (240...300).map(Double.init))
        let counts = SourceID.allCases.map { f.requests($0) }; let starts = f.sources.map(\.starts)
        c.selectWindow(.fiveMinutes); f.flush()
        XCTAssertEqual(c.selectedWindow, .fiveMinutes)
        XCTAssertEqual(graph(c, "download")?.segments.flatMap { $0 }.map(\.at), (1...300).map(Double.init))
        XCTAssertEqual(SourceID.allCases.map { f.requests($0) }, counts)
        XCTAssertEqual(f.sources.map(\.starts), starts)
        XCTAssertEqual(f.pulseStarts, 1)
        c.detach(); c.attach(); f.flush(); XCTAssertEqual(c.selectedWindow, .fiveMinutes)
        c.detach()
    }
    func testMemoryHistoryJoinsSameTimeAndBreaksOnGapsUnmatchedAndSleep() {
        let f = Fixture(); f.now = 0
        for at in 0...5 {
            f.now = Double(at)
            let state: SampleState = at == 2 ? .measuring : at == 3 ? .unavailable(.failed) : .available(FiniteNumber(1)!)
            _ = f.history.append(sample("memory.used", 1, unit: .bytes, at: f.now, state: state), now: f.now, effectiveInterval: 2)
            if at != 4 { _ = f.history.append(sample("memory.total", 4, unit: .bytes, at: f.now), now: f.now, effectiveInterval: 2) }
        }
        _ = f.history.wake(epoch: 1, at: 5.5); f.now = 6
        for (name, value) in [("memory.used", 1.0), ("memory.total", 4.0)] {
            _ = f.history.append(sample(name, value, unit: .bytes, at: 6), now: 6, effectiveInterval: 2)
        }
        let c = f.controller(); c.attach(); f.flush()
        XCTAssertEqual(graph(c, "memory")?.segments, [[.init(at: 0, value: 25), .init(at: 1, value: 25)], [.init(at: 5, value: 25)], [.init(at: 6, value: 25)]])
        XCTAssertEqual(f.history.observations(for: MetricCatalog.standard.resolve("memory.used")!, window: .oneMinute, now: 6).filter { if case .value = $0.content { return true }; return false }.count, 5, "presentation must not write derived percent back")
        c.detach()
    }
    // Task 6: once connected, the buttons say where they go, never "Unavailable".
    func testConnectedButtonsSayWhereTheyGo() {
        let f = Fixture(); let c = f.controller { _ in }; c.attach(); f.flush()
        let buttons = allViews(c.view).compactMap { $0 as? NSButton }
        for (title, page) in [("View Battery", "Battery"), ("Analyze Disk", "Disk")] {
            let button = buttons.first { $0.title == title }
            XCTAssertEqual(button?.toolTip, "Opens the \(page) page", title)
            XCTAssertEqual(button?.accessibilityHelp(), "Opens the \(page) page", title)
        }
        c.detach()
    }

    func testActualButtonsDurationGeometryFocusAndAccessibilityAfterApplyLayout() {
        let f = Fixture(); var destinations: [WindowPage] = []; let c = f.controller { destinations.append($0) }; c.attach(); f.flush()
        c.view.frame.size = OverviewView.referenceSize; c.view.layoutSubtreeIfNeeded()
        let buttons = allViews(c.view).compactMap { $0 as? NSButton }
        for title in ["View Battery", "Analyze Disk"] {
            let button = buttons.first { $0.title == title }
            XCTAssertNotNil(button); XCTAssertEqual(button?.isEnabled, true)
            if let button, let action = button.action { _ = button.target?.perform(action, with: button) }
        }
        XCTAssertEqual(destinations, [.battery, .disk])
        XCTAssertNil(ovFind(c.view, "overview.card.assistant"), "No AI Assistant card")
        let selector = ovFind(c.view, "overview.duration") as? NSSegmentedControl
        XCTAssertNotNil(selector)
        // Compact selector below status; y76 keeps it above the unchanged y109 cards.
        XCTAssertEqual(selector?.frame, NSRect(x: 715, y: 76, width: 120, height: 24))
        XCTAssertEqual(selector?.segmentCount, 2)
        XCTAssertEqual(selector?.label(forSegment: 0), "1m"); XCTAssertEqual(selector?.label(forSegment: 1), "5m")
        XCTAssertTrue(selector?.nextKeyView === buttons.first { $0.title == "View Battery" })
        func ax(_ node: NSView) -> [NSView] { [node] + (node.accessibilityChildren() ?? []).compactMap { $0 as? NSView }.flatMap(ax) }
        for _ in 0...1 {
            let reachable = ax(c.view)
            for name in ["cpu", "memory", "download", "upload"] {
                XCTAssertTrue(reachable.contains { $0.accessibilityIdentifier() == "overview.sparkline.\(name)" }, "root AX reaches \(name)")
            }
            XCTAssertTrue(reachable.contains { $0 === selector })
            c.view.apply(c.display); c.view.layoutSubtreeIfNeeded()
        }
        c.detach()
    }

    func testCombinedHeaderPrecedenceAndSourceIdentityTransitions() {
        let f = Fixture(); let c = f.controller(); c.attach()
        c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage")], id: 8, generation: 2)])
        c.receive(category: .gpu, frames: [frame(.gpuFast, [sample("gpu.usage", state: .measuring)])]); f.flush()
        XCTAssertEqual(c.display.liveStatus, .measuring)
        c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", state: .stale(FiniteNumber(25)!))], id: 8, generation: 2)]); f.flush()
        XCTAssertEqual(c.display.cpu, reading(25, stale: true)); XCTAssertEqual(c.display.liveStatus, .stale)
        c.receive(category: .gpu, frames: []); f.flush(); XCTAssertEqual(c.display.liveStatus, .stale)
        c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", 40)], id: 1, generation: 3)]); f.flush()
        XCTAssertEqual(c.display.cpu, reading(40)); XCTAssertEqual(c.display.liveStatus, .live)
        c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", 30, at: 9)], id: 2, generation: 3)]); f.flush()
        if case .value = c.display.cpu { XCTFail("capture rollback must fail closed") }
        c.receive(category: .cpu, frames: []); f.flush(); XCTAssertEqual(c.display.liveStatus, .notLive)
        c.detach()
    }
    func testMemoryDoesNotJoinDifferentDeliveriesOrSources() {
        for frames in [
            [frame(.memoryFast, [sample("memory.used", 1, unit: .bytes)]), frame(.gpuFast, [sample("memory.total", 4, unit: .bytes)])],
            [frame(.memoryFast, [sample("memory.used", 1, unit: .bytes, at: 9)], id: 1), frame(.memoryFast, [sample("memory.total", 4, unit: .bytes)], id: 2)]
        ] {
            let f = Fixture(); let c = f.controller(); c.attach()
            c.receive(category: .ram, frames: [frame(.memoryFast, [sample("memory.used", 1, unit: .bytes), sample("memory.total", 4, unit: .bytes)])]); f.flush()
            XCTAssertEqual(c.display.memory, reading(25))
            c.receive(category: .ram, frames: frames); f.flush()
            if case .value = c.display.memory { XCTFail("Do not combine unmatched captures/sources") }
            c.detach()
        }
    }
    func testDetailPartialMissingHIDStaleAndHealthRevocation() {
        for mode in 0...3 {
            let f = Fixture(); let c = f.controller(); c.attach()
            let present = detail(.batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: nil, charging: nil)!))
            c.receive(category: .battery, frames: [frame(.batteryCharge, details: [present])])
            let good = SensorsDetail(hidCapability: .available, cpuMaximum: nil, cpuAverage: nil, ssd: nil, battery: FiniteNumber(33), fans: [])!
            c.receive(category: .sensors, frames: [frame(.sensors, details: [detail(.sensors(good))])]); f.flush()
            XCTAssertEqual(c.display.batteryTemperature, reading(33))
            let bad = SensorsDetail(hidCapability: .unavailable, cpuMaximum: nil, cpuAverage: nil, ssd: nil, battery: FiniteNumber(33), fans: [])!
            let details: [DetailSample] = mode == 0 ? [] : [detail(.sensors(mode == 2 ? bad : good), stale: mode == 3, completeness: mode == 1 ? .partial : .complete)]
            c.receive(category: .sensors, frames: mode == 0 ? [] : [frame(.sensors, details: details, id: 2)]); f.flush()
            if mode == 3 { XCTAssertEqual(c.display.batteryTemperature, reading(33, stale: true)) }
            else if case .value = c.display.batteryTemperature { XCTFail("Unavailable/partial/missing sensor detail") }
            let disk = DiskCapacityDetail(used: 1, total: 4, free: 3)!
            c.receive(category: .disk, frames: [frame(.diskCapacity, details: [detail(.diskCapacity(disk), stale: true)])]); f.flush()
            XCTAssertEqual(c.display.disk, .capacity(used: 1, total: 4, free: 3, displayTime: wall, isStale: true, categories: []))
            c.receive(category: .disk, frames: [frame(.diskCapacity, details: [detail(.diskCapacity(disk), completeness: .partial)], id: 2)]); f.flush()
            if case .capacity = c.display.disk { XCTFail("Partial disk cannot fabricate capacity") }
            let health = BatteryHealthDetail(presence: .present, cycles: 75, rawCondition: "Normal", rawMaximumCapacity: "91%", capacitySource: .macOS)!
            c.receive(category: .battery, frames: [frame(.batteryCharge, details: [present]), frame(.batteryHealth, details: [detail(.batteryHealth(health))])]); f.flush()
            if case .value = c.display.batteryHealth { XCTFail("Raw capacity text is not numeric health") }
            c.receive(category: .battery, frames: [frame(.batteryCharge, details: [present]), frame(.batteryHealth, [sample("battery.health", 91), sample("battery.cycles", 75, unit: .count)], details: [detail(.batteryHealth(health))], id: 2)]); f.flush()
            XCTAssertEqual(c.display.batteryHealth, reading(91)); XCTAssertEqual(c.display.batteryCycles, reading(75))
            let absent = detail(.batteryCharge(BatteryChargeDetail(presence: .absent, chargePercent: nil, charging: nil)!))
            c.receive(category: .battery, frames: [frame(.batteryCharge, details: [absent], id: 3), frame(.batteryHealth, [sample("battery.health", 91), sample("battery.cycles", 75, unit: .count)], id: 2)]); f.flush()
            if case .value = c.display.batteryHealth { XCTFail("Absence revokes old health") }
            if case .value = c.display.batteryCycles { XCTFail("Absence revokes old cycles") }
            c.detach()
        }
    }
    func testProcessRollbackWrongSourceUnavailableAndNameBounds() {
        for mode in 0...4 {
            let f = Fixture(); let c = f.controller(); c.attach()
            let cpu = frame(.cpuFast, [sample("cpu.usage")])
            c.receive(category: .cpu, frames: [cpu, processFrame(generation: 2)]); f.flush()
            XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker"])
            let names = mode == 4 ? (1...5).map { "Worker \($0)" } : [" \n\t "]
            let payload = ProcessDetail(records: names.map { ProcessRecord(rawExecutableName: $0, cpuPercent: FiniteNumber(1)!)! })!
            let replacement: MonitoringDelivery
            switch mode {
            case 0: replacement = processFrame(id: 2, generation: 1)
            case 1: replacement = frame(.gpuFast, details: [detail(.processes(payload))], id: 2)
            case 2: replacement = frame(.processDetail, details: [DetailSample(kind: .processes, state: .unavailable(.unsupported), capturedAt: 10, displayTime: wall, completeness: .complete)!], id: 2, generation: 2)
            default: replacement = frame(.processDetail, details: [detail(.processes(payload))], id: 2, generation: 2)
            }
            c.receive(category: .cpu, frames: [cpu, replacement]); f.flush()
            XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), mode == 4 ? Array(names.prefix(3)) : [], "process case \(mode)")
            if mode == 4 {
                topCPUPress(c.view, "Show all 5")
                XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), names, "all five separate names after disclosure")
            } else {
                topCPUAssertUnavailable(c.view, "process case \(mode)")
            }
            c.detach()
        }
        XCTAssertNil(ProcessDetail(records: (1...6).map { ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(1)!)! }), "six records structurally rejected before controller")
    }
    func testRuntimeTerminalActuallyDeliversToController() {
        let f = Fixture(); let c = f.controller(); c.attach(); f.runtime.pulse()
        let source = f.source(.cpuFast)
        XCTAssertEqual(source.starts, 1); XCTAssertEqual(source.terminals.count, 1)
        if let terminal = source.terminals.first { XCTAssertTrue(terminal(cpuResult(42))) }
        f.runtime.pulse()
        f.flush(); XCTAssertEqual(c.display.cpu, reading(42)); c.detach()
    }
    func testPassThroughHistoriesGapsAndWallDateRollback() {
        let f = Fixture(); f.now = 0
        let rows: [(String, String, MetricUnit)] = [("cpu", "cpu.usage", .percent), ("download", "network.download-rate", .bytesPerSecond), ("upload", "network.upload-rate", .bytesPerSecond)]
        for at in [0.0, 1, 7, 8] {
            f.now = at
            for (_, metric, unit) in rows {
                let date = Date(timeIntervalSince1970: at == 8 ? 1 : 9999)
                let value = MetricSample(id: MetricCatalog.standard.resolve(metric)!, unit: unit, state: .available(FiniteNumber(25)!), capturedAt: at, displayTime: date)!
                XCTAssertEqual(f.history.append(value, now: at, effectiveInterval: 2), .accepted)

            }
            if at == 1 {
                for (_, metric, unit) in rows {
                    let value = MetricSample(id: MetricCatalog.standard.resolve(metric)!, unit: unit, state: .available(FiniteNumber(25)!), capturedAt: 1, displayTime: Date(timeIntervalSince1970: 9999))!
                    XCTAssertEqual(f.history.append(value.markingStale(), now: 2, effectiveInterval: 2), .accepted)
                }
            }
        }
        // Future captures are rejected by HistoryBuffer's public admission API.
        XCTAssertEqual(f.history.append(sample("cpu.usage", at: 9), now: 8, effectiveInterval: 2), .rejected)
        let c = f.controller(); c.attach(); f.flush()
        for (graphName, _, _) in rows {
            XCTAssertEqual(graph(c, graphName)?.segments, [[.init(at: 0, value: 25), .init(at: 1, value: 25)], [.init(at: 7, value: 25), .init(at: 8, value: 25)]], graphName)
        }
        c.detach()
    }
    func testMemoryHistoryStaleMissingAndIncompatibleSegments() {
        let f = Fixture(); f.now = 0
        for at in [0.0, 1, 7, 8] {
            f.now = at
            let used = sample("memory.used", 1, unit: .bytes, at: at)
            _ = f.history.append(used, now: at, effectiveInterval: 2)
            _ = f.history.append(sample("memory.total", 4, unit: .bytes, at: at), now: at, effectiveInterval: 2)
            if at == 1 { _ = f.history.append(used.markingStale(), now: 2, effectiveInterval: 2) }
        }
        let c = f.controller(); c.attach(); f.flush()
        // Used has stale segment then resumes; total instead has missing segment.
        // Segment numbers alone cannot authorize joining across unlike boundaries.
        XCTAssertEqual(graph(c, "memory")?.segments, [[.init(at: 0, value: 25), .init(at: 1, value: 25)], [.init(at: 7, value: 25), .init(at: 8, value: 25)]])
        c.detach()
    }
    func testActualRuntimeCompositionNavigationSelectorFocusAndReturnReset() {
        let f = Fixture(); var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 }, showAndActivate: {}, hideWindow: {}), runtime: f.runtime, clock: { f.now }, deliverOnMain: { $0() })
        window.open(); f.runtime.pulse()
        let source = f.source(.cpuFast)
        XCTAssertEqual(source.starts, 1)
        if let terminal = source.terminals.first { XCTAssertTrue(terminal(cpuResult(42))) }
        f.runtime.pulse()
        f.flush()
        let views = root.map(allViews) ?? []
        XCTAssertEqual((views.first { $0.accessibilityIdentifier() == "overview.value.cpu" } as? NSTextField)?.stringValue, "42%")
        let selector = views.first { $0.accessibilityIdentifier() == "overview.duration" } as? NSSegmentedControl
        XCTAssertNotNil(selector)
        selector?.selectedSegment = 1
        if let selector, let action = selector.action { _ = selector.target?.perform(action, with: selector) }
        let buttons = ["View Battery", "Analyze Disk"].map { title in views.compactMap { $0 as? NSButton }.first { $0.title == title } }
        XCTAssertTrue(selector?.nextKeyView === buttons[0])
        XCTAssertTrue(buttons[0]?.nextKeyView === buttons[1])
        for (index, page) in [WindowPage.battery, .disk].enumerated() {
            let current = root.map(allViews) ?? []
            let button = current.compactMap { $0 as? NSButton }.first { $0.title == ["View Battery", "Analyze Disk"][index] }
            XCTAssertNotNil(button)
            if let button, let action = button.action { _ = button.target?.perform(action, with: button) }
            XCTAssertTrue((root.map(allViews) ?? []).compactMap { $0 as? NSTextField }.contains { $0.stringValue == page.title })
            window.select(.overview); f.flush()
            let returned = root.map(allViews) ?? []
            XCTAssertEqual((returned.first { $0.accessibilityIdentifier() == "overview.value.cpu" } as? NSTextField)?.stringValue, "42%", "approved r2 retains prior accepted CPU display on return")
            XCTAssertEqual((returned.first { $0.accessibilityIdentifier() == "overview.duration" } as? NSSegmentedControl)?.selectedSegment, 1)
            if let root { topCPUAssertUnavailable(root, "return must revoke prior processes") }
        }
        window.shutdown()
    }

    /// 1.1.1 T4a: a minimized, hidden or covered window stops the Overview's reads.
    /// Only the Overview reads in this fixture, so its demands are the whole schedule.
    func testAHiddenWindowStopsTheOverviewReadsUntilItIsSeenAgain() {
        let f = Fixture()
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { _ in }, showAndActivate: {}, hideWindow: {}), runtime: f.runtime, clock: { f.now }, deliverOnMain: { $0() })
        window.open(); f.runtime.pulse(); f.flush()
        let watched: [SourceID] = [.cpuFast, .memoryFast, .networkFast, .sensors]
        XCTAssertTrue(watched.allSatisfy { f.requests($0) > 0 }, "Open and seen: the Overview asks for its readings")
        window.windowOcclusionChanged(onScreen: false)
        f.now += 10; f.runtime.pulse(); f.flush()
        XCTAssertEqual(watched.map { f.requests($0) }, [0, 0, 0, 0], "Nobody is looking: nothing is scheduled")
        window.windowOcclusionChanged(onScreen: true)
        f.runtime.pulse(); f.flush()
        XCTAssertTrue(watched.allSatisfy { f.requests($0) > 0 }, "Seen again: the readings come back")
        window.close()
        window.windowOcclusionChanged(onScreen: false); window.windowOcclusionChanged(onScreen: true)
        f.runtime.pulse(); f.flush()
        XCTAssertEqual(watched.map { f.requests($0) }, [0, 0, 0, 0], "A closed window stays closed when macOS reports it visible")
        window.shutdown()
    }

    /// Codex r1 on PR #316: "Open Haris" brings a minimized or covered window back.
    func testOpeningAHiddenWindowShowsItAndResumesItsReadings() {
        let f = Fixture(); var shown = 0
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { _ in }, showAndActivate: { shown += 1 }, hideWindow: {}), runtime: f.runtime, clock: { f.now }, deliverOnMain: { $0() })
        window.open(); f.runtime.pulse(); f.flush()
        XCTAssertEqual(shown, 1)
        window.windowOcclusionChanged(onScreen: false)
        f.runtime.pulse(); f.flush()
        window.open(); f.runtime.pulse(); f.flush()
        XCTAssertEqual(shown, 2, "Open Haris shows the window even while it was hidden")
        XCTAssertTrue([SourceID.cpuFast, .memoryFast].allSatisfy { f.requests($0) > 0 }, "and its readings resume")
        window.shutdown()
    }

    func testSparklineCurveColorOptionUsesExistingOverviewPalette() {
        // Existing palette RGB: blue 10/132/255, purple 175/82/222,
        // orange 255/149/0, teal 48/176/199. No layout/palette redesign.
        let colors = [OverviewPalette.diskColors[0], OverviewPalette.diskColors[1], OverviewPalette.diskColors[3], OverviewPalette.diskColors[2], OverviewPalette.diskColors[2]]
        for (index, name) in ["cpu", "memory", "temperature", "download", "upload"].enumerated() {
            let view = SparklineView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
            view.strokeColor = colors[index]
            view.update(observations: [HistoryObservation(at: 10, segment: 0, content: .value(sample("cpu.usage")))], window: .oneMinute, now: 10, processes: nil, processCapabilityVerified: false)
            view.layoutSubtreeIfNeeded()
            guard let rep = ovBitmap(of: view) else { return XCTFail("Chart bitmap missing") }
            let expected = colors[index].usingColorSpace(.deviceRGB)!
            var matches = 0
            for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh {
                if let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.5,
                   abs(color.redComponent - expected.redComponent) < 0.04,
                   abs(color.greenComponent - expected.greenComponent) < 0.04,
                   abs(color.blueComponent - expected.blueComponent) < 0.04 { matches += 1 }
            } }
            XCTAssertGreaterThan(matches, 0, "Actual \(name) curve pixels must use configured palette color")
        }
    }

    // Issue42 r2: all strings, values and callbacks below are invented fixtures.
    private func returnHealth(_ raw: String? = "91%", at: Double = 10, capacity: Double? = 91,
                              state: DetailState<ModuleDetail>? = nil,
                              completeness: DetailCompleteness = .complete) -> MonitoringResult {
        let payload = ModuleDetail.batteryHealth(BatteryHealthDetail(presence: .present, cycles: 75,
            rawCondition: "Good", rawMaximumCapacity: raw, capacitySource: raw == nil ? nil : .macOS)!)
        let d = DetailSample(kind: .batteryHealth, state: state ?? .available(payload), capturedAt: at,
                             displayTime: wall, completeness: completeness)!
        return MonitoringResult(samples: [sample("battery.cycles", 75, unit: .count, at: at),
            sample("battery.health", at: at, state: capacity.map { .available(FiniteNumber($0)!) } ?? .unavailable(.failed))], details: [d])!
    }
    private func returnCharge(_ presence: BatteryPresence = .present, at: Double = 10) -> MonitoringResult {
        MonitoringResult(samples: [sample("battery.charge", 50, at: at)], details: [detail(
            .batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: presence == .present ? FiniteNumber(50) : nil, charging: nil)!), at: at)])!
    }
    private func acceptReturnBattery(_ f: Fixture) -> UInt64 {
        let token = f.runtime.subscribe(category: .battery) { _ in }!
        f.runtime.pulse()
        XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge()), true); f.runtime.pulse()
        XCTAssertEqual(f.source(.batteryHealth).terminals.last?(returnHealth()), true); f.runtime.pulse()
        return token
    }
    func testIssue42ActualCompositionFirstAttachAndReturnBefore600ReuseOriginalHealth() {
        let f = Fixture(); let menu = acceptReturnBattery(f)
        f.now = 11; let c = f.controller(); c.attach(); f.flush()
        XCTAssertEqual(c.display.batteryCycles, reading(75))
        XCTAssertEqual(c.display.batteryMaximumCapacity, .value("91%", displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.batteryHealth, reading(91))
        XCTAssertEqual(f.source(.batteryHealth).starts, 1)
        c.detach(); f.now = 12; c.attach(); f.flush()
        XCTAssertEqual(c.display.batteryCycles, reading(75))
        XCTAssertEqual(c.display.batteryMaximumCapacity, .value("91%", displayTime: wall, isStale: false))
        f.now = 609; f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.source(.batteryHealth).starts, 1, "return before 600 seconds cannot require another health acquisition")
        c.detach(); f.runtime.unsubscribe(menu); f.runtime.shutdown()
    }
    func testIssue42CapacityCompleteStaleMissingPartialMeasuringFailureSanitizationAndHeader() {
        let good = ModuleDetail.batteryHealth(BatteryHealthDetail(presence: .present, cycles: 75, rawCondition: "Good", rawMaximumCapacity: "91%", capacitySource: .macOS)!)
        let cases: [(String, MonitoringResult, OverviewTextReading?, OverviewLiveStatus)] = [
            ("non-numeric", returnHealth("9x%", capacity: nil), nil, .live),
            ("raw", returnHealth(capacity: nil), .value("91%", displayTime: wall, isStale: false), .live),
            ("stale", returnHealth(capacity: nil, state: .stale(good)), .value("91%", displayTime: wall, isStale: true), .stale),
            ("missing", returnHealth(nil, capacity: nil), .unavailable(.missingSource), .live),
            ("partial", returnHealth(capacity: nil, completeness: .partial), .unavailable(.missingSource), .live),
            ("measuring", returnHealth(capacity: nil, state: .measuring), .measuring, .measuring),
            ("failed", returnHealth(capacity: nil, state: .unavailable(.failed)), .unavailable(.failed), .live),
            ("sanitize", returnHealth("9\u{0000}\t\n\u{202E}\u{200D}x%", capacity: nil), nil, .live),
            ("empty-after", returnHealth("\u{0000}\u{202E}\u{200D}", capacity: nil), .unavailable(.missingSource), .live),
            ("bound", returnHealth(String(repeating: "x", count: 256), capacity: nil), nil, .live)
        ]
        for (name, result, expected, status) in cases {
            let f = Fixture(); let c = f.controller(); c.attach(); f.flush()
            c.receive(category: .battery, frames: [frame(.batteryHealth, result.samples, details: result.details)])
            f.flush()
            if let expected { XCTAssertEqual(c.display.batteryMaximumCapacity, expected, name) }
            else if case .unavailable = c.display.batteryMaximumCapacity {} else {
                XCTFail("\(name): non-numeric capacity must be unavailable, not sanitized into a reading")
            }
            XCTAssertEqual(c.display.liveStatus, status, name)
            if name == "stale" {
                c.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", state: .measuring)])]); f.flush()
                XCTAssertEqual(c.display.liveStatus, .stale, "stale capacity outranks measuring scalar")
                c.receive(category: .cpu, frames: []); f.flush()
            }
            XCTAssertEqual(c.display.batteryHealth, .unavailable(.failed), "numeric field remains independent")
            c.receive(category: .battery, frames: []); f.flush()
            XCTAssertEqual(c.display.batteryMaximumCapacity, .unavailable(.missingSource), "empty replacement")
            c.detach()
        }
    }
    func testIssue42MissingHealthDetailHasNoConditionOrNumericFallbackAndAbsentTemperatureUnchanged() {
        let f = Fixture(); let c = f.controller(); c.attach(); f.flush()
        c.receive(category: .battery, frames: [frame(.batteryHealth, [sample("battery.health", 91)])]); f.flush()
        XCTAssertEqual(c.display.batteryHealth, reading(91))
        XCTAssertEqual(c.display.batteryMaximumCapacity, .unavailable(.missingSource))
        let h = returnHealth(); let q = returnCharge(.absent)
        c.receive(category: .battery, frames: [frame(.batteryCharge, q.samples, details: q.details), frame(.batteryHealth, h.samples, details: h.details)])
        f.flush(); XCTAssertEqual(c.display.batteryMaximumCapacity, .unavailable(.noBattery))
        XCTAssertEqual(c.display.batteryCycles, .unavailable(.noBattery))
        XCTAssertEqual(c.display.batteryTemperature, .unavailable(.missingSource)); c.detach()
    }
    func testIssue42QueuedRuntimeUpdatesPullCurrentFramesAfterRevocationAtBothDeliveryStages() {
        for action in 0...3 { for deferred in [false, true] {
            let f = Fixture(); let menu = acceptReturnBattery(f)
            let c = f.controller()
            var pending: [(NSView) -> Void] = []
            // Keep the delivery closure itself pending to exercise the final guard and pull.
            c.attach(deliver: { work in pending.append(work) })
            // Force a genuinely new accepted health publication after attachment; this
            // exercises queued valued callbacks even before seed behavior exists.
            f.runtime.refresh(menu); f.runtime.pulse()
            XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge()), true); f.runtime.pulse()
            XCTAssertEqual(f.source(.batteryHealth).terminals.last?(returnHealth()), true); f.runtime.pulse()
            if deferred { f.flush() }
            switch action {
            case 0: f.runtime.refresh(menu)
            case 1: f.runtime.wake(epoch: 1)
            case 2:
                f.now = 40; f.runtime.pulse()
                XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge(.absent, at: 40)), true)
                f.runtime.pulse()
            default: f.runtime.shutdown()
            }
            f.flush()
            let work = pending; pending.removeAll(); work.forEach { $0(NSView()) }
            if case .value = c.display.batteryCycles { XCTFail("queued cycles restored revoked data: action \(action), deferred \(deferred)") }
            if case .value = c.display.batteryMaximumCapacity { XCTFail("queued capacity restored revoked data") }
            c.detach(); f.runtime.shutdown()
        } }
    }

    private func noOpStorage() -> FakePreferencesStorage { let s = FakePreferencesStorage(); s.persists = false; return s }
    func testAppFactoryReceivesIdenticalMenuRuntimeAndReopenUsesResult() {
        let f = Fixture(); var received: [MenuMonitoringRuntime] = []; var shows = 0
        var capturedClock: (() -> Double)?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { _ in },
            showAndActivate: { shows += 1 }, hideWindow: {}), makeContent: WindowNavigationShell.defaultContent,
            externalTaskSnapshot: { .init(taskID: nil, statusText: "", canStop: false) }, requestStop: { _ in }, deliverOnMain: { $0() })
        let app = AppDelegate(preferences: PreferencesStore(persistence: noOpStorage()), runtime: f.runtime,
            controllers: [], clock: { f.now }, mainWindowFactory: { runtime, clock in
                received.append(runtime); capturedClock = clock; return window
            })
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(received.first === f.runtime)
        f.now = 22; XCTAssertEqual(capturedClock?(), 22)
        app.openMainWindow(); XCTAssertEqual(shows, 1)
        XCTAssertFalse(app.handleMainWindowReopen()); XCTAssertEqual(shows, 2)
        window.shutdown()
    }

#if BATTERYBAR_MANUAL_HARNESS
    /// Manual synthetic Overview window; not part of normal builds or test runs. Run with:
    /// BATTERYBAR_OVERVIEW_SYNTHETIC_UI=1 swift test -Xswiftc -DBATTERYBAR_MANUAL_HARNESS --filter OverviewControllerTests/testSyntheticLiveWindowOptIn
    /// It never initializes NSApplication or a native source unless opted in.
    func testSyntheticLiveWindowOptIn() throws {
        guard ProcessInfo.processInfo.environment["BATTERYBAR_OVERVIEW_SYNTHETIC_UI"] == "1" else {
            throw XCTSkip("Explicit synthetic UI opt-in required; no window opened")
        }
        let app = NSApplication.shared
        let f = Fixture(); f.now = 300
        for at in 0...300 {
            let time = Double(at)
            for (name, value, unit) in [("cpu.usage", 25.0, MetricUnit.percent),
                                      ("memory.used", 1.0, .bytes), ("memory.total", 4.0, .bytes),
                                      ("sensors.temperature", 42.0, .celsius),
                                      ("network.download-rate", Double(at), .bytesPerSecond),
                                      ("network.upload-rate", 10.0, .bytesPerSecond)] {
                _ = f.history.append(sample(name, value, unit: unit, at: time), now: time, effectiveInterval: 2)
            }
        }
        var overview: OverviewController?
        var hostWindow: NSWindow?
        var controller: MainWindowController!
        let controls = SyntheticControls()
        controller = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root in
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1040, height: 680),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "BatteryBar synthetic Overview — fixture only"
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 940, height: 660)
            window.appearance = NSAppearance(named: .aqua)
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 1040, height: 680))
            root.frame = NSRect(x: 0, y: 40, width: 1040, height: 640)
            root.autoresizingMask = [.width, .height]; container.addSubview(root)
            let bar = NSStackView(); bar.frame = NSRect(x: 0, y: 0, width: 1040, height: 40)
            for title in ["Current", "Stale", "Unavailable", "Light", "Dark", "Reference", "Minimum", "Overview", "Close fixture"] {
                let button = NSButton(title: title, target: controls, action: #selector(SyntheticControls.activate(_:)))
                button.setAccessibilityLabel("Synthetic fixture: " + title); bar.addArrangedSubview(button)
            }
            container.addSubview(bar); window.contentView = container; hostWindow = window
        }, showAndActivate: { hostWindow?.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true) },
            hideWindow: { hostWindow?.orderOut(nil) }), makeContent: { page in
                if page != .overview { return WindowNavigationShell.defaultContent(page) }
                let c = f.controller { controller.select($0) }; overview = c
                return WindowPageContent(view: c.view, attach: { deliver in
                    c.attach(deliver: deliver); return { c.detach() }
                })
            }, externalTaskSnapshot: { .init(taskID: nil, statusText: "", canStop: false) },
            requestStop: { _ in }, deliverOnMain: { $0() })
        var done = false
        var fixtureID: UInt64 = 10
        func state(_ stale: Bool, unavailable: Bool = false) {
            let state: SampleState = unavailable ? .unavailable(.failed) : stale ? .stale(FiniteNumber(25)!) : .available(FiniteNumber(25)!)
            fixtureID += 1
            overview?.receive(category: .cpu, frames: [frame(.cpuFast, [sample("cpu.usage", at: 300, state: state)], id: fixtureID), processFrame(at: 300, id: fixtureID)])
            let rows: [(ModuleCategory, SourceID, [(String, Double, MetricUnit)])] = [
                (.gpu, .gpuFast, [("gpu.usage", 35, .percent)]),
                (.ram, .memoryFast, [("memory.used", 1, .bytes), ("memory.total", 4, .bytes)]),
                (.sensors, .sensors, [("sensors.temperature", 42, .celsius), ("sensors.fan-speed", 1800, .count)]),
                (.network, .networkFast, [("network.download-rate", 512, .bytesPerSecond), ("network.upload-rate", 128, .bytesPerSecond)]),
                (.battery, .batteryCharge, [("battery.charge", 80, .percent)])]
            for (category, source, metrics) in rows {
                let samples = metrics.map { name, value, unit in
                    sample(name, value, unit: unit, at: 300, state: unavailable ? .unavailable(.failed) : stale ? .stale(FiniteNumber(value)!) : .available(FiniteNumber(value)!))
                }
                overview?.receive(category: category, frames: [frame(source, samples, id: fixtureID)])
            }
            f.flush()
        }
        controls.action = { title in
            switch title {
            case "Current": state(false)
            case "Stale": state(true)
            case "Unavailable": state(false, unavailable: true)
            case "Light": hostWindow?.appearance = NSAppearance(named: .aqua)
            case "Dark": hostWindow?.appearance = NSAppearance(named: .darkAqua)
            case "Reference": hostWindow?.setContentSize(NSSize(width: 1040, height: 680))
            case "Minimum": hostWindow?.setContentSize(NSSize(width: 940, height: 660))
            case "Overview": controller.select(.overview)
            default: done = true
            }
        }
        defer { controller.shutdown(); overview?.detach(); hostWindow?.close(); controls.action = nil }
        controller.open(); f.flush(); state(false)
        XCTAssertNotNil(hostWindow); XCTAssertNotNil(overview)
        print("SYNTHETIC_OVERVIEW_READY window=\(hostWindow?.windowNumber ?? -1) pid=\(ProcessInfo.processInfo.processIdentifier) timeout=300s")
        let deadline = Date().addingTimeInterval(300)
        while !done && Date() < deadline {
            controls.pumpEvents(app, shouldStop: { done || Date() >= deadline })
        }
        print("SYNTHETIC_OVERVIEW_CLEANUP")
    }
    private final class SyntheticControls: NSObject {
        var action: ((String) -> Void)?
        // Bound each batch so timers, redraws, close and the fixture deadline retain turns.
        func pumpEvents(_ app: NSApplication, shouldStop: () -> Bool) {
            let batchDeadline = ProcessInfo.processInfo.systemUptime + 0.008
            var count = 0
            while count < 64 && !shouldStop() {
                let waitUntil = count == 0 ? Date().addingTimeInterval(0.01) : Date()
                guard let event = app.nextEvent(matching: .any, until: waitUntil,
                                               inMode: .default, dequeue: true) else { break }
                app.sendEvent(event)
                count += 1
                if ProcessInfo.processInfo.systemUptime >= batchDeadline { break }
            }
            app.updateWindows()
        }
        @objc func activate(_ sender: NSButton) {
            let started = ProcessInfo.processInfo.systemUptime
            let eventAge = NSApplication.shared.currentEvent.map { max(0, started - $0.timestamp) }
            action?(sender.title)
            let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1_000
            let age = eventAge.map { String(format: "%.1f", $0 * 1_000) } ?? "none"
            print("SYNTHETIC_OVERVIEW_ACTION control=\(sender.title) eventAgeMs=\(age) actionMs=\(String(format: "%.1f", elapsed))")
        }
    }
#endif


    func testEveryControlHasAVoiceOverLabelAndTheKeyChainReachesIt() {
        let f = Fixture(); var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 }, showAndActivate: {}, hideWindow: {}), runtime: f.runtime, clock: { f.now }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        window.open()
        window.select(.overview)
        assertLabelledAndReachableWithTab(root, page: "overview", minimum: 3)
    }
}

extension OverviewControllerTests {
    private func temperaturePort(_ unit: String) -> FakePreferencesStorage {
        var schema = PreferencesSchema(); schema.temperature = unit
        let port = FakePreferencesStorage(schema); port.emptyRestoreIsNil = false
        return port
    }
    /// Replay-capable owner models callbacks already queued before removal/rebinding.
    private final class TemperatureCommands: TopbarCommands {
        var snapshot: TopbarSnapshot
        var callbacks: [UInt64:(UInt64,TopbarSnapshot)->Void] = [:]
        var removed: [UInt64] = []; var next: UInt64 = 0
        init(_ unit: String = "fahrenheit", revision: UInt64 = 0) {
            var schema = PreferencesSchema(); schema.temperature = unit
            snapshot = TopbarSnapshot(schema: schema, revision: revision, rates: [:])
        }
        func observe(_ receive: @escaping (UInt64,TopbarSnapshot)->Void) -> UInt64? {
            next += 1; callbacks[next] = receive; receive(next,snapshot); return next
        }
        func removeObserver(_ token: UInt64) { removed.append(token) }
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {}
        func emitNetwork(_ unit: String, temperature: String = "fahrenheit", revision: UInt64) {
            var schema = snapshot.schema; schema.networkUnit = unit; schema.temperature = temperature
            snapshot = .init(schema: schema,revision: revision,rates: [:])
            callbacks.forEach { token,callback in if !removed.contains(token) { callback(token,snapshot) } }
        }
        func emit(_ unit: String, revision: UInt64, unrelated: Bool = false) {
            var schema = snapshot.schema; schema.temperature = unit
            if unrelated { schema.appearance = "dark" }
            snapshot = TopbarSnapshot(schema: schema,revision: revision,rates: [:])
            callbacks.forEach { token, callback in if !removed.contains(token) { callback(token,snapshot) } }
        }
    }
    private func temperatureText(_ view: NSView, _ id: String = "overview.cpu.temperature") -> String? {
        (allViews(view).first { $0.accessibilityIdentifier() == id } as? NSTextField)?.stringValue
    }
    private func temperatureReady(_ f: Fixture, _ c: OverviewController) {
        f.runtime.pulse()
        XCTAssertFalse(f.source(.sensors).terminals.isEmpty,"Independent sensor invocation readiness")
        XCTAssertEqual(f.source(.sensors).terminals.last?(completionSensors()),true)
        XCTAssertFalse(f.source(.batteryCharge).terminals.isEmpty,"Independent battery presence readiness")
        XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge()),true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(c.display.temperature,reading(65),"Raw Celsius frame remains accepted")
        XCTAssertEqual(c.display.batteryTemperature,reading(30),"Battery presence must qualify temperature")
    }
    func testTemperatureOverviewInitialRevisionZeroCachedDisplayAndHistoryRemainRaw() {
        let f = Fixture(), commands = TemperatureCommands()
        let c = OverviewController(runtime: f.runtime,clock: { f.now },deliverOnMain: { f.queued.append($0) },temperatureCommands: { commands })
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(); temperatureReady(f,c)
        XCTAssertEqual(temperatureText(c.view),"149 °F")
        XCTAssertEqual(temperatureText(c.view,"overview.battery.temperature"),"86 °F")
        c.receive(category: .cpu,frames: [frame(.cpuFast,[sample("cpu.usage")]),processFrame()]); f.flush(); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name),["Synthetic Worker"],"Independent process fixture readiness")
        let names = topCPUVisibleRows(c.view).map(\.name)
        let renderCount = c.renderPassCount, graphCount = c.graphUpdateCount
        let metric = MetricCatalog.standard.resolve("sensors.temperature")!
        let history = f.history.observations(for: metric,window: .oneMinute,now: f.now)
        let display = c.display, geometry = graph(c,"cpu")?.segments
        let starts = f.sources.map { $0.starts }, cancels = f.sources.map { $0.cancels }
        let pulses = f.pulseStarts, stops = f.pulseStops, window = c.selectedWindow
        commands.emit("celsius",revision: 1); f.flush(); f.flush()
        XCTAssertEqual(temperatureText(c.view),"65 °C")
        XCTAssertEqual(c.display,display); XCTAssertEqual(graph(c,"cpu")?.segments,geometry)
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name),names)
        XCTAssertEqual(c.renderPassCount,renderCount); XCTAssertEqual(c.graphUpdateCount,graphCount)
        XCTAssertEqual(f.history.observations(for: metric,window: .oneMinute,now: f.now),history)
        XCTAssertEqual(f.sources.map { $0.starts },starts); XCTAssertEqual(f.sources.map { $0.cancels },cancels)
        XCTAssertEqual(f.pulseStarts,pulses); XCTAssertEqual(f.pulseStops,stops); XCTAssertEqual(c.selectedWindow,window)
        commands.emit("fahrenheit",revision: 2); f.flush(); f.flush()
        XCTAssertEqual(temperatureText(c.view),"149 °F")
        XCTAssertNil(graph(c,"temperature"), "No temperature chart since Issue #491")
        XCTAssertEqual(c.display,display)
        f.now = 15; f.runtime.pulse()
        XCTAssertEqual(f.source(.sensors).terminals.last?(completionSensors(at: 15)),true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(temperatureText(c.view),"149 °F","Ordinary runtime updates retain the selected presentation")
    }
    func testTemperatureOverviewTwoQueuesDetachRebindLatestEqualAndOlderRevisionGuards() {
        let f = Fixture(), first = TemperatureCommands(), second = TemperatureCommands("fahrenheit",revision: 0)
        var owner: any TopbarCommands = first
        var presentations: [() -> Void] = []
        let c = OverviewController(runtime: f.runtime,clock: { f.now },deliverOnMain: { f.queued.append($0) },temperatureCommands: { owner })
        func drain() { for _ in 0..<4 { f.flush(); let q = presentations; presentations.removeAll(); q.forEach { $0() } } }
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(deliver: { action in presentations.append { action(c.view) } }); drain()
        f.runtime.pulse(); XCTAssertEqual(f.source(.sensors).terminals.last?(completionSensors()),true)
        XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge()),true); f.runtime.pulse(); drain()
        XCTAssertEqual(c.display.temperature,reading(65))
        XCTAssertEqual(temperatureText(c.view),"149 °F")
        XCTAssertEqual(first.callbacks.count,1,"Exactly one synchronous preference observer")
        first.emit("celsius",revision: 1); f.flush() // old callback is now held in the second queue
        c.detach(); XCTAssertEqual(first.removed.count,1)
        owner = second; c.attach(deliver: { action in presentations.append { action(c.view) } }); drain()
        XCTAssertEqual(temperatureText(c.view),"149 °F","Reattach resolves new owner and rejects queued old Celsius")
        second.emit("celsius",revision: 3); second.emit("fahrenheit",revision: 2); drain()
        XCTAssertEqual(temperatureText(c.view),"65 °C","Queued older revision cannot overwrite newest unit")
        second.emit("fahrenheit",revision: 3); drain()
        XCTAssertEqual(temperatureText(c.view),"65 °C","Equal revision is rejected")
        let renderCount = c.renderPassCount, graphCount = c.graphUpdateCount
        second.emit("celsius",revision: 4,unrelated: true); drain()
        XCTAssertEqual(c.renderPassCount,renderCount); XCTAssertEqual(c.graphUpdateCount,graphCount)
        XCTAssertEqual(temperatureText(c.view),"65 °C")
        first.emit("fahrenheit",revision: 100)
        first.callbacks.forEach { token, callback in callback(token,first.snapshot) }; drain()
        XCTAssertEqual(temperatureText(c.view),"65 °C","Replaced owner callbacks cannot apply")
    }
    func testTemperatureRealAppFactoryCompositionFirstMeasuredPresentationAndReopen() throws {
        let f = Fixture(), port = temperaturePort("fahrenheit"), store = PreferencesStore(persistence: port)
        var root: NSView?, window: MainWindowController?, labels: [(String?,String?)] = []
        var queued: [() -> Void] = []
        func record() {
            if let root { labels.append((temperatureText(root),temperatureText(root,"overview.battery.temperature"))) }
        }
        let controllers = AppDelegate.makeModules(driver: f.runtime, identify: nil).map { ModuleController(module: $0,runtime: f.runtime,ui: .init(configure: { _,_,_ in },setVisible: { _ in },apply: { _,_ in })) }
        let app = AppDelegate(preferences: store,runtime: f.runtime,controllers: controllers,clock: { f.now },mainWindowFactory: { runtime,clock in
            XCTAssertTrue(runtime === f.runtime)
            let composed = MainWindowController.compose(host: .init(configureAccessory: {},createWindow: { root = $0; record() },showAndActivate: { record() },hideWindow: {}),runtime: runtime,clock: clock,deliverOnMain: { work in queued.append { work(); record() } })
            window = composed; return composed
        })
        defer { window?.shutdown(); controllers.forEach { $0.shutdown() }; f.runtime.shutdown() }
        XCTAssertNoThrow(try app.startMonitoring()); app.openMainWindow()
        func drain() { for _ in 0..<5 { let work = queued; queued.removeAll(); work.forEach { $0() } } }
        drain(); f.runtime.pulse()
        XCTAssertFalse(f.source(.sensors).terminals.isEmpty,"Real composition subscribed Sensors")
        XCTAssertEqual(f.source(.sensors).terminals.last?(completionSensors()),true)
        XCTAssertEqual(f.source(.batteryCharge).terminals.last?(returnCharge()),true)
        f.runtime.pulse(); drain(); record()
        let numeric = labels.filter { $0.0?.contains("65") == true || $0.0?.contains("149") == true }
        XCTAssertFalse(numeric.isEmpty,"First numeric host delivery was observed")
        XCTAssertEqual(numeric.first?.0,"149 °F")
        let batteryNumeric = labels.filter { $0.1 == "86 °F" || $0.1 == "30 °C" }
        XCTAssertFalse(batteryNumeric.isEmpty,"First measured battery label was observed after qualified presence")
        XCTAssertEqual(batteryNumeric.first?.1,"86 °F")
        XCTAssertFalse(labels.contains { $0.0 == "65 °C" || $0.1 == "30 °C" },"Stored Fahrenheit cannot flash numeric Celsius")
        // Changed on a page, through the shared settings owner.
        let owner = try XCTUnwrap(app.topbarCommands)
        XCTAssertNoThrow(try owner.setTemperatureUnit(.celsius, expectedRevision: owner.snapshot.revision))
        drain(); record()
        XCTAssertEqual(store.live?.temperature,"celsius"); XCTAssertEqual(temperatureText(root ?? NSView()),"65 °C")
        window?.close(); app.openMainWindow(); drain(); record()
        XCTAssertEqual(temperatureText(root ?? NSView()),"65 °C")
        let reopenedStore = PreferencesStore(persistence: port); XCTAssertNoThrow(try reopenedStore.open())
        XCTAssertEqual(reopenedStore.live?.temperature,"celsius")
    }
}

// Issue48 prospective tests intentionally use existing view inspection, no future view API.
extension OverviewControllerTests {
    private func networkResult(at: Double = 10, down: SampleState? = nil, up: SampleState? = nil) -> MonitoringResult {
        let payload = NetworkTrafficDetail(downRate: FiniteNumber(1250),upRate: FiniteNumber(125000),totalIn: 1_000_000,totalOut: 2_000_000,coverage: .complete)!
        return MonitoringResult(samples: [sample("network.download-rate",1250,unit: .bytesPerSecond,at: at,state: down),
            sample("network.upload-rate",125000,unit: .bytesPerSecond,at: at,state: up)],details: [detail(.networkTraffic(payload),at: at)])!
    }
    private func networkReady(_ f: Fixture, _ c: OverviewController) {
        f.runtime.pulse()
        XCTAssertFalse(f.source(.networkFast).terminals.isEmpty,"Independent actual Network invocation readiness")
        XCTAssertEqual(f.source(.networkFast).terminals.last?(networkResult()),true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(c.display.download,reading(1250)); XCTAssertEqual(c.display.upload,reading(125000))
    }
    private func assertNetworkText(_ c: OverviewController, _ down: String, _ up: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(temperatureText(c.view,"overview.download"),down,file: file,line: line)
        XCTAssertEqual(temperatureText(c.view,"overview.upload"),up,file: file,line: line)
    }
    func testNetworkInitialBitsAndCachedMixedRetainedValuesPreserveHistoryRefreshAndGeometry() {
        let f = Fixture(), commands = TemperatureCommands()
        commands.emitNetwork("bits",revision: 0)
        let c = OverviewController(runtime: f.runtime,clock: { f.now },deliverOnMain: { f.queued.append($0) },temperatureCommands: { commands })
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(); networkReady(f,c); temperatureReady(f,c)
        assertNetworkText(c,"10 Kb/s","1 Mb/s")
        XCTAssertEqual(temperatureText(c.view),"149 °F")
        // Establish actual return fallback from the accepted Network and Sensors values.
        c.detach()
        XCTAssertEqual(f.requests(.networkFast),0); XCTAssertEqual(f.requests(.sensors),0)
        f.now = 11; c.attach(); f.flush(); f.flush()
        XCTAssertEqual(c.display.download,reading(1250),"Actual return retains original download value and wall time")
        XCTAssertEqual(c.display.upload,reading(125000),"Actual return retains original upload value and wall time")
        XCTAssertEqual(c.display.temperature,reading(65),"Actual return retains original temperature and wall time")
        // Genuine accepted measuring download retains its old value/time; upload remains a stale accepted value.
        // The connection read shares the Network family's slot (Issue #439): finish the one in flight first.
        f.now = 15; releaseConnectionRead(f); f.runtime.pulse()
        XCTAssertEqual(f.source(.networkFast).terminals.last?(networkResult(at: 15,down: .measuring,up: .stale(FiniteNumber(125000)!))),true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(c.display.download,reading(1250,stale: true))
        XCTAssertEqual(c.display.upload,reading(125000,stale: true))
        assertNetworkText(c,"10 Kb/s","1 Mb/s")
        // Detach clears process projection; seed it after return and runtime deliveries.
        c.receive(category: .cpu,frames: [frame(.cpuFast,[sample("cpu.usage",at: 15)]),processFrame(at: 15)]); f.flush(); f.flush()
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name),["Synthetic Worker"])
        let display = c.display, renders = c.renderPassCount, updates = c.graphUpdateCount
        let geometry = graphs(c).map(\.segments), names = topCPUVisibleRows(c.view).map(\.name)
        let window = c.selectedWindow, starts = f.sources.map { $0.starts }, cancels = f.sources.map { $0.cancels }
        let pulses = f.pulseStarts, stops = f.pulseStops
        let downID = MetricCatalog.standard.resolve("network.download-rate")!, upID = MetricCatalog.standard.resolve("network.upload-rate")!
        let downHistory = f.history.observations(for: downID,window: .oneMinute,now: f.now)
        let upHistory = f.history.observations(for: upID,window: .oneMinute,now: f.now)
        commands.emitNetwork("bytes",revision: 1); f.flush(); f.flush()
        assertNetworkText(c,"1.3 KB/s","125 KB/s")
        XCTAssertEqual(temperatureText(c.view),"149 °F","Network edit preserves Fahrenheit")
        XCTAssertTrue(graph(c,"download")?.accessibilityLabel()?.hasPrefix("Download Bytes per second") == true)
        XCTAssertTrue(graph(c,"upload")?.accessibilityLabel()?.hasPrefix("Upload Bytes per second") == true)
        commands.emitNetwork("bits",temperature: "celsius",revision: 2); f.flush(); f.flush()
        assertNetworkText(c,"10 Kb/s","1 Mb/s"); XCTAssertEqual(temperatureText(c.view),"65 °C")
        XCTAssertTrue(graph(c,"download")?.accessibilityLabel()?.hasPrefix("Download Bits per second") == true)
        XCTAssertTrue(graph(c,"upload")?.accessibilityLabel()?.hasPrefix("Upload Bits per second") == true)
        XCTAssertFalse(graph(c,"download")?.accessibilityLabel()?.contains("Bytes per second") == true,"Prefixes must replace, never accumulate")
        let label = graph(c,"download")?.accessibilityLabel()
        commands.emitNetwork("bits",temperature: "fahrenheit",revision: 3); f.flush(); f.flush()
        assertNetworkText(c,"10 Kb/s","1 Mb/s"); XCTAssertEqual(graph(c,"download")?.accessibilityLabel(),label)
        XCTAssertEqual(c.display,display); XCTAssertEqual(c.renderPassCount,renders); XCTAssertEqual(c.graphUpdateCount,updates)
        XCTAssertEqual(graphs(c).map(\.segments),geometry); XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name),names)
        XCTAssertEqual(c.selectedWindow,window); XCTAssertEqual(f.sources.map { $0.starts },starts); XCTAssertEqual(f.sources.map { $0.cancels },cancels)
        XCTAssertEqual(f.pulseStarts,pulses); XCTAssertEqual(f.pulseStops,stops)
        XCTAssertEqual(f.history.observations(for: downID,window: .oneMinute,now: f.now),downHistory)
        XCTAssertEqual(f.history.observations(for: upID,window: .oneMinute,now: f.now),upHistory)
    }
    func testNetworkLatestBothQueuesSameUnitInvalidationDetachRebindAndLateCallbacks() {
        let f = Fixture(), first = TemperatureCommands(), second = TemperatureCommands("celsius")
        first.emitNetwork("bits",revision: 0); second.emitNetwork("bytes",temperature: "celsius",revision: 0)
        var owner: (any TopbarCommands)? = first
        var deliveries: [() -> Void] = []
        let c = OverviewController(runtime: f.runtime,clock: { f.now },deliverOnMain: { f.queued.append($0) },temperatureCommands: { owner })
        func drain() { for _ in 0..<5 { f.flush(); let work = deliveries; deliveries.removeAll(); work.forEach { $0() } } }
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(deliver: { action in deliveries.append { action(c.view) } }); drain()
        f.runtime.pulse()
        XCTAssertFalse(f.source(.networkFast).terminals.isEmpty,"Independent Network queue fixture readiness")
        XCTAssertEqual(f.source(.networkFast).terminals.last?(networkResult()),true)
        f.runtime.pulse(); drain()
        XCTAssertEqual(c.display.download,reading(1250)); XCTAssertEqual(c.display.upload,reading(125000))
        assertNetworkText(c,"10 Kb/s","1 Mb/s"); XCTAssertEqual(first.callbacks.count,1)
        // Latest revision checked before entering the second queue.
        first.emitNetwork("bytes",revision: 1); first.emitNetwork("bits",revision: 2); drain()
        assertNetworkText(c,"10 Kb/s","1 Mb/s")
        // Same-unit newer revision invalidates older changed work already held in delivery queue.
        first.emitNetwork("bytes",revision: 3); f.flush()
        XCTAssertFalse(deliveries.isEmpty,"Independent second-queue callback reached")
        first.emitNetwork("bits",revision: 4); drain()
        assertNetworkText(c,"10 Kb/s","1 Mb/s")
        first.emitNetwork("bytes",revision: 6); first.emitNetwork("bits",revision: 5); drain()
        assertNetworkText(c,"1.3 KB/s","125 KB/s")
        first.emitNetwork("bits",revision: 6); drain(); assertNetworkText(c,"1.3 KB/s","125 KB/s")
        first.emitNetwork("bits",revision: 7); f.flush()
        c.detach(); XCTAssertEqual(first.removed.count,1)
        owner = second; c.attach(deliver: { action in deliveries.append { action(c.view) } }); drain()
        // Reattach uses retained actual Network source values with the new owner revision zero.
        assertNetworkText(c,"1.3 KB/s","125 KB/s"); XCTAssertEqual(second.callbacks.count,1)
        first.emitNetwork("bits",revision: 100)
        first.callbacks.forEach { token,callback in callback(token,first.snapshot) }; drain()
        assertNetworkText(c,"1.3 KB/s","125 KB/s")
        second.emitNetwork("bits",temperature: "celsius",revision: 1); drain(); assertNetworkText(c,"10 Kb/s","1 Mb/s")
        c.detach(); owner = nil; c.attach(deliver: { action in deliveries.append { action(c.view) } }); drain()
        assertNetworkText(c,"1.3 KB/s","125 KB/s")
        let render = c.renderPassCount
        second.emitNetwork("bits",revision: 90)
        second.callbacks.forEach { token,callback in callback(token,second.snapshot) }; drain()
        assertNetworkText(c,"1.3 KB/s","125 KB/s"); XCTAssertEqual(c.renderPassCount,render)
    }
    func testNetworkRealAppFactorySavedBitsFirstNumericCommitAndReopen() throws {
        let f = Fixture(), port = temperaturePort("fahrenheit")
        var schema = PreferencesSchema(); schema.temperature = "fahrenheit"; schema.networkUnit = "bits"
        port.bytes = try! JSONEncoder().encode(schema)
        let store = PreferencesStore(persistence: port)
        var root: NSView?, window: MainWindowController?, labels: [String] = [], queued: [() -> Void] = []
        func record() { if let root, let text = temperatureText(root,"overview.download") { labels.append(text) } }
        let controllers = AppDelegate.makeModules(driver: f.runtime, identify: nil).map { ModuleController(module: $0,runtime: f.runtime,ui: .init(configure: { _,_,_ in },setVisible: { _ in },apply: { _,_ in })) }
        let app = AppDelegate(preferences: store,runtime: f.runtime,controllers: controllers,clock: { f.now },mainWindowFactory: { runtime,clock in
            let composed = MainWindowController.compose(host: .init(configureAccessory: {},createWindow: { root = $0; record() },showAndActivate: { record() },hideWindow: {}),runtime: runtime,clock: clock,deliverOnMain: { work in queued.append { work(); record() } })
            window = composed; return composed
        })
        defer { window?.shutdown(); controllers.forEach { $0.shutdown() }; f.runtime.shutdown() }
        func drain() { for _ in 0..<5 { let work = queued; queued.removeAll(); work.forEach { $0() } } }
        XCTAssertNoThrow(try app.startMonitoring()); app.openMainWindow(); drain(); f.runtime.pulse()
        XCTAssertFalse(f.source(.networkFast).terminals.isEmpty,"Real composition subscribed Network")
        XCTAssertEqual(f.source(.networkFast).terminals.last?(networkResult()),true)
        f.runtime.pulse(); drain(); record()
        let numeric = labels.filter { $0 == "10 Kb/s" || $0 == "1.3 KB/s" }
        XCTAssertFalse(numeric.isEmpty,"Actual first numeric host callback reached")
        XCTAssertEqual(numeric.first,"10 Kb/s"); XCTAssertFalse(labels.contains("1.3 KB/s"),"Saved bits cannot flash numeric bytes")
        // Changed on a page, through the shared settings owner.
        let owner = try XCTUnwrap(app.topbarCommands)
        XCTAssertNoThrow(try owner.setNetworkUnit(.bytes, expectedRevision: owner.snapshot.revision))
        drain(); record(); XCTAssertEqual(store.live?.networkUnit,"bytes")
        XCTAssertEqual(temperatureText(root ?? NSView(),"overview.download"),"1.3 KB/s")
        window?.close(); app.openMainWindow(); drain()
        XCTAssertEqual(temperatureText(root ?? NSView(),"overview.download"),"1.3 KB/s")
        let reopened = PreferencesStore(persistence: port); XCTAssertNoThrow(try reopened.open())
        XCTAssertEqual(reopened.live?.networkUnit,"bytes"); XCTAssertEqual(reopened.live?.temperature,"fahrenheit")
    }
}

// Issue #439 (B1): the Network card reads the connection detail only while the page is shown.
extension OverviewControllerTests {
    private func interfaceResult(_ payload: NetworkInterfaceDetail, at: Double = 10) -> MonitoringResult {
        MonitoringResult(samples: [], details: [detail(.networkInterface(payload), at: at)])!
    }
    /// Answers a connection read in flight, as the fast native read does, so the Network family's slot is free.
    private func releaseConnectionRead(_ f: Fixture) {
        let unsupported = DetailSample(kind: .networkInterface, state: .unavailable(.unsupported), capturedAt: f.now,
                                       displayTime: wall, completeness: .complete)!
        _ = f.source(.networkDetail).terminals.last?(MonitoringResult(samples: [], details: [unsupported])!)
    }
    /// The traffic read runs first; the connection read shares its family and starts after it.
    private func connectionReady(_ f: Fixture) -> ((MonitoringResult) -> Bool)? {
        networkReadyWithoutView(f)
        for _ in 0..<3 where f.source(.networkDetail).terminals.isEmpty { f.runtime.pulse() }
        return f.source(.networkDetail).terminals.last
    }
    private func networkReadyWithoutView(_ f: Fixture) {
        f.runtime.pulse()
        XCTAssertEqual(f.source(.networkFast).terminals.last?(networkResult()), true, "traffic read")
        f.runtime.pulse()
    }

    func testTheShownPageReadsTheConnection() {
        let f = Fixture(); let c = f.controller()
        c.attach()
        let terminal = connectionReady(f)
        XCTAssertNotNil(terminal, "the shown Overview starts the connection read")
        let payload = NetworkInterfaceDetail(bsdName: "en0", displayName: "Wi-Fi", ipv4: "192.168.1.5",
                                             router: "192.168.1.1", kind: .wifi)!
        XCTAssertEqual(terminal?(interfaceResult(payload)), true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(c.display.connection, .connected(kind: .wifi, name: "Wi-Fi", localIP: "192.168.1.5",
                                                        router: "192.168.1.1", isStale: false))
        c.detach(); f.runtime.shutdown()
    }

    func testNoPrimaryInterfaceIsNotConnected() {
        let f = Fixture(); let c = f.controller()
        c.attach()
        let payload = NetworkInterfaceDetail(bsdName: nil, displayName: nil, ipv4: nil, router: nil)!
        XCTAssertEqual(connectionReady(f)?(interfaceResult(payload)), true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(c.display.connection, .notConnected)
        c.detach(); f.runtime.shutdown()
    }

    func testAnUnreadableConnectionIsShownAsSuch() {
        let f = Fixture(); let c = f.controller()
        c.attach()
        let failed = MonitoringResult(samples: [], details: [DetailSample(kind: .networkInterface, state: .unavailable(.failed),
            capturedAt: 10, displayTime: wall, completeness: .complete)!])!
        XCTAssertEqual(connectionReady(f)?(failed), true)
        f.runtime.pulse(); f.flush(); f.flush()
        XCTAssertEqual(c.display.connection, .unavailable(.failed))
        c.detach(); f.runtime.shutdown()
    }

    func testTheShownPageSaysMeasuringUntilTheFirstConnectionRead() {
        let f = Fixture(); let c = f.controller()
        c.attach(); f.flush(); f.flush()
        XCTAssertEqual(c.display.connection, .measuring, "a shown page waiting for its read")
        c.detach(); f.runtime.shutdown()
    }

    func testAnOldConnectionReadingIsMarkedOld() {
        let f = Fixture(); let c = f.controller()
        c.attach(); f.flush()
        let payload = NetworkInterfaceDetail(bsdName: "en0", displayName: "Wi-Fi", ipv4: "192.168.1.5",
                                             router: "192.168.1.1", kind: .wifi)!
        let old = DetailSample(kind: .networkInterface, state: .stale(.networkInterface(payload)), capturedAt: 10,
                               displayTime: wall, completeness: .complete)!
        f.now = 31
        c.receive(category: .network, frames: [frame(.networkFast, networkResult(at: 31).samples, details: networkResult(at: 31).details,
                                                     id: 50, generation: 9),
                                               frame(.networkDetail, details: [old], id: 51, generation: 9)])
        f.flush()
        XCTAssertEqual(c.display.connection, .connected(kind: .wifi, name: "Wi-Fi", localIP: "192.168.1.5",
                                                        router: "192.168.1.1", isStale: true))
        XCTAssertEqual(c.display.liveStatus, .stale, "the page says some of what it shows is old")
        c.detach(); f.runtime.shutdown()
    }

    func testAnotherNetworkConsumerKeepsItsConnectionReadsAfterTheOverviewHides() {
        let f = Fixture(); let c = f.controller()
        let popover = f.runtime.subscribe(category: .network) { _ in }
        XCTAssertNotNil(popover)
        if let popover { f.runtime.setMenuOpen(popover, open: true) }
        XCTAssertEqual(f.requests(.networkDetail), 1, "the popover alone")
        c.attach()
        XCTAssertEqual(f.requests(.networkDetail), 2, "the popover and the Overview")
        c.detach()
        XCTAssertEqual(f.requests(.networkDetail), 1, "hiding the Overview leaves the popover's read")
        if let popover { f.runtime.unsubscribe(popover) }
        f.runtime.shutdown()
    }

    func testHidingThePageStopsTheConnectionRead() {
        let f = Fixture(); let c = f.controller()
        c.attach()
        XCTAssertNotNil(connectionReady(f))
        XCTAssertGreaterThan(f.requests(.networkDetail), 0, "registered while shown")
        c.detach()
        XCTAssertEqual(f.requests(.networkDetail), 0, "a hidden page asks for no connection reads")
        XCTAssertEqual(c.display.connection, .unavailable(.missingSource), "and claims nothing")
        f.runtime.shutdown()
    }
}

private extension FakeSource {
    var starts: Int { startTimes.count }
}

// MARK: - Issue #491: the temperature moves into the CPU card

extension OverviewControllerTests {
    func testTheOverviewDrawsNoTemperatureGraph() {
        let f = Fixture(); let c = f.controller(); c.attach(); f.flush()
        XCTAssertEqual(graphs(c).map { $0.accessibilityIdentifier() },
                       ["overview.sparkline.cpu", "overview.sparkline.memory", "overview.sparkline.download", "overview.sparkline.upload"])
        c.detach(); f.runtime.shutdown()
    }

    func testAMacIsFanlessOnlyWhenTheSensorsListNoFanAndNoSpeedWasRead() {
        let f = Fixture(); let c = f.controller(); c.attach()
        func sensors(_ fans: [FanRecord], speed: SampleState, id: UInt64, stale: Bool = false,
                     completeness: DetailCompleteness = .complete, withDetail: Bool = true) {
            let payload = SensorsDetail(hidCapability: .available, cpuMaximum: FiniteNumber(65), cpuAverage: FiniteNumber(60),
                                        ssd: nil, battery: nil, fans: fans)!
            c.receive(category: .sensors, frames: [frame(.sensors, [sample("sensors.temperature", 65, unit: .celsius),
                sample("sensors.fan-speed", unit: .count, state: speed)],
                details: withDetail ? [detail(.sensors(payload), stale: stale, completeness: completeness)] : [], id: id)])
            f.flush()
        }
        sensors([], speed: .unavailable(.failed), id: 1)
        XCTAssertTrue(c.display.fanless, "no fan listed and no speed read")
        XCTAssertEqual(ovText(c.view, "overview.cpu.temperature"), "65 °C")
        XCTAssertNil(ovText(c.view, "overview.cpu.fan"), "the temperature shows alone")
        let fan = FanRecord(rpm: FiniteNumber(1200)!, maximum: nil)!
        sensors([fan], speed: .available(FiniteNumber(1200)!), id: 2)
        XCTAssertFalse(c.display.fanless)
        XCTAssertEqual(ovText(c.view, "overview.cpu.fan"), "1,200 rpm")
        sensors([], speed: .available(FiniteNumber(0)!), id: 3)
        XCTAssertFalse(c.display.fanless, "a speed that was read is shown")
        sensors([fan], speed: .unavailable(.failed), id: 4)
        XCTAssertFalse(c.display.fanless, "a listed fan keeps its Fan title")
        sensors([], speed: .unavailable(.failed), id: 5, stale: true)
        XCTAssertTrue(c.display.fanless, "an old reading still lists no fan")
        sensors([], speed: .unavailable(.failed), id: 6, completeness: .partial)
        XCTAssertTrue(c.display.fanless, "a partly read sensor list (an unreadable HID name) still lists the fans")
        sensors([fan], speed: .unavailable(.failed), id: 7, completeness: .partial)
        XCTAssertFalse(c.display.fanless)
        sensors([], speed: .unavailable(.failed), id: 8, withDetail: false)
        XCTAssertFalse(c.display.fanless, "without a sensor list nothing says the Mac has no fan")
        c.detach(); f.runtime.shutdown()
    }
}

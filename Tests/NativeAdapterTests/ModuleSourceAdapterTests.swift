import Foundation
import XCTest
@testable import BatteryBarCore

/// Prospective Core constructor checks only; no native parsing/acquisition proof.
final class ModuleSourceAdapterValueTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 1234)
    private func number(_ value: Double) -> FiniteNumber { FiniteNumber(value)! }
    private func rejected<T>(_ id: String, _ value: @autoclosure () -> T?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(value(), id, file: file, line: line)
    }
    private func accepted<T>(_ id: String, _ value: @autoclosure () -> T?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(value(), id, file: file, line: line)
    }
    private func cpu(_ user: Double = 30, _ system: Double = 20, _ idle: Double = 50, loads: [FiniteNumber?]? = nil, levels: [CPULevel] = [], verified: Bool = false) -> CPUDetail? {
        CPUDetail(userPercent: number(user), systemPercent: number(system), idlePercent: number(idle), loadAverages: loads ?? [number(0), nil, number(1e100)], topologyVerified: verified, levels: levels)
    }
    private func gpu(_ device: Double?, renderer: Double? = nil, tiler: Double? = nil, cores: UInt32? = nil, model: String? = nil) -> GPUDetail? {
        GPUDetail(model: model, cores: cores, devicePercent: device.map(number), rendererPercent: renderer.map(number), tilerPercent: tiler.map(number), memoryBytes: UInt64.max)
    }
    private func memory(total: UInt64 = 100, used: UInt64 = 70, app: UInt64 = 40, wired: UInt64 = 20, compressed: UInt64 = 10, free: Double? = nil) -> MemoryDetail? {
        MemoryDetail(total: total, app: app, wired: wired, compressed: compressed, cached: 10, used: used, swap: nil, pressureLevel: Int32.max, freePercent: free.map(number))
    }
    private func sensors(_ value: Double?, field: Int, fans: [FanRecord] = []) -> SensorsDetail? {
        let v = value.map(number)
        return SensorsDetail(hidCapability: .available, cpuMaximum: field == 0 ? v : nil, cpuAverage: field == 1 ? v : nil, ssd: field == 2 ? v : nil, battery: field == 3 ? v : nil, fans: fans)
    }
    private var process: ProcessRecord { ProcessRecord(rawExecutableName: "synthetic", cpuPercent: number(150))! }
    private var interface: NetworkInterfaceDetail { NetworkInterfaceDetail(bsdName: nil, displayName: nil, ipv4: nil)! }
    private func detail(_ kind: DetailKind = .networkInterface, payload: ModuleDetail? = nil, captured: Double = 12, date: Date? = nil) -> DetailSample? {
        DetailSample(kind: kind, state: .available(payload ?? .networkInterface(interface)), capturedAt: captured, displayTime: date ?? wall, completeness: .complete)
    }
    private var sample: MetricSample {
        MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent, state: .available(number(0)), capturedAt: 12, displayTime: wall)!
    }
    func testCPUPercentageAndLoadDomains() {
        for value in [0.0, 100, 12.5] {
            accepted("CPU.user.valid.\(value)", cpu(value))
            accepted("CPU.system.valid.\(value)", cpu(30, value))
            accepted("CPU.idle.valid.\(value)", cpu(30, 20, value))
        }
        for value in [-Double.leastNonzeroMagnitude, 100.0.nextUp] {
            rejected("CPU.user.outside.\(value)", cpu(value))
            rejected("CPU.system.outside.\(value)", cpu(30, value))
            rejected("CPU.idle.outside.\(value)", cpu(30, 20, value))
            rejected("CPU.level.busy.outside.\(value)", CPULevel(name: "P", cpuIndices: [0], busyPercent: number(value)))
        }
        for count in [0, 2, 4] { rejected("CPU.load.count.\(count)", cpu(loads: Array(repeating: nil, count: count))) }
        for index in 0..<3 {
            var loads: [FiniteNumber?] = [nil, nil, nil]; loads[index] = number(-1)
            rejected("CPU.load.negative.slot\(index)", cpu(loads: loads))
        }
        accepted("CPU.load.zero.large.missing", cpu())
        accepted("CPU.level.busy.zero", CPULevel(name: "P", cpuIndices: [0], busyPercent: number(0)))
        accepted("CPU.level.busy.hundred", CPULevel(name: "P", cpuIndices: [0], busyPercent: number(100)))
    }
    func testGPUPercentageAndCoreDomains() {
        for value in [0.0, 100, 12.75] {
            accepted("GPU.device.valid.\(value)", gpu(value))
            accepted("GPU.renderer.valid.\(value)", gpu(nil, renderer: value))
            accepted("GPU.tiler.valid.\(value)", gpu(nil, tiler: value))
        }
        for value in [-Double.leastNonzeroMagnitude, 100.0.nextUp] {
            rejected("GPU.device.outside.\(value)", gpu(value))
            rejected("GPU.renderer.outside.\(value)", gpu(nil, renderer: value))
            rejected("GPU.tiler.outside.\(value)", gpu(nil, tiler: value))
        }
        rejected("GPU.cores.zero", gpu(nil, cores: 0))
        accepted("GPU.cores.uint32max.memory.uint64max", gpu(nil, cores: UInt32.max, model: "Fixture GPU"))
        accepted("GPU.missing.device.model.survives", gpu(nil, model: "Fixture GPU"))
    }
    func testMemorySwapAndCapacityDomains() {
        accepted("MEM.used.over.total.bytecounts", memory(total: 50))
        accepted("MEM.free.zero", memory(free: 0))
        accepted("MEM.free.hundred", memory(free: 100))
        rejected("MEM.total.zero", memory(total: 0))
        for value in [-1.0, 101] { rejected("MEM.free.outside.\(value)", memory(free: value)) }
        // Used is the checked app+wired+compressed sum, even when greater than total.
        rejected("MEM.used.aggregate.mismatch", memory(used: 71))
        rejected("MEM.used.aggregate.overflow", memory(used: 0, app: UInt64.max, wired: 1, compressed: 0))
        accepted("MEM.swap.zero.zero", MemorySwap(used: 0, total: 0))
        accepted("MEM.swap.equal", MemorySwap(used: 100, total: 100))
        rejected("MEM.swap.used.over.total", MemorySwap(used: 101, total: 100))
        accepted("DISK.capacity.zero.used", DiskCapacityDetail(used: 0, total: 100, free: 100))
        accepted("DISK.capacity.zero.free", DiskCapacityDetail(used: 100, total: 100, free: 0))
        rejected("DISK.capacity.zero.total", DiskCapacityDetail(used: 0, total: 0, free: 0))
        rejected("DISK.capacity.sum.mismatch", DiskCapacityDetail(used: 2, total: 100, free: 99))
        rejected("DISK.capacity.sum.overflow", DiskCapacityDetail(used: UInt64.max, total: 1, free: 2))
    }
    func testSensorsFansChargeCyclesAndProcessDomains() {
        for field in 0..<4 {
            for value in [-40.0, 150] { rejected("HID.field\(field).endpoint.\(value)", sensors(value, field: field)) }
            for value in [(-40.0).nextUp, 150.0.nextDown, 0] { accepted("HID.field\(field).inside.\(value)", sensors(value, field: field)) }
        }
        for value in [0.0, 100000] { accepted("FAN.rpm.valid.\(value)", FanRecord(rpm: number(value), maximum: number(0))) }
        accepted("FAN.maximum.below.rpm.allowed", FanRecord(rpm: number(100), maximum: number(1)))
        for value in [-1.0, 100000.0.nextUp] {
            rejected("FAN.rpm.outside.\(value)", FanRecord(rpm: number(value), maximum: nil))
            rejected("FAN.maximum.outside.\(value)", FanRecord(rpm: number(0), maximum: number(value)))
        }
        for value in [0.0, 50, 100] { accepted("CHARGE.valid.\(value)", BatteryChargeDetail(presence: .present, chargePercent: number(value), charging: nil)) }
        for value in [-1.0, 100.0.nextUp, 49.5] { rejected("CHARGE.normalized.integer.outside.\(value)", BatteryChargeDetail(presence: .present, chargePercent: number(value), charging: nil)) }
        for value: UInt32 in [0, 100000] { accepted("CYCLES.valid.\(value)", BatteryHealthDetail(presence: .present, cycles: value, rawCondition: "Good", rawMaximumCapacity: "100%", capacitySource: .macOS)) }
        rejected("CYCLES.over.limit", BatteryHealthDetail(presence: .present, cycles: 100001, rawCondition: nil, rawMaximumCapacity: nil))
        for value in [0.0, 100, 150, 1e100] { accepted("PROCESS.cpu.valid.\(value)", ProcessRecord(rawExecutableName: "fixture", cpuPercent: number(value))) }
        rejected("PROCESS.cpu.negative", ProcessRecord(rawExecutableName: "fixture", cpuPercent: number(-1)))
        accepted("CHARGE.absent.missing", BatteryChargeDetail(presence: .absent, chargePercent: nil, charging: nil))
        accepted("CHARGE.unknown.missing", BatteryChargeDetail(presence: .unknown, chargePercent: nil, charging: nil))
        accepted("SENSORS.unavailable.capability", SensorsDetail(hidCapability: .unavailable, cpuMaximum: nil, cpuAverage: nil, ssd: nil, battery: nil, fans: []))
    }
    func testTrafficRateDomainsAndMatchingPayloadControls() {
        for value in [0.0, 1e100] {
            accepted("RATE.down.valid.\(value)", NetworkTrafficDetail(downRate: number(value), upRate: nil, totalIn: UInt64.max, totalOut: 0, coverage: .complete))
            accepted("RATE.up.valid.\(value)", NetworkTrafficDetail(downRate: nil, upRate: number(value), totalIn: 0, totalOut: UInt64.max, coverage: .complete))
        }
        rejected("RATE.down.negative", NetworkTrafficDetail(downRate: number(-1), upRate: nil, totalIn: 0, totalOut: 0, coverage: .complete))
        rejected("RATE.up.negative", NetworkTrafficDetail(downRate: nil, upRate: number(-1), totalIn: 0, totalOut: 0, coverage: .complete))
        let values: [(DetailKind,ModuleDetail)] = [
            (.cpu,.cpu(cpu()!)), (.gpu,.gpu(gpu(nil)!)), (.memory,.memory(memory()!)),
            (.diskCapacity,.diskCapacity(DiskCapacityDetail(used: 0, total: 1, free: 1)!)),
            (.networkTraffic,.networkTraffic(NetworkTrafficDetail(downRate: number(0), upRate: nil, totalIn: 0, totalOut: nil, coverage: .unavailable)!)),
            (.networkInterface,.networkInterface(interface)), (.sensors,.sensors(sensors(nil, field: 0)!)),
            (.batteryCharge,.batteryCharge(BatteryChargeDetail(presence: .unknown, chargePercent: nil, charging: nil)!)),
            (.batteryHealth,.batteryHealth(BatteryHealthDetail(presence: .unknown, cycles: nil, rawCondition: nil, rawMaximumCapacity: nil)!)),
            (.processes,.processes(ProcessDetail(records: [process])!))
        ]
        for (kind,payload) in values {
            accepted("DETAIL.payload.match.available.\(kind)", detail(kind, payload: payload))
            accepted("DETAIL.payload.match.stale.\(kind)", DetailSample(kind: kind, state: .stale(payload), capturedAt: 12, displayTime: wall, completeness: .partial))
        }
        accepted("BATCH.details.ten.unique", MonitoringResult(samples: [], details: values.map { detail($0.0, payload: $0.1)! }))
    }
    func testLabelsAndCollectionBounds() {
        let scalarEdge = String(repeating: "a", count: 256)
        // U+1F642 is four UTF8 bytes: 256 scalars == 1024 bytes, accepted exactly.
        let byteEdge = String(repeating: "🙂", count: 256)
        let scalarOver = String(repeating: "a", count: 257)
        for label in [scalarEdge, byteEdge] {
            accepted("LABEL.process.edge.\(label.utf8.count)", ProcessRecord(rawExecutableName: label, cpuPercent: number(0)))
            accepted("LABEL.gpu.edge.\(label.utf8.count)", gpu(nil, model: label))
        }
        for (name,label) in [("scalar257", scalarOver), ("utf8over", byteEdge + "a")] {
            rejected("LABEL.process.\(name)", ProcessRecord(rawExecutableName: label, cpuPercent: number(0)))
            rejected("LABEL.level.\(name)", CPULevel(name: label, cpuIndices: [0], busyPercent: nil))
            rejected("LABEL.gpu.\(name)", gpu(nil, model: label))
            rejected("LABEL.bsd.\(name)", NetworkInterfaceDetail(bsdName: label, displayName: nil, ipv4: nil))
            rejected("LABEL.display.\(name)", NetworkInterfaceDetail(bsdName: nil, displayName: label, ipv4: nil))
            rejected("LABEL.ipv4.\(name)", NetworkInterfaceDetail(bsdName: nil, displayName: nil, ipv4: label))
            rejected("LABEL.condition.\(name)", BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: label, rawMaximumCapacity: nil))
            rejected("LABEL.cap.\(name)", BatteryHealthDetail(presence: .present, cycles: nil, rawCondition: nil, rawMaximumCapacity: label, capacitySource: .macOS))
        }
        // The cap is per ranking; five CPU plus five RSS entries are allowed.
        let rss = ProcessRecord(rawExecutableName: "RSS fixture", cpuPercent: number(0), rssBytes: 1024)!
        accepted("PROCESS.count.five-each", ProcessDetail(records: Array(repeating: process, count: 5), memoryRecords: Array(repeating: rss, count: 5)))
        rejected("PROCESS.cpu.count.six", ProcessDetail(records: Array(repeating: process, count: 6)))
        rejected("PROCESS.memory.count.six", ProcessDetail(records: [], memoryRecords: Array(repeating: rss, count: 6)))
        let fan = FanRecord(rpm: number(0), maximum: nil)!
        accepted("FAN.count.nine", sensors(nil, field: 0, fans: Array(repeating: fan, count: 9)))
        rejected("FAN.count.ten", sensors(nil, field: 0, fans: Array(repeating: fan, count: 10)))
        let indices = (0..<1024).map { UInt32($0) }
        accepted("CPU.indices.1024", CPULevel(name: "fixture", cpuIndices: indices, busyPercent: nil))
        rejected("CPU.indices.1025", CPULevel(name: "fixture", cpuIndices: indices + [1024], busyPercent: nil))
        let level = CPULevel(name: "fixture", cpuIndices: [], busyPercent: nil)!
        accepted("CPU.levels.eight", cpu(levels: Array(repeating: level, count: 8)))
        rejected("CPU.levels.nine", cpu(levels: Array(repeating: level, count: 9)))
        let half = CPULevel(name: "fixture", cpuIndices: Array(repeating: 0, count: 513), busyPercent: nil)!
        rejected("CPU.combined.indices.1026", cpu(levels: [half, half]))
    }
    func testDetailKindAndTimeValidation() {
        for kind in DetailKind.allCases where kind != .networkInterface {
            rejected("DETAIL.kind.mismatch.\(kind.rawValue)", detail(kind))
        }
        for value in [-1.0, Double.nan, .infinity, -.infinity] {
            rejected("DETAIL.capture.invalid.\(value)", detail(captured: value))
        }
        for value in [Double.nan, .infinity, -.infinity] {
            rejected("DETAIL.wall.invalid.\(value)", detail(date: Date(timeIntervalSince1970: value)))
        }
        accepted("DETAIL.time.zero", detail(captured: 0))
        accepted("DETAIL.disconnected", detail())
        for kind in DetailKind.allCases {
            accepted("DETAIL.measuring.\(kind)", DetailSample(kind: kind, state: .measuring, capturedAt: 0, displayTime: wall, completeness: .complete))
            accepted("DETAIL.unavailable.\(kind)", DetailSample(kind: kind, state: .unavailable(.failed), capturedAt: 0, displayTime: wall, completeness: .complete))
        }
        rejected("DETAIL.stale.kind.mismatch", DetailSample(kind: .cpu, state: .stale(.networkInterface(interface)), capturedAt: 0, displayTime: wall, completeness: .partial))
    }
    func testResultBatchCountsUniquenessAndCaptureCoherence() {
        let d = detail()!
        accepted("BATCH.numeric.only", MonitoringResult(samples: [sample], details: []))
        accepted("BATCH.detail.only", MonitoringResult(samples: [], details: [d]))
        accepted("BATCH.mixed", MonitoringResult(samples: [sample], details: [d]))
        rejected("BATCH.empty", MonitoringResult(samples: [], details: []))
        rejected("BATCH.duplicate.metric", MonitoringResult(samples: [sample, sample], details: []))
        rejected("BATCH.duplicate.detail", MonitoringResult(samples: [], details: [d, d]))
        let catalog = MetricCatalog(rawValues: (0..<129).map { "fixture.\($0)" })!
        let uniqueSamples = catalog.allIDs.map { MetricSample(id: $0, unit: .count, state: .available(number(0)), capturedAt: 12, displayTime: wall)! }
        accepted("BATCH.numeric.count128.unique", MonitoringResult(samples: Array(uniqueSamples.prefix(128)), details: []))
        rejected("BATCH.numeric.count129.unique", MonitoringResult(samples: uniqueSamples, details: []))
        rejected("BATCH.detail.count11", MonitoringResult(samples: [], details: Array(repeating: d, count: 11)))
        rejected("BATCH.capture.mismatch", MonitoringResult(samples: [sample], details: [detail(captured: 13)!]))
        rejected("BATCH.wall.mismatch", MonitoringResult(samples: [sample], details: [detail(date: Date(timeIntervalSince1970: 1235))!]))
        rejected("DELIVERY.empty", MonitoringDelivery(source: .cpuFast, acquisitionID: 1, generation: 2, samples: [], details: []))
        accepted("DELIVERY.detail.only", MonitoringDelivery(source: .networkDetail, acquisitionID: 7, generation: 8, samples: [], details: [d]))
    }
    func testDetailOnlyRequestsAndStructuralRejection() {
        for (source,kind): (SourceID,DetailKind) in [(.processDetail,.processes),(.networkDetail,.networkInterface)] {
            let request = RichAcquisitionRequest(source: source, acquisitionID: 77, generation: 88, metrics: [], details: [kind])
            accepted("REQUEST.detail.only.\(source.rawValue)", request)
            XCTAssertEqual(request?.source, source); XCTAssertEqual(request?.acquisitionID, 77); XCTAssertEqual(request?.generation, 88)
            XCTAssertEqual(request?.metrics, []); XCTAssertEqual(request?.details, [kind])
        }
        rejected("REQUEST.empty.union", RichAcquisitionRequest(source: .cpuFast, acquisitionID: 1, generation: 1, metrics: [], details: []))
        let catalog = MetricCatalog(rawValues: (0..<129).map { "custom.\($0)" })!
        let custom = Set(catalog.allIDs.prefix(128))
        accepted("REQUEST.custom.128.structural", RichAcquisitionRequest(source: .cpuFast, acquisitionID: 1, generation: 1, metrics: custom, details: []))
        rejected("REQUEST.custom.129.count", RichAcquisitionRequest(source: .cpuFast, acquisitionID: 1, generation: 1, metrics: Set(catalog.allIDs), details: []))
    }
    func testDemandMappingsMinimaAndInvalidInputs() {
        let identity = SubscriptionIdentity(consumer: "synthetic", incarnation: 1)!
        let mappings: [(SourceID,[String],DetailKind)] = [
            (.cpuFast,["cpu.usage"],.cpu), (.gpuFast,["gpu.usage"],.gpu),
            (.memoryFast,["memory.used","memory.total","memory.pressure"],.memory),
            (.diskFast,["disk.read-rate","disk.write-rate"],.diskCapacity),
            (.diskCapacity,["disk.used"],.diskCapacity),
            (.networkFast,["network.download-rate","network.upload-rate"],.networkTraffic),
            (.networkDetail,[],.networkInterface), (.processDetail,[],.processes),
            (.sensors,["sensors.temperature","sensors.fan-speed"],.sensors),
            (.batteryCharge,["battery.charge"],.batteryCharge), (.batteryHealth,["battery.cycles","battery.health"],.batteryHealth)
        ]
        for (source,names,kind) in mappings {
            let metrics = names.map { MetricCatalog.standard.resolve($0)! }
            // disk.fast carries its rates plus the disk activity detail (1.2 disk popover, Issue #353).
            let details: Set<DetailKind> = source == .diskFast ? [.diskActivity] : [kind]
            accepted("DEMAND.mapping.valid.\(source.rawValue)", MonitoringDemand(identity: identity, source: source, metrics: metrics, details: details, requestedInterval: 1000))
            let short = MonitoringDemand(identity: identity, source: source, metrics: metrics, details: details, requestedInterval: 0.5)
            XCTAssertEqual(short?.effectiveInterval, SourceCapability.forSource(source).minimumInterval)
            for wrongKind in DetailKind.allCases where !details.contains(wrongKind) {
                rejected("DEMAND.detail.wrong.\(source.rawValue).\(wrongKind.rawValue)", MonitoringDemand(identity: identity, source: source, metrics: metrics, details: [wrongKind], requestedInterval: 10))
            }
            for wrongMetric in MetricCatalog.standard.allIDs where !metrics.contains(wrongMetric) {
                rejected("DEMAND.metric.wrong.\(source.rawValue).\(wrongMetric.rawValue)", MonitoringDemand(identity: identity, source: source, metrics: [wrongMetric], details: [], requestedInterval: 10))
            }
        }
        let cpuID = MetricCatalog.standard.resolve("cpu.usage")!
        for interval in [0.0, -1, .nan, .infinity, -.infinity] {
            rejected("DEMAND.interval.invalid.\(interval)", MonitoringDemand(identity: identity, source: .cpuFast, metrics: [cpuID], details: [], requestedInterval: interval))
        }
        rejected("DEMAND.empty.union", MonitoringDemand(identity: identity, source: .cpuFast, metrics: [], details: [], requestedInterval: 2))
        rejected("DEMAND.metrics.input129", MonitoringDemand(identity: identity, source: .cpuFast, metrics: Array(repeating: cpuID, count: 129), details: [], requestedInterval: 2))
        let custom = MetricCatalog(rawValues: ["custom.fixture"])!.allIDs[0]
        rejected("DEMAND.custom.not.standard", MonitoringDemand(identity: identity, source: .cpuFast, metrics: [custom], details: [], requestedInterval: 2))
        let duplicate = MonitoringDemand(identity: identity, source: .cpuFast, metrics: [cpuID,cpuID], details: [], requestedInterval: 2)
        XCTAssertEqual(duplicate?.metrics, [cpuID])
        accepted("LEGACY.custom.catalog.remains.valid", SamplingRequest(identity: identity, source: .cpuFast, metrics: [custom], requestedInterval: 2, catalog: MetricCatalog(rawValues: ["custom.fixture"])!))
    }
}


/// Reachable registration/dispatch slice only. No terminal, worker or native proof.
final class ModuleSourceAdapterRuntimeTests: XCTestCase {
    private final class Clock { var now: Double = 20 }
    private final class Source: DetailedMonitoringSource {
        let source: SourceID
        let family: String
        let supportedMetrics: Set<MetricID>
        let supportedDetails: Set<DetailKind>
        var numeric: [MonitoringInvocation] = []
        var rich: [RichAcquisitionRequest] = []
        var terminals: [(MonitoringResult) -> Bool] = []
        init(_ source: SourceID, metrics: Set<MetricID>, details: Set<DetailKind>) {
            self.source = source; family = source.rawValue
            supportedMetrics = metrics; supportedDetails = details
        }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            numeric.append(invocation)
            // Original synchronous nil-cancel behavior is intentionally exercised.
            terminal(invocation.metrics.map {
                MetricSample(id: $0, unit: .count, state: .available(FiniteNumber(7)!), capturedAt: 20, displayTime: Date(timeIntervalSince1970: 1234))!
            })
            return nil
        }
        func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
            rich.append(request); terminals.append(terminal)
            return .started(cancel: nil)
        }
    }
    private let identity = SubscriptionIdentity(consumer: "runtime", incarnation: 1)!
    private let cpu = MetricCatalog.standard.resolve("cpu.usage")!
    func testLegacyNumericDemandChoosesDetailedDispatchWhenAvailable() {
        let clock = Clock()
        let adapter = Source(.cpuFast, metrics: [cpu], details: [.cpu])
        let service = MonitoringService(sources: [adapter], clock: { clock.now })
        XCTAssertTrue(service.register(SamplingRequest(identity: identity, source: .cpuFast, metrics: [cpu], requestedInterval: 2)!))
        service.drain()
        XCTAssertEqual(adapter.rich.count, 1)
        XCTAssertEqual(adapter.numeric.count, 0)
    }
    func testUnsupportedAndUnconfiguredRichRegistrationControls() {
        let adapter = Source(.cpuFast, metrics: [], details: [])
        let service = MonitoringService(sources: [adapter], clock: { 20 })
        XCTAssertFalse(service.register(MonitoringDemand(identity: identity, source: .cpuFast, metrics: [cpu], details: [], requestedInterval: 2)!))
        XCTAssertFalse(service.register(MonitoringDemand(identity: identity, source: .cpuFast, metrics: [], details: [.cpu], requestedInterval: 2)!))
        XCTAssertFalse(service.register(MonitoringDemand(identity: identity, source: .networkDetail, metrics: [], details: [.networkInterface], requestedInterval: 10)!))
        service.drain()
        XCTAssertTrue(adapter.rich.isEmpty); XCTAssertTrue(adapter.numeric.isEmpty)
    }
    private final class Legacy: MonitoringSource {
        let source = SourceID.cpuFast
        let family = "legacy"
        let supportedMetrics: Set<MetricID>
        var calls = 0
        init(_ metric: MetricID) { supportedMetrics = [metric] }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            calls += 1
            terminal(invocation.metrics.map { MetricSample(id: $0, unit: .count, state: .available(FiniteNumber(7)!), capturedAt: 20, displayTime: Date(timeIntervalSince1970: 1234))! })
            return nil
        }
    }
    func testOriginalCustomCatalogSynchronousNilCancelControl() {
        let catalog = MetricCatalog(rawValues: ["fixture.custom"])!
        let metric = catalog.allIDs[0]
        let source = Legacy(metric)
        let clock = Clock()
        let service = MonitoringService(sources: [source], clock: { clock.now })
        XCTAssertTrue(service.register(SamplingRequest(identity: identity, source: .cpuFast, metrics: [metric], requestedInterval: 2, catalog: catalog)!))
        service.drain()
        XCTAssertEqual(source.calls, 1)
        XCTAssertEqual(service.diagnostics(.cpuFast).pending, 0)
        XCTAssertEqual(service.takeLatest(for: identity)?.map(\.id), [metric])
        XCTAssertNil(service.takeLatest(for: identity))
    }
}

/// Prospective stage2b: actual starts and actual terminal receipts, synthetic only.
final class ModuleSourceAdapterTerminalTests: XCTestCase {
    private final class Clock { var now: Double = 20 }
    private final class Source: DetailedMonitoringSource {
        let source: SourceID
        let family: String
        let supportedMetrics: Set<MetricID>
        let supportedDetails: Set<DetailKind>
        var requests: [RichAcquisitionRequest] = []
        var terminals: [(MonitoringResult) -> Bool] = []
        var cancels = 0
        var refuse = false
        init(_ source: SourceID, metrics: Set<MetricID>, details: Set<DetailKind>, family: String? = nil) {
            self.source = source; self.family = family ?? source.rawValue
            supportedMetrics = metrics; supportedDetails = details
        }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            XCTFail("Detailed source must use startResult"); return nil
        }
        func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
            requests.append(request)
            if refuse { return .refused(.busy) }
            terminals.append(terminal)
            return .started(cancel: { self.cancels += 1 })
        }
    }
    private let cpu = MetricCatalog.standard.resolve("cpu.usage")!
    private let identity = SubscriptionIdentity(consumer: "terminal", incarnation: 1)!
    private let wall = Date(timeIntervalSince1970: 1234)
    private func equal<T: Equatable>(_ id: String, _ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual, expected, id, file: file, line: line)
    }
    private func detail(_ kind: DetailKind) -> DetailSample {
        DetailSample(kind: kind, state: .measuring, capturedAt: 21, displayTime: wall, completeness: .complete)!
    }
    private func sample(_ id: MetricID) -> MetricSample {
        MetricSample(id: id, unit: .percent, state: .available(FiniteNumber(42)!), capturedAt: 21, displayTime: wall)!
    }
    private func register(_ service: MonitoringService, _ source: Source, metrics: [MetricID], details: Set<DetailKind>, identity: SubscriptionIdentity? = nil) {
        XCTAssertTrue(service.register(MonitoringDemand(identity: identity ?? self.identity, source: source.source, metrics: metrics, details: details, requestedInterval: 2)!))
    }
    func testDetailOnlyAcceptedTerminalReleasesAndDeliversAtomicIdentity() {
        for (id, kind): (SourceID, DetailKind) in [(.processDetail,.processes),(.networkDetail,.networkInterface)] {
            let clock = Clock(); let source = Source(id, metrics: [], details: [kind])
            let service = MonitoringService(sources: [source], clock: { clock.now })
            register(service, source, metrics: [], details: [kind]); service.drain()
            XCTAssertEqual(source.terminals.count, 1)
            guard let terminal = source.terminals.first, let request = source.requests.first else { XCTFail("start prerequisite absent"); return }
            equal("CONTROL.detailOnly.source.\(id)", request.source, id)
            equal("CONTROL.detailOnly.metrics.\(id)", request.metrics, [])
            equal("CONTROL.detailOnly.details.\(id)", request.details, [kind])
            equal("CONTROL.detailOnly.id.\(id)", request.acquisitionID, 1)
            equal("CONTROL.detailOnly.generation.\(id)", request.generation, 0)
            let d = detail(kind); let result = MonitoringResult(samples: [], details: [d])!
            equal("SUCCESS.detailOnly.ack.\(id)", terminal(result), true)
            equal("SUCCESS.detailOnly.pending.\(id)", service.diagnostics(id).pending, 0)
            let expected = MonitoringDelivery(source: id, acquisitionID: request.acquisitionID, generation: request.generation, samples: [], details: [d])!
            equal("SUCCESS.detailOnly.atomicDelivery.\(id)", service.takeLatestDelivery(for: identity), [expected])
            equal("CONTROL.detailOnly.consumed.\(id)", service.takeLatestDelivery(for: identity), nil)
        }
    }
    func testMixedMergedRequestAndAcceptedAtomicDelivery() {
        let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); let service = MonitoringService(sources: [source], clock: { 20 })
        let other = SubscriptionIdentity(consumer: "other", incarnation: 1)!
        register(service, source, metrics: [cpu], details: [])
        register(service, source, metrics: [], details: [.cpu], identity: other); service.drain()
        guard let terminal = source.terminals.first, let request = source.requests.first else { XCTFail("start prerequisite absent"); return }
        equal("CONTROL.merged.metrics", request.metrics, [cpu]); equal("CONTROL.merged.details", request.details, [.cpu])
        let s = sample(cpu); let d = detail(.cpu)
        equal("SUCCESS.mixed.ack", terminal(MonitoringResult(samples: [s], details: [d])!), true)
        equal("SUCCESS.mixed.pending", service.diagnostics(.cpuFast).pending, 0)
        equal("SUCCESS.mixed.numericAudience", service.takeLatestDelivery(for: identity), [MonitoringDelivery(source: .cpuFast, acquisitionID: request.acquisitionID, generation: request.generation, samples: [s], details: [])!])
        equal("SUCCESS.mixed.detailAudience", service.takeLatestDelivery(for: other), [MonitoringDelivery(source: .cpuFast, acquisitionID: request.acquisitionID, generation: request.generation, samples: [], details: [d])!])
    }
    func testLegacyProjectionConsumesRichMailbox() {
        for richFirst in [false,true] {
            let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); let service = MonitoringService(sources: [source], clock: { 20 })
            register(service, source, metrics: [cpu], details: [.cpu]); service.drain()
            guard let terminal = source.terminals.first else { XCTFail("start prerequisite absent"); return }
            let s = sample(cpu); equal("PROJECTION.ack.\(richFirst)", terminal(MonitoringResult(samples: [s], details: [detail(.cpu)])!), true)
            if richFirst {
                equal("PROJECTION.rich.first", service.takeLatestDelivery(for: identity), [MonitoringDelivery(source: .cpuFast, acquisitionID: 1, generation: 0, samples: [s], details: [detail(.cpu)])!])
                equal("PROJECTION.numeric.consumed", service.takeLatest(for: identity), nil)
            } else {
                equal("PROJECTION.numeric.first", service.takeLatest(for: identity), [s])
                equal("PROJECTION.rich.consumed", service.takeLatestDelivery(for: identity), nil)
            }
        }
    }
    func testMalformedRequestedSetsRejectWithExplicitFailure() {
        let gpu = MetricCatalog.standard.resolve("gpu.usage")!
        let cases: [(String,[MetricSample],[DetailSample])] = [
            ("missingDetail",[sample(cpu)],[]), ("unrequestedDetail",[sample(cpu)],[detail(.cpu),detail(.gpu)]),
            ("missingMetric",[],[detail(.cpu)]), ("unrequestedMetric",[sample(cpu),sample(gpu)],[detail(.cpu)])
        ]
        for (name,samples,details) in cases {
            let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); var invalidations = 0; var gaps = 0
            let service = MonitoringService(sources: [source], clock: { 20 }, invalidateBaseline: { _ in invalidations += 1 }, recordGap: { _ in gaps += 1 })
            register(service, source, metrics: [cpu], details: [.cpu]); service.drain()
            guard let terminal = source.terminals.first else { XCTFail("start prerequisite absent"); return }
            equal("MALFORMED.\(name).falseAck", terminal(MonitoringResult(samples: samples, details: details)!), false)
            equal("MALFORMED.\(name).pending", service.diagnostics(.cpuFast).pending, 0)
            equal("MALFORMED.\(name).invalidate", invalidations, 1); equal("MALFORMED.\(name).gap", gaps, 1)
            let frames = service.takeLatestDelivery(for: identity)
            equal("MALFORMED.\(name).frameCount", frames?.count, 1)
            equal("MALFORMED.\(name).numericFailure", frames?.first?.samples.first?.state, .unavailable(.failed))
            equal("MALFORMED.\(name).detailFailure", frames?.first?.details.first?.state, .unavailable(.failed))
        }
    }
    func testCancelledAudienceRejectsAndReleasesTerminal() {
        let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); var invalidations = 0
        let service = MonitoringService(sources: [source], clock: { 20 }, invalidateBaseline: { _ in invalidations += 1 })
        register(service, source, metrics: [cpu], details: [.cpu]); service.drain()
        guard let terminal = source.terminals.first else { XCTFail("start prerequisite absent"); return }
        service.cancel(identity, source: .cpuFast)
        equal("CONTROL.cancel.invoked", source.cancels, 1); equal("CONTROL.cancel.invalidate", invalidations, 1)
        equal("CONTROL.cancel.falseAck", terminal(MonitoringResult(samples: [sample(cpu)], details: [detail(.cpu)])!), false)
        equal("CANCEL.terminal.pendingReleased", service.diagnostics(.cpuFast).pending, 0)
        equal("CONTROL.cancel.noDelivery", service.takeLatestDelivery(for: identity), nil)
    }
    func testWakeRejectsOldTerminalReleasesPendingAndPreservesOneGap() {
        let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); var gaps = 0; var invalidations = 0
        let service = MonitoringService(sources: [source], clock: { 20 }, invalidateBaseline: { _ in invalidations += 1 }, recordGap: { _ in gaps += 1 })
        register(service, source, metrics: [cpu], details: [.cpu]); service.drain()
        guard let terminal = source.terminals.first else { XCTFail("start prerequisite absent"); return }
        service.wake(epoch: 1); service.wake(epoch: 1)
        equal("CONTROL.wake.invalidate", invalidations, 1); equal("CONTROL.wake.gap", gaps, 1)
        equal("CONTROL.wake.falseAck", terminal(MonitoringResult(samples: [sample(cpu)], details: [detail(.cpu)])!), false)
        equal("WAKE.terminal.pendingReleased", service.diagnostics(.cpuFast).pending, 0)
        equal("CONTROL.wake.forceRetained", service.diagnostics(.cpuFast).forceQueued, true)
        equal("CONTROL.wake.noDelivery", service.takeLatestDelivery(for: identity), nil)
        equal("CONTROL.wake.noExtraGap", gaps, 1)
    }
    func testTimeoutPublishesRichFailureThenLateTerminalReleases() {
        let clock = Clock(); let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); var gaps = 0; var invalidations = 0
        let service = MonitoringService(sources: [source], clock: { clock.now }, invalidateBaseline: { _ in invalidations += 1 }, recordGap: { _ in gaps += 1 })
        register(service, source, metrics: [cpu], details: [.cpu]); service.drain()
        guard let terminal = source.terminals.first else { XCTFail("start prerequisite absent"); return }
        clock.now = 30; service.drain()
        equal("CONTROL.timeout.status", service.diagnostics(.cpuFast).status, .timedOut)
        equal("CONTROL.timeout.retainedUntilTerminal", service.diagnostics(.cpuFast).pending, 1)
        let frames = service.takeLatestDelivery(for: identity)
        equal("TIMEOUT.failure.frame", frames?.count, 1)
        equal("TIMEOUT.failure.numeric", frames?.first?.samples.first?.state, .unavailable(.failed))
        equal("TIMEOUT.failure.detail", frames?.first?.details.first?.state, .unavailable(.failed))
        equal("CONTROL.timeout.invalidate", invalidations, 1); equal("CONTROL.timeout.gap", gaps, 1)
        equal("CONTROL.timeout.falseAck", terminal(MonitoringResult(samples: [sample(cpu)], details: [detail(.cpu)])!), false)
        equal("TIMEOUT.terminal.pendingReleased", service.diagnostics(.cpuFast).pending, 0)
        equal("CONTROL.timeout.noLateDelivery", service.takeLatestDelivery(for: identity), nil)
        equal("CONTROL.timeout.noExtraGap", gaps, 1)
    }
    func testBusyRefusalRollsBackWithoutTerminalAndUnrelatedFamilyProgresses() {
        let clock = Clock(); let source = Source(.cpuFast, metrics: [cpu], details: [.cpu]); source.refuse = true
        let other = Source(.networkDetail, metrics: [], details: [.networkInterface]); var gaps = 0; var invalidations = 0
        let service = MonitoringService(sources: [source,other], clock: { clock.now }, invalidateBaseline: { _ in invalidations += 1 }, recordGap: { _ in gaps += 1 })
        register(service, source, metrics: [cpu], details: [.cpu]); register(service, other, metrics: [], details: [.networkInterface], identity: SubscriptionIdentity(consumer: "unrelated-network", incarnation: 1)!)
        service.refresh(.cpuFast); let before = invalidations; service.drain()
        equal("CONTROL.busy.noTerminalFabricated", source.terminals.count, 0)
        equal("CONTROL.busy.oneAttempt", source.requests.count, 1); equal("CONTROL.busy.unrelatedProgress", other.requests.count, 1)
        equal("BUSY.pendingRollback", service.diagnostics(.cpuFast).pending, 0)
        equal("BUSY.forceRetained", service.diagnostics(.cpuFast).forceQueued, true)
        equal("BUSY.lastStartUnchanged", service.diagnostics(.cpuFast).nextDeadline, nil)
        equal("CONTROL.busy.noCancel", source.cancels, 0); equal("CONTROL.busy.noGap", gaps, 0)
        equal("CONTROL.busy.noInvalidate", invalidations, before)
        clock.now = 31; service.drain()
        equal("BUSY.noRefusalTimeout", service.diagnostics(.cpuFast).status, .idle)
        // Other's genuinely started request times out once; refused CPU must not add another.
        equal("BUSY.noInventedGap", gaps, 1); equal("BUSY.noInventedInvalidate", invalidations, before + 1)
        equal("BUSY.retryOnceNextDrain", source.requests.count, 2)
        equal("CONTROL.busy.noRichFailure", service.takeLatestDelivery(for: identity), nil)
        equal("BUSY.noNumericFailure", service.takeLatest(for: identity), nil)
    }
    func testDetailOnlyRegistrationBoundAndIncarnationControls() {
        let source = Source(.networkDetail, metrics: [], details: [.networkInterface]); let service = MonitoringService(sources: [source], clock: { 20 })
        for index in 0..<256 {
            register(service, source, metrics: [], details: [.networkInterface], identity: SubscriptionIdentity(consumer: "slot\(index)", incarnation: 1)!)
        }
        let extra = SubscriptionIdentity(consumer: "extra", incarnation: 1)!
        let demand = MonitoringDemand(identity: extra, source: .networkDetail, metrics: [], details: [.networkInterface], requestedInterval: 10)!
        equal("CONTROL.bound257", service.register(demand), false)
        let first = SubscriptionIdentity(consumer: "slot0", incarnation: 1)!
        register(service, source, metrics: [], details: [.networkInterface], identity: first)
        service.cancel(first, source: .networkDetail)
        equal("CONTROL.boundReleased", service.register(demand), true)
        equal("CONTROL.boundCount", service.diagnostics(.networkDetail).requests, 256)
        let conflict = MonitoringDemand(identity: SubscriptionIdentity(consumer: "extra", incarnation: 2)!, source: .networkDetail, metrics: [], details: [.networkInterface], requestedInterval: 10)!
        equal("CONTROL.incarnationRejected", service.register(conflict), false)
    }
}

/// Rich lifecycle with synthetic Core callbacks; no physical worker.
class ModuleSourceAdapterLifecycleFixture: XCTestCase {
    fileprivate final class Clock { var now = 20.0 }
    fileprivate final class Source: DetailedMonitoringSource {
        let source: SourceID; let family: String
        let supportedMetrics: Set<MetricID>; let supportedDetails: Set<DetailKind>
        var requests: [RichAcquisitionRequest] = []; var callbacks: [(MonitoringResult) -> Bool] = []
        var busy = false; var onStart: (() -> Void)?
        convenience init(_ metrics: Set<MetricID>, _ details: Set<DetailKind>) { self.init(.cpuFast, metrics, details) }
        init(_ source: SourceID, _ metrics: Set<MetricID>, _ details: Set<DetailKind>, family: String? = nil) {
            self.source = source; supportedMetrics = metrics; supportedDetails = details; self.family = family ?? source.rawValue
        }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? { XCTFail("unexpected legacy path"); return nil }
        func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
            requests.append(request); if busy { return .refused(.busy) }
            callbacks.append(terminal); onStart?(); return .started(cancel: nil)
        }
    }
    fileprivate final class Legacy: MonitoringSource {
        let source: SourceID; let family: String; let supportedMetrics: Set<MetricID>; var calls = 0
        init(_ source: SourceID, _ metric: MetricID, family: String) { self.source = source; supportedMetrics = [metric]; self.family = family }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            calls += 1; terminal(invocation.metrics.map { MetricSample(id: $0, unit: .percent, state: .available(FiniteNumber(7)!), capturedAt: 20, displayTime: Date(timeIntervalSince1970: 1234))! }); return nil
        }
    }
    fileprivate let cpu = MetricCatalog.standard.resolve("cpu.usage")!
    fileprivate let gpu = MetricCatalog.standard.resolve("gpu.usage")!
    fileprivate let identity = SubscriptionIdentity(consumer: "lifecycle", incarnation: 1)!
    fileprivate func eq<T: Equatable>(_ id: String, _ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual, expected, id, file: file, line: line)
    }
    fileprivate func register(_ service: MonitoringService, _ source: Source, metrics: [MetricID]? = nil, details: Set<DetailKind>? = nil, identity: SubscriptionIdentity? = nil) {
        XCTAssertTrue(service.register(MonitoringDemand(identity: identity ?? self.identity, source: source.source, metrics: metrics ?? Array(source.supportedMetrics), details: details ?? source.supportedDetails, requestedInterval: 2)!))
    }
    fileprivate func result(_ metric: MetricID, _ kind: DetailKind, _ time: Double, _ value: Double = 42) -> MonitoringResult {
        let wall = Date(timeIntervalSince1970: 1234 + time)
        let payload: ModuleDetail = kind == .cpu ? .cpu(CPUDetail(userPercent: FiniteNumber(20)!, systemPercent: FiniteNumber(30)!, idlePercent: FiniteNumber(50)!, loadAverages: [nil,nil,nil], topologyVerified: false, levels: [])!) : .gpu(GPUDetail(model: nil, cores: nil, devicePercent: nil, rendererPercent: nil, tilerPercent: nil, memoryBytes: nil)!)
        return MonitoringResult(samples: [MetricSample(id: metric, unit: .percent, state: .available(FiniteNumber(value)!), capturedAt: time, displayTime: wall)!], details: [DetailSample(kind: kind, state: .available(payload), capturedAt: time, displayTime: wall, completeness: .complete)!])!
    }
    fileprivate func finish(_ source: Source, _ index: Int, _ result: MonitoringResult) -> Bool {
        // Missing starts are setup failures, never fabricated callbacks or proof.
        if source.callbacks.indices.contains(index) { return source.callbacks[index](result) }
        XCTFail("Missing genuine start callback \(index)"); return false
    }
}

final class ModuleSourceAdapterLifecycleTests: ModuleSourceAdapterLifecycleFixture {
    func testDuplicateOldCallbackCannotReleaseOrOverwriteNewPendingAndLatestCoalesces() {
        let clock = Clock(); let source = Source([cpu], [.cpu]); let service = MonitoringService(sources: [source], clock: { clock.now })
        register(service, source); service.drain(); eq("CONTROL.firstAck", finish(source, 0, result(cpu, .cpu, 20)), true)
        clock.now = 22; service.drain(); eq("CONTROL.secondStart", source.callbacks.count, 2)
        eq("CONTROL.oldDuplicateFalse", finish(source, 0, result(cpu, .cpu, 20, 1)), false)
        eq("CONTROL.newPendingSurvives", service.diagnostics(.cpuFast).pending, 1)
        eq("CONTROL.secondAck", finish(source, 1, result(cpu, .cpu, 22, 8)), true)
        let frames = service.takeLatestDelivery(for: identity)
        eq("CONTROL.latestOneFrame", frames?.count, 1); eq("CONTROL.latestID", frames?.first?.acquisitionID, source.requests.last?.acquisitionID)
        eq("CONTROL.noInvocationMix", frames?.first?.samples, result(cpu, .cpu, 22, 8).samples)
        eq("CONTROL.latestDetail", frames?.first?.details, result(cpu, .cpu, 22, 8).details)
    }
    func testReplacementPrunesBufferedFieldsAndNonintersectingPendingCannotAcknowledge() {
        let source = Source([cpu], [.cpu]); let service = MonitoringService(sources: [source], clock: { 20 })
        register(service, source); service.drain(); eq("CONTROL.prune.firstAck", finish(source, 0, result(cpu, .cpu, 20)), true)
        register(service, source, metrics: [], details: [.cpu])
        let frames = service.takeLatestDelivery(for: identity)
        eq("PRUNE.bufferedNumericRemoved", frames?.first?.samples, [])
        eq("CONTROL.prune.detailRetained", frames?.first?.details, result(cpu, .cpu, 20).details)
        let second = Source([cpu], [.cpu]); let next = MonitoringService(sources: [second], clock: { 20 })
        register(next, second, metrics: [cpu], details: []); next.drain()
        register(next, second, metrics: [], details: [.cpu])
        let numeric = MonitoringResult(samples: result(cpu, .cpu, 20).samples, details: [])!
        eq("PRUNE.noPublishFalseAck", finish(second, 0, numeric), false)
        eq("CONTROL.prune.noPublishFrame", next.takeLatestDelivery(for: identity), nil)
    }
    func testCancelOneAudiencePrunesItsFrameWhileOtherSurvives() {
        let source = Source([cpu], [.cpu]); let service = MonitoringService(sources: [source], clock: { 20 })
        let other = SubscriptionIdentity(consumer: "survivor", incarnation: 1)!
        register(service, source); register(service, source, identity: other); service.drain()
        eq("CONTROL.cancelOne.ack", finish(source, 0, result(cpu, .cpu, 20)), true)
        service.cancel(identity, source: .cpuFast)
        eq("PRUNE.cancelledFrameGone", service.takeLatestDelivery(for: identity), nil)
        eq("CONTROL.cancelOne.otherFrame", service.takeLatestDelivery(for: other)?.count, 1)
        let fresh = SubscriptionIdentity(consumer: identity.consumer, incarnation: 2)!
        register(service, source, identity: fresh)
        eq("CONTROL.newIncarnationNoOldFrame", service.takeLatestDelivery(for: fresh), nil)
    }
    func testStaleAfterConsumptionRemainsAtomicAndNewFrameHasNoOldNumericProjection() {
        let clock = Clock(); let source = Source([cpu], [.cpu]); let service = MonitoringService(sources: [source], clock: { clock.now })
        register(service, source); service.drain(); eq("CONTROL.stale.ack", finish(source, 0, result(cpu, .cpu, 20)), true)
        _ = service.takeLatestDelivery(for: identity)
        clock.now = 25; service.drain()
        let stale = service.takeLatestDelivery(for: identity)
        eq("STALE.frameRetained", stale?.count, 1); eq("STALE.identity", stale?.first?.acquisitionID, source.requests[0].acquisitionID)
        eq("STALE.numericState", stale?.first?.samples.first?.state, result(cpu, .cpu, 20).samples[0].markingStale().state)
        eq("STALE.detailState", stale?.first?.details.first?.state, .stale({ if case .available(let value) = result(cpu, .cpu, 20).details[0].state { return value }; fatalError("valid fixture") }()))
        eq("STALE.capturePreserved", stale?.first?.details.first?.capturedAt, 20)
        eq("CONTROL.stale.newAck", finish(source, 1, result(cpu, .cpu, 25, 9)), true)
        eq("STALE.noOldNumericMixed", service.takeLatest(for: identity), result(cpu, .cpu, 25, 9).samples)
    }
    func testTwoSourcesPreserveIndependentCaptureAndMixedLegacyFrames() {
        let a = Source([cpu], [.cpu]); let b = Source(.gpuFast, [gpu], [.gpu]); let service = MonitoringService(sources: [a,b], clock: { 20 })
        register(service, a); register(service, b); service.drain()
        eq("CONTROL.sources.cpuAck", finish(a, 0, result(cpu, .cpu, 20)), true); eq("CONTROL.sources.gpuAck", finish(b, 0, result(gpu, .gpu, 21)), true)
        eq("CONTROL.sources.times", service.takeLatestDelivery(for: identity)?.map { $0.samples[0].capturedAt }, [20,21])
        let rich = Source([cpu], [.cpu]); let legacy = Legacy(.gpuFast, gpu, family: "legacy")
        let mixed = MonitoringService(sources: [rich,legacy], clock: { 20 }); register(mixed, rich)
        XCTAssertTrue(mixed.register(SamplingRequest(identity: identity, source: .gpuFast, metrics: [gpu], requestedInterval: 2)!)); mixed.drain()
        eq("CONTROL.mixed.legacyStarted", legacy.calls, 1); eq("CONTROL.mixed.richAck", finish(rich, 0, result(cpu, .cpu, 20)), true)
        let frames = mixed.takeLatestDelivery(for: identity)
        eq("LEGACY.richPullIncludesBothSources", frames?.map(\.source), [.cpuFast,.gpuFast]); eq("CONTROL.mixed.sharedConsumed", mixed.takeLatest(for: identity), nil)
    }
    func testReentrantRefreshAndWakePreserveNewForceRevision() {
        for wake in [false,true] {
            let source = Source([cpu], [.cpu]); let service = MonitoringService(sources: [source], clock: { 20 })
            register(service, source)
            source.onStart = { if wake { service.wake(epoch: 1) } else { service.refresh(.cpuFast) } }
            service.drain(); source.onStart = nil
            eq("FORCE.reentrantRetained.\(wake)", service.diagnostics(.cpuFast).forceQueued, true)
            eq("CONTROL.force.oldRejected.\(wake)", finish(source, 0, result(cpu, .cpu, 20)), false)
            service.drain(); eq("FORCE.reentrantRetry.\(wake)", source.callbacks.count, 2)
        }
    }
    /// Newly observed regression versus HEAD: original synchronous legacy drain starts both.
    func testLegacySynchronousSameFamilyRegressionControl() {
        let a = Legacy(.cpuFast, cpu, family: "shared"); let b = Legacy(.gpuFast, gpu, family: "shared")
        let service = MonitoringService(sources: [a,b], clock: { 20 })
        for (source,metric) in [(SourceID.cpuFast,cpu),(.gpuFast,gpu)] { XCTAssertTrue(service.register(SamplingRequest(identity: identity, source: source, metrics: [metric], requestedInterval: 2)!)) }
        service.drain(); eq("REGRESSION.legacyBothSyncStarts", a.calls + b.calls, 2)
    }
    func testPriorSuccessBusyRollbackAndStartedFailureRetainsCadence() {
        for forced in [false,true] {
            let clock = Clock(); let source = Source([cpu], [.cpu]); let service = MonitoringService(sources: [source], clock: { clock.now })
            register(service, source); service.drain(); eq("CONTROL.busyPrior.ack.\(forced)", finish(source, 0, result(cpu, .cpu, 20)), true)
            _ = service.takeLatestDelivery(for: identity)
            clock.now = 22; if forced { service.refresh(.cpuFast) }; source.busy = true
            let deadline = service.diagnostics(.cpuFast).nextDeadline
            service.drain(); eq("CONTROL.busyPrior.once.\(forced)", source.requests.count, 2)
            eq("CONTROL.busyPrior.noCallback.\(forced)", source.callbacks.count, 1)
            eq("CONTROL.busyPrior.deadline.\(forced)", service.diagnostics(.cpuFast).nextDeadline, deadline)
            eq("CONTROL.busyPrior.force.\(forced)", service.diagnostics(.cpuFast).forceQueued, forced)
            eq("CONTROL.busyPrior.pending.\(forced)", service.diagnostics(.cpuFast).pending, 0)
            source.busy = false; service.drain(); eq("CONTROL.busyPrior.retry.\(forced)", source.callbacks.count, 2)
            let failure = MonitoringResult(samples: [MetricSample(id: cpu, unit: .percent, state: .unavailable(.failed), capturedAt: 22, displayTime: Date(timeIntervalSince1970: 1256))!], details: [DetailSample(kind: .cpu, state: .unavailable(.failed), capturedAt: 22, displayTime: Date(timeIntervalSince1970: 1256), completeness: .complete)!])!
            eq("CONTROL.startedFailure.ack.\(forced)", finish(source, 1, failure), true)
            eq("CONTROL.startedFailure.deadline.\(forced)", service.diagnostics(.cpuFast).nextDeadline, 24)
            service.drain(); eq("CONTROL.startedFailure.noImmediateRetry.\(forced)", source.callbacks.count, 2)
        }
    }
    func testWakeClearsBufferedResultDeduplicatesAndFreshGenerationDelivers() {
        let clock = Clock(); let source = Source([cpu], [.cpu]); var gaps = 0
        let service = MonitoringService(sources: [source], clock: { clock.now }, recordGap: { _ in gaps += 1 })
        register(service, source); service.drain(); eq("CONTROL.wakeCache.firstAck", finish(source, 0, result(cpu, .cpu, 20)), true)
        service.wake(epoch: 1); service.wake(epoch: 1)
        eq("CONTROL.wakeCache.cleared", service.takeLatestDelivery(for: identity), nil); eq("CONTROL.wakeCache.oneGap", gaps, 1)
        service.drain(); eq("CONTROL.wakeCache.freshStart", source.callbacks.count, 2)
        eq("CONTROL.wakeCache.generation", source.requests.last?.generation, 1)
        eq("CONTROL.wakeCache.duplicateOldFalse", finish(source, 0, result(cpu, .cpu, 20)), false)
        eq("CONTROL.wakeCache.freshAck", finish(source, 1, result(cpu, .cpu, 20, 9)), true)
        eq("CONTROL.wakeCache.freshValue", service.takeLatestDelivery(for: identity)?.first?.samples, result(cpu, .cpu, 20, 9).samples)
        eq("CONTROL.wakeCache.stillOneGap", gaps, 1)
    }

}

final class ModuleSourceAdapterRemainingLifecycleTests: ModuleSourceAdapterLifecycleFixture {
    func testBufferedDetailPrune() {
        let a = Source([cpu], [.cpu]); let s = MonitoringService(sources: [a], clock: {20})
        register(s,a); s.drain(); eq("CONTROL.pruneAck",finish(a,0,result(cpu,.cpu,20)),true)
        register(s,a,metrics:[cpu],details:[])
        let f = s.takeLatestDelivery(for:identity)
        eq("PRUNE.bufferedDetailsRemoved",f?.first?.details,[])
        eq("CONTROL.numericRetained",f?.first?.samples,result(cpu,.cpu,20).samples)
    }
    func testUnconsumedStaleNumeric() {
        let c = Clock(); let a = Source([cpu],[.cpu]); let s = MonitoringService(sources:[a],clock:{c.now})
        register(s,a); s.drain(); eq("CONTROL.firstAck",finish(a,0,result(cpu,.cpu,20)),true)
        _ = s.takeLatestDelivery(for:identity)
        c.now = 25; s.drain()
        // No stale pull before the new terminal: the legacy numeric mailbox remains buffered.
        eq("CONTROL.secondStart",a.callbacks.count,2)
        eq("CONTROL.secondAck",finish(a,1,result(cpu,.cpu,25,9)),true)
        eq("STALE.unconsumedNoOldNumeric",s.takeLatest(for:identity),result(cpu,.cpu,25,9).samples)
        eq("CONTROL.sharedConsumed",s.takeLatestDelivery(for:identity),nil)
    }
    func testPreexistingForceReentrantRefresh() {
        let a = Source([cpu],[.cpu]); let s = MonitoringService(sources:[a],clock:{20})
        register(s,a); s.refresh(.cpuFast); a.onStart = {s.refresh(.cpuFast)}
        s.drain(); a.onStart = nil
        eq("FORCE.preexistingRetainsReentrant",s.diagnostics(.cpuFast).forceQueued,true)
        eq("CONTROL.firstStart",a.callbacks.count,1)
        eq("CONTROL.coalescedGenerationAck",finish(a,0,result(cpu,.cpu,20)),true)
        s.drain(); eq("FORCE.preexistingRetry",a.callbacks.count,2)
        eq("CONTROL.retryConsumesForce",s.diagnostics(.cpuFast).forceQueued,false)
    }
    func testMultipleRichFamilyBusyCursor() {
        let c = Clock(); let a = Source(.cpuFast,[cpu],[.cpu],family:"shared")
        let b = Source(.gpuFast,[gpu],[.gpu],family:"shared")
        let other = Source(.memoryFast,[],[.memory],family:"other")
        let s = MonitoringService(sources:[a,b,other],clock:{c.now})
        register(s,a); register(s,b); register(s,other); s.drain()
        eq("CONTROL.firstGrantA",a.requests.count,1); eq("CONTROL.firstNotB",b.requests.count,0)
        eq("CONTROL.ackA",finish(a,0,result(cpu,.cpu,20)),true)
        let r = MonitoringResult(samples:[],details:[DetailSample(kind:.memory,state:.unavailable(.failed),capturedAt:20,displayTime:Date(timeIntervalSince1970:1254),completeness:.complete)!])!
        eq("CONTROL.otherAck",finish(other,0,r),true)
        c.now = 22; a.busy = true; b.busy = true; s.drain()
        eq("CONTROL.busyChosenB",b.requests.count,1)
        eq("CONTROL.busyOncePerFamily",a.requests.count+b.requests.count,2)
        eq("CONTROL.noPendingA",s.diagnostics(.cpuFast).pending,0); eq("CONTROL.noPendingB",s.diagnostics(.gpuFast).pending,0)
        eq("CONTROL.unrelatedProgress",other.requests.count,2)
        a.busy = false; b.busy = false; s.drain()
        eq("CONTROL.cursorStillB",b.callbacks.count,1); eq("CONTROL.noPrematureA",a.requests.count,1)
        eq("CONTROL.ackB",finish(b,0,result(gpu,.gpu,22)),true)
        s.drain(); eq("CONTROL.cursorAdvancesA",a.callbacks.count,2)
    }
}


// Stage3a: prospective Platform behavior, with entirely synthetic acquisition.
import BatteryBarPlatform
final class ModuleSourceAdapterPlatformEntryTests: XCTestCase {
    private func make(_ acquire: @escaping ModuleSourceSet.Acquire = { _,_,_,_,_ in .init(outcome:.failed(.readFailed)) }) -> ModuleSourceSet {
        ModuleSourceSet(clock:{42},wallClock:{Date(timeIntervalSince1970:1000)},acquire:acquire)
    }
    private func request(_ source: SourceID, _ details: Set<DetailKind>, metrics: Set<MetricID> = []) -> RichAcquisitionRequest {
        RichAcquisitionRequest(source:source,acquisitionID:7,generation:3,metrics:metrics,details:details)!
    }
    private func refusal(_ start: SourceStart) -> SourceRefusal? { if case .refused(let reason) = start { return reason }; return nil }
    func testSourceCatalogueMapping() {
        let set = make()
        XCTAssertEqual(set.sources.count,11)
        XCTAssertEqual(Set(set.sources.map(\.source)),Set(SourceID.allCases))
        let metrics: [SourceID:[String]] = [.cpuFast:["cpu.usage"],.gpuFast:["gpu.usage"],.memoryFast:["memory.used","memory.total","memory.pressure"],.diskFast:["disk.read-rate","disk.write-rate"],.diskCapacity:["disk.used"],.networkFast:["network.download-rate","network.upload-rate"],.networkDetail:[],.processDetail:[],.sensors:["sensors.temperature","sensors.fan-speed"],.batteryCharge:["battery.charge"],.batteryHealth:["battery.cycles","battery.health"]]
        let details: [SourceID:Set<DetailKind>] = [.cpuFast:[.cpu],.gpuFast:[.gpu],.memoryFast:[.memory],.diskFast:[.diskActivity],.diskCapacity:[.diskCapacity],.networkFast:[.networkTraffic],.networkDetail:[.networkInterface],.processDetail:[.processes],.sensors:[.sensors],.batteryCharge:[.batteryCharge],.batteryHealth:[.batteryHealth]]
        for source in set.sources {
            XCTAssertEqual(Set(source.supportedMetrics.map(\.rawValue)),Set(metrics[source.source] ?? []))
            XCTAssertEqual(source.supportedDetails,details[source.source])
        }
    }
    func testExplicitRichRefusalsDoNotAcquireOrComplete() {
        var calls = 0; var terminals = 0
        let set = make { _,_,_,_,_ in calls += 1; return .init(outcome:.failed(.readFailed)) }
        for source in set.sources {
            let other: SourceID = source.source == .processDetail ? .networkDetail : .processDetail
            XCTAssertEqual(refusal(source.beginResult(request(other,[.processes])) { _ in terminals += 1; return true }),.wrongSource)
            XCTAssertEqual(refusal(source.beginResult(request(source.source,source.source == .cpuFast ? [.gpu] : [.cpu])) { _ in terminals += 1; return true }),.unsupportedDetails)
            let alien = MetricCatalog.standard.resolve(source.source == .cpuFast ? "gpu.usage" : "cpu.usage")!
            XCTAssertEqual(refusal(source.beginResult(request(source.source,[],metrics:[alien])) { _ in terminals += 1; return true }),.unsupportedMetrics)
        }
        XCTAssertEqual(calls,0)
        XCTAssertEqual(terminals,0)
    }
    func testDetailOnlyEntryStartsWithoutSamplingAnchor() {
        let set = make()
        for source in set.sources where [.processDetail,.networkDetail].contains(source.source) {
            let detail: DetailKind = source.source == .processDetail ? .processes : .networkInterface
            let start = source.beginResult(request(source.source,[detail])) { _ in true }
            XCTAssertNil(refusal(start),"valid detail-only acquisition must start")
        }
    }
    func testInjectedBodyRunsOnceOffCallerAndReturnsAfterCleanup() {
        let entered = DispatchSemaphore(value:0)
        let terminal = DispatchSemaphore(value:0)
        let gate = DispatchSemaphore(value:0)
        let lock = NSLock(); var calls = 0; var cleaned = false; var callbackCount = 0
        let caller = Thread.current
        let set = make { req,_,now,wall,cancelled in
            lock.lock(); calls += 1; lock.unlock()
            XCTAssertEqual(req,self.request(.processDetail,[.processes])); XCTAssertEqual(now,42); XCTAssertEqual(wall,Date(timeIntervalSince1970:1000))
            XCTAssertFalse(Thread.current === caller)
            entered.signal(); _ = gate.wait(timeout:.now()+2)
            lock.lock(); cleaned = true; lock.unlock()
            return .init(outcome:.failed(.readFailed))
        }
        defer { gate.signal() }
        // The catalogue control above guarantees all eleven constructors; avoid an early unwrap.
        for source in set.sources where source.source == .processDetail {
            let start = source.beginResult(request(.processDetail,[.processes])) { outcome in
                lock.lock(); let wasCleaned = cleaned; callbackCount += 1; lock.unlock()
                XCTAssertTrue(wasCleaned)
                XCTAssertEqual(outcome,.failed(.readFailed)); terminal.signal(); return false
            }
            XCTAssertNil(refusal(start))
            // Waiting is observation only. Missing callbacks are explicitly not behavioral-red evidence.
            if case .started(let handle) = start {
                _ = entered.wait(timeout:.now()+1)
                let before = Date(); handle.requestCancellation()
                XCTAssertLessThan(Date().timeIntervalSince(before),0.2)
                let related = set.sources.first { $0.source == .cpuFast }
                if let related {
                    XCTAssertEqual(refusal(related.beginResult(request(.cpuFast,[.cpu])) { _ in false }),.busy)
                }
                gate.signal(); _ = terminal.wait(timeout:.now()+1)
                lock.lock(); let n = calls; let t = callbackCount; lock.unlock()
                XCTAssertEqual(n,1); XCTAssertEqual(t,1)
            }
        }
    }
}

// Stage3b prospective worker/lease framework. All acquisitions below are injected;
// no native reads. A missing worker defers assertions inside its body, rather than
// turning a semaphore timeout into proof of cancellation, cleanup or baseline policy.
final class ModuleSourceAdapterPlatformWorkerTests: XCTestCase {
    private final class State {
        let lock = NSLock()
        var calls: [RichAcquisitionRequest] = []
        var terminals = 0
        var cleaned = false
        func read<T>(_ body: (State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(self) }
        func change(_ body: (State) -> Void) { lock.lock(); defer { lock.unlock() }; body(self) }
    }
    private func notReached(_ id: String, file: StaticString = #filePath, line: UInt = #line) { XCTFail("Not reached: \(id): acquisition body", file: file, line: line) }
    private func req(_ id: SourceID, _ serial: UInt64 = 71) -> RichAcquisitionRequest {
        let details: [SourceID: Set<DetailKind>] = [.cpuFast:[.cpu], .processDetail:[.processes], .diskCapacity:[.diskCapacity], .networkFast:[.networkTraffic], .networkDetail:[.networkInterface], .batteryCharge:[.batteryCharge], .batteryHealth:[.batteryHealth], .memoryFast:[.memory]]
        let metrics: Set<MetricID> = id == .diskFast ? [MetricCatalog.standard.resolve("disk.read-rate")!] : []
        return RichAcquisitionRequest(source:id, acquisitionID:serial, generation:9, metrics:metrics, details:details[id] ?? [])!
    }
    private func source(_ set: ModuleSourceSet, _ id: SourceID) -> DetailedPlatformMetricSource {
        // Catalogue is independently covered by Stage3a; failure is never a fabricated start.
        return set.sources.first { $0.source == id }!
    }
    private func refusal(_ start: SourceStart) -> SourceRefusal? {
        if case .refused(let reason) = start { return reason }; return nil
    }
    func testOneWorkerReceivesExactMetadataOffCallerAndCleansBeforeTerminal() {
        let state = State(); let entered = DispatchSemaphore(value:0)
        let release = DispatchSemaphore(value:0); let done = DispatchSemaphore(value:0)
        let caller = Thread.current; let request = req(.processDetail)
        let wall = Date(timeIntervalSince1970:123456)
        let set = ModuleSourceSet(clock:{123}, wallClock:{wall}, acquire:{ requestSeen, baseline, now, wallSeen, cancelled in
            state.change { $0.calls.append(requestSeen) }
            XCTAssertEqual(requestSeen,request); XCTAssertEqual(now,123); XCTAssertEqual(wallSeen,wall)
            XCTAssertFalse(Thread.current === caller)
            XCTAssertFalse(cancelled())
            entered.signal(); _ = release.wait(timeout:.now()+3)
            // Represents injected body's own resource cleanup, before handing back candidate.
            state.change { $0.cleaned = true }
            return .init(outcome:.failed(.readFailed))
        })
        defer { release.signal() }
        let before = Date()
        let start = source(set,.processDetail).beginResult(request) { outcome in
            state.change { $0.terminals += 1 }
            XCTAssertTrue(state.read { $0.cleaned })
            XCTAssertEqual(outcome,.failed(.readFailed))
            XCTAssertFalse(Thread.current === caller)
            done.signal(); return false
        }
        XCTAssertLessThan(Date().timeIntervalSince(before),0.2)
        XCTAssertNil(refusal(start))
        _ = entered.wait(timeout:.now()+2) // Observation, not an asserted timeout.
        let count = state.read { $0.calls.count }
        XCTAssertEqual(count,1)
        if count > 0 {
            XCTAssertEqual(state.read { $0.terminals },0)
        } else { notReached("metadata/offCaller/cleanup") }
        release.signal(); _ = done.wait(timeout:.now()+2)
        XCTAssertEqual(state.read { $0.terminals },1)
        XCTAssertEqual(state.read { $0.calls.count },1)
    }
    func testSharedPhysicalFamiliesRefuseWithoutBodyAndOtherFamilyProgresses() {
        // Each pair exercises a different physical family, not duplicate checks of one source.
        let pairs: [(SourceID,SourceID)] = [(.processDetail,.cpuFast),(.diskFast,.diskCapacity),(.networkFast,.networkDetail),(.batteryCharge,.batteryHealth)]
        for (held, sibling) in pairs {
            let state = State(); let entered = DispatchSemaphore(value:0)
            let release = DispatchSemaphore(value:0); let other = DispatchSemaphore(value:0)
            let done = DispatchSemaphore(value:0)
            let set = ModuleSourceSet(clock:{123},wallClock:{Date(timeIntervalSince1970:123456)},acquire:{ request,_,_,_,_ in
                state.change { $0.calls.append(request) }
                if request.source == held { entered.signal(); _ = release.wait(timeout:.now()+3) }
                if request.source == .memoryFast { other.signal() }
                return .init(outcome:.failed(.readFailed))
            })
            defer { release.signal() }
            let first = source(set,held).beginResult(req(held)) { _ in done.signal(); return false }
            XCTAssertNil(refusal(first))
            _ = entered.wait(timeout:.now()+2)
            XCTAssertEqual(state.read { $0.calls.filter { $0.source == held }.count },1)
            let refused = source(set,sibling).beginResult(req(sibling,72)) { _ in state.change { $0.terminals += 1 }; return false }
            XCTAssertEqual(refusal(refused),.busy)
            let independent = source(set,.memoryFast).beginResult(req(.memoryFast,73)) { _ in return false }
            XCTAssertNil(refusal(independent))
            _ = other.wait(timeout:.now()+2)
            XCTAssertEqual(state.read { $0.calls.filter { $0.source == .memoryFast }.count },1)
            XCTAssertEqual(state.read { $0.calls.filter { $0.source == sibling }.count },0)
            XCTAssertEqual(state.read { $0.terminals },0)
            release.signal(); _ = done.wait(timeout:.now()+2)
        }
    }
    func testCancelIsPromptIdempotentAndKeepsPhysicalLeaseDuringBodyAndTerminal() {
        let state = State(); let entered = DispatchSemaphore(value:0)
        let inspectCancel = DispatchSemaphore(value:0); let bodyRelease = DispatchSemaphore(value:0)
        let terminalEntered = DispatchSemaphore(value:0); let terminalRelease = DispatchSemaphore(value:0)
        let checked = DispatchSemaphore(value:0); let done = DispatchSemaphore(value:0)
        let set = ModuleSourceSet(clock:{123},wallClock:{Date(timeIntervalSince1970:123456)},acquire:{ request,_,_,_,cancelled in
            state.change { $0.calls.append(request) }; entered.signal()
            _ = inspectCancel.wait(timeout:.now()+3)
            XCTAssertTrue(cancelled()); XCTAssertTrue(cancelled())
            checked.signal(); _ = bodyRelease.wait(timeout:.now()+3)
            state.change { $0.cleaned = true }; return .init(outcome:.cancelled)
        })
        defer { inspectCancel.signal(); bodyRelease.signal(); terminalRelease.signal() }
        let start = source(set,.processDetail).beginResult(req(.processDetail)) { outcome in
            state.change { $0.terminals += 1 }
            XCTAssertTrue(state.read { $0.cleaned })
            XCTAssertEqual(outcome,.cancelled)
            terminalEntered.signal(); _ = terminalRelease.wait(timeout:.now()+3); done.signal(); return false
        }
        _ = entered.wait(timeout:.now()+2)
        XCTAssertEqual(state.read { $0.calls.count },1)
        if case .started(let handle) = start {
            let before = Date(); handle.requestCancellation(); handle.requestCancellation()
            XCTAssertLessThan(Date().timeIntervalSince(before),0.2)
            XCTAssertEqual(refusal(source(set,.cpuFast).beginResult(req(.cpuFast,72)) { _ in false }),.busy)
            inspectCancel.signal()
            if state.read({ !$0.calls.isEmpty }) {
                _ = checked.wait(timeout:.now()+2)
                XCTAssertEqual(state.read { $0.terminals },0)
                bodyRelease.signal()
                if terminalEntered.wait(timeout:.now()+2) == .success {
                    XCTAssertEqual(refusal(source(set,.cpuFast).beginResult(req(.cpuFast,73)) { _ in false }),.busy)
                    let duringTerminal = Date(); handle.requestCancellation()
                    XCTAssertLessThan(Date().timeIntervalSince(duringTerminal),0.2)
                    terminalRelease.signal(); _ = done.wait(timeout:.now()+2)
                    XCTAssertEqual(state.read { $0.terminals },1)
                } else { notReached("terminalBlockedLease/cancel") }
            } else { notReached("actualCancellation/cleanup/terminalLease") }
        } else { XCTFail("valid request must return started handle") }
    }
}

extension ModuleSourceAdapterPlatformWorkerTests {
}

// Stage3c: actual worker state/validation, synthetic typed fixtures only.
final class ModuleSourceAdapterPlatformStateTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970:123456)
    private func m(_ s:String) -> MetricID { MetricCatalog.standard.resolve(s)! }
    private func req(_ n:UInt64, _ source:SourceID = .diskFast, _ metrics:Set<MetricID>? = nil, _ details:Set<DetailKind> = []) -> RichAcquisitionRequest { RichAcquisitionRequest(source:source,acquisitionID:n,generation:9,metrics:metrics ?? [m("disk.read-rate")],details:details)! }
    private func sample(_ name:String = "disk.read-rate") -> MetricSample {
        let id = m(name)
        // Fixture units follow the fixed requested rate/utilization fields.
        return MetricSample(id:id,unit:name.hasSuffix("rate") ? .bytesPerSecond : .percent,state:.measuring,capturedAt:123,displayTime:wall)!
    }
    private func d(_ kind:DetailKind) -> DetailSample { DetailSample(kind:kind,state:.unavailable(.failed),capturedAt:123,displayTime:wall,completeness:.complete)! }
    private func result(_ samples:[MetricSample], _ details:[DetailSample] = []) -> SourceOutcome { .result(MonitoringResult(samples:samples,details:details)!) }
    private func disk(_ n:UInt64) -> ModuleProposedState { .disk(read:n,written:n+1,capturedAt:123) }
    private func baseline(_ value:ModuleProposedState,_ expected:UInt64?,_ id:String) {
        if let expected {
            if case .disk(let r,let w,let t) = value { XCTAssertEqual(r,expected,id); XCTAssertEqual(w,expected+1,id); XCTAssertEqual(t,123,id) }
            else { XCTFail("\(id): accepted baseline missing; downstream mutation semantics remain prerequisite-limited") }
        } else { if case .unchanged = value {} else { XCTFail("\(id): expected empty delta baseline") } }
    }
    private func start(_ set:ModuleSourceSet,_ request:RichAcquisitionRequest,_ terminal:@escaping(SourceOutcome)->Bool) -> SourceStart {
        let source = set.sources.first { $0.source == request.source }!
        let deadline = Date().addingTimeInterval(1)
        var receipt:SourceStart
        repeat {
            receipt = source.beginResult(request,completion:terminal)
            if case .refused(.busy) = receipt { Thread.sleep(forTimeInterval:0.001) } else { break }
        } while Date() < deadline
        if case .started = receipt {} else { XCTFail("genuine worker start required") }
        return receipt
    }
    private func run(_ set:ModuleSourceSet,_ request:RichAcquisitionRequest,_ accept:Bool = true,_ terminal:((SourceOutcome)->Void)? = nil) {
        let done = DispatchSemaphore(value:0)
        _ = start(set,request) { outcome in terminal?(outcome); done.signal(); return accept }
        XCTAssertEqual(done.wait(timeout:.now()+1),.success,"setup: genuine worker terminal required")
    }
    func testAcceptedCommitAndUnchangedPreservesBaseline() {
        let valid = result([sample()])
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,_ in
            if q.acquisitionID == 1 { self.baseline(b,nil,"COMMIT.initialEmpty"); return .init(outcome:valid,proposedState:self.disk(40)) }
            self.baseline(b,40,q.acquisitionID == 2 ? "COMMIT.trueReceiptVisible" : "COMMIT.unchangedDoesNotErase")
            return .init(outcome:valid)
        })
        run(set,req(1)); run(set,req(2)); run(set,req(3))
    }
    func testFalseReceiptFailureAndMalformedCannotAdvancePriorBaseline() {
        let valid = result([sample()])
        let cases:[(String,SourceOutcome,Bool)] = [("falseReceipt",valid,false),("readFailure",.failed(.readFailed),true),("malformed",result([sample("disk.write-rate")]),true)]
        for (id,outcome,accept) in cases {
            let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,_ in
                if q.acquisitionID == 1 { return .init(outcome:valid,proposedState:self.disk(40)) }
                self.baseline(b,40,"REJECT.\(id).\(q.acquisitionID == 2 ? "priorAccepted" : "noCommit")")
                return .init(outcome:q.acquisitionID == 2 ? outcome : valid,proposedState:q.acquisitionID == 2 ? self.disk(90) : .unchanged)
            })
            run(set,req(1)); run(set,req(2),accept) { actual in XCTAssertEqual(actual,id == "malformed" ? .failed(.invalidOutput) : outcome) }; run(set,req(3))
        }
    }
    func testExactResultSetsAndForwardedFailureOutcomes() {
        let good = result([sample("cpu.usage")],[d(.cpu)])
        let cases:[(String,SourceOutcome,SourceOutcome)] = [
            ("exact",good,good), ("missingNumeric",result([],[d(.cpu)]),.failed(.invalidOutput)),
            ("missingDetail",result([sample("cpu.usage")]),.failed(.invalidOutput)),
            ("extraNumeric",result([sample("cpu.usage"),sample("gpu.usage")],[d(.cpu)]),.failed(.invalidOutput)),
            ("wrongMetric",result([sample("gpu.usage")],[d(.cpu)]),.failed(.invalidOutput)),
            ("extraDetail",result([sample("cpu.usage")],[d(.cpu),d(.gpu)]),.failed(.invalidOutput)),
            ("wrongDetail",result([sample("cpu.usage")],[d(.gpu)]),.failed(.invalidOutput)),
            ("legacySamples",.samples([sample("cpu.usage")]),.failed(.invalidOutput)),
            ("cancelled",.cancelled,.cancelled), ("readFailure",.failed(.readFailed),.failed(.readFailed)),
            ("oversized",.failed(.oversized),.failed(.oversized)), ("invalidOutput",.failed(.invalidOutput),.failed(.invalidOutput))]
        for (id,outcome,expected) in cases {
            let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{_,_,_,_,_ in .init(outcome:outcome)})
            run(set,req(1,.cpuFast,[m("cpu.usage")],[.cpu])) { actual in XCTAssertEqual(actual,expected,id) }
        }
        XCTAssertNil(MonitoringResult(samples:[sample(),sample()],details:[])); XCTAssertNil(MonitoringResult(samples:[],details:[d(.cpu),d(.cpu)]))
        let later = MetricSample(id:m("cpu.usage"),unit:.percent,state:.measuring,capturedAt:124,displayTime:wall)!
        XCTAssertNil(MonitoringResult(samples:[later],details:[d(.cpu)]))
    }
    func testOwnerFailureInvalidationClearsDeltaBaseline() {
        let valid = result([sample()])
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,_ in
            if q.acquisitionID == 1 { return .init(outcome:valid,proposedState:self.disk(40)) }
            if q.acquisitionID == 2 { self.baseline(b,40,"FAILURE.priorAccepted"); return .init(outcome:.failed(.readFailed),proposedState:self.disk(90)) }
            self.baseline(b,nil,"FAILURE.ownerInvalidationClears.prerequisiteLimited"); return .init(outcome:valid)
        })
        run(set,req(1)); run(set,req(2),false) { _ in set.invalidate(source:.diskFast) }; run(set,req(3))
    }
    func testImmediateInvalidationDuringHeldOldWorkCannotRestore() {
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0), done = DispatchSemaphore(value:0)
        let valid = result([sample()])
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,_ in
            if q.acquisitionID == 1 { return .init(outcome:valid,proposedState:self.disk(40)) }
            if q.acquisitionID == 2 { self.baseline(b,40,"INVALIDATE.oldSnapshot"); entered.signal(); _ = release.wait(timeout:.now()+2); return .init(outcome:valid,proposedState:self.disk(90)) }
            self.baseline(b,nil,"INVALIDATE.oldCannotRestore.prerequisiteLimited"); return .init(outcome:valid)
        })
        defer { release.signal() }; run(set,req(1)); _ = start(set,req(2)) { _ in done.signal(); return true }
        XCTAssertEqual(entered.wait(timeout:.now()+1),.success)
        let before = Date(); set.invalidate(source:.diskCapacity); XCTAssertLessThan(Date().timeIntervalSince(before),0.2)
        let busy = set.sources.first { $0.source == .diskFast }!.beginResult(req(77)) { _ in false }
        if case .refused(.busy) = busy {} else { XCTFail("invalidation released physical lease early") }
        release.signal(); XCTAssertEqual(done.wait(timeout:.now()+1),.success); run(set,req(3))
    }
    func testCancellationPredicateAndTrueReceiptCannotCommit() {
        let entered = DispatchSemaphore(value:0), inspect = DispatchSemaphore(value:0), done = DispatchSemaphore(value:0)
        let valid = result([sample()])
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,cancelled in
            if q.acquisitionID == 1 { entered.signal(); _ = inspect.wait(timeout:.now()+2); XCTAssertTrue(cancelled()); XCTAssertTrue(cancelled()); return .init(outcome:valid,proposedState:self.disk(90)) }
            self.baseline(b,nil,"CANCELSTATE.noCommit.prerequisiteLimited"); return .init(outcome:valid)
        })
        defer { inspect.signal() }
        let receipt = start(set,req(1)) { actual in XCTAssertEqual(actual,valid); done.signal(); return true }
        XCTAssertEqual(entered.wait(timeout:.now()+1),.success)
        if case .started(let handle) = receipt { handle.requestCancellation(); handle.requestCancellation() }
        inspect.signal(); XCTAssertEqual(done.wait(timeout:.now()+1),.success); run(set,req(2))
    }
    func testAcceptedHookBeforeReleaseAndInvalidationCannotRestore() {
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
        let valid = result([sample()]); let lock = NSLock(); var calls = 0; var invalidate:(()->Void)?
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,_ in
            if q.acquisitionID == 1 { return .init(outcome:valid,proposedState:self.disk(40)) }
            self.baseline(b,nil,"HOOK.cannotRestore.prerequisiteLimited"); return .init(outcome:valid)
        },afterAcceptedBeforeRelease:{ source in
            lock.lock(); calls += 1; let first = calls == 1; lock.unlock()
            if first { XCTAssertEqual(source,.diskFast); invalidate?(); entered.signal(); _ = release.wait(timeout:.now()+2) }
        })
        invalidate = { set.invalidate(source:.diskFast) }; defer { release.signal(); invalidate = nil }
        run(set,req(1)); let reached = entered.wait(timeout:.now()+2) == .success
        XCTAssertTrue(reached)
        if reached {
            let busy = set.sources.first { $0.source == .diskCapacity }!.beginResult(req(9,.diskCapacity,[],[.diskCapacity])) { _ in false }
            if case .refused(.busy) = busy {} else { XCTFail("hook must precede lease release") }
        } else { XCTFail("Not reached: HOOK.physicalLeaseHeld: hook not invoked") }
        release.signal(); run(set,req(2),false)
        lock.lock(); let n = calls; lock.unlock(); XCTAssertEqual(n,1)
    }
    func testHookNotCalledForFailureOrMalformedTrueReceipt() {
        for (id,outcome) in [("failure",SourceOutcome.failed(.readFailed)),("malformed",result([sample("gpu.usage")]))] {
            let lock = NSLock(); var calls = 0
            let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{_,_,_,_,_ in .init(outcome:outcome)},afterAcceptedBeforeRelease:{_ in lock.lock(); calls += 1; lock.unlock()})
            run(set,req(1)); run(set,req(2),false)
            lock.lock(); let n = calls; lock.unlock(); XCTAssertEqual(n,0,"hook not called for \(id)")
        }
    }
    func testGlobalWakeDedupRetainsTotalsAndClearsDeltaCounters() {
        let valid = result([],[d(.networkTraffic)])
        let counters = [ModuleInterfaceCounters(name:"fixture0",index:1,received:100,sent:200)]
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,b,_,_,_ in
            if q.acquisitionID != 1 {
                if case .network(let interfaces,_,let tin,let tout) = b {
                    XCTAssertEqual(tin,7); XCTAssertEqual(tout,8)
                    if q.acquisitionID == 3 { XCTAssertEqual(interfaces.map(\.name),["fixture0"],"same epoch cannot erase newly accepted baseline") }
                    else { XCTAssertTrue(interfaces.isEmpty,"new epoch clears delta counters") }
                } else { XCTFail("WAKE: accepted retained totals missing; invalidation/dedup assertions deferred until commit works") }
            }
            return .init(outcome:valid,proposedState:.network(interfaces:counters,capturedAt:123,totalIn:7,totalOut:8))
        },afterAcceptedBeforeRelease:{ _ in
            // A slow commit, as on a busy machine: the next step must still see it.
            Thread.sleep(forTimeInterval:0.05)
        })
        // Each read finishes only once its state is committed and the worker released.
        func read(_ n:UInt64) { run(set,req(n,.networkFast,[],[.networkTraffic])); set.waitUntilReleased(.networkFast) }
        read(1); set.invalidateAll(epoch:50); read(2); set.invalidateAll(epoch:50); read(3); set.invalidateAll(epoch:51); read(4)
    }
}

extension ModuleSourceAdapterPlatformStateTests {
    func testNumericBeginValidRequestAndExplicitRefusals() {
        let done = DispatchSemaphore(value:0); let valid = SourceOutcome.samples([sample()])
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{ q,_,_,_,_ in
            XCTAssertEqual(q.metrics,[self.m("disk.read-rate")]); XCTAssertEqual(q.details,[])
            return .init(outcome:self.result([self.sample()]))
        })
        let source = set.sources.first { $0.source == .diskFast }!
        func numeric(_ id:SourceID,_ metric:String) -> AcquisitionRequest {
            AcquisitionRequest(sampling:SamplingRequest(identity:SubscriptionIdentity(consumer:"stage3c",incarnation:1)!,source:id,metrics:[m(metric)],requestedInterval:2)!,acquisitionID:71,generation:9)
        }
        let accepted = source.begin(numeric(.diskFast,"disk.read-rate")) { outcome in XCTAssertEqual(outcome,valid); done.signal() }
        if case .started = accepted { XCTAssertEqual(done.wait(timeout:.now()+1),.success) }
        else { XCTFail("valid numeric begin currently refused; body/projection deferred") }
        let wrongSource = source.begin(numeric(.cpuFast,"cpu.usage")) { _ in XCTFail("refused source cannot complete") }
        if case .refused(.wrongSource) = wrongSource {} else { XCTFail("wrong-source refusal required") }
        let unsupported = source.begin(numeric(.diskFast,"gpu.usage")) { _ in XCTFail("refused metric cannot complete") }
        if case .refused(.unsupportedMetrics) = unsupported {} else { XCTFail("unsupported metric refusal required") }
    }
    func testOldHandleIsolationHasPositiveCurrentCancellationControl() {
        let entered = DispatchSemaphore(value:0), inspect = DispatchSemaphore(value:0), inspected = DispatchSemaphore(value:0), checkCurrent = DispatchSemaphore(value:0), done = DispatchSemaphore(value:0)
        let lock = NSLock(); var ordinal = 0
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{_,_,_,_,cancelled in
            lock.lock(); ordinal += 1; let n = ordinal; lock.unlock()
            if n == 2 {
                entered.signal(); _ = inspect.wait(timeout:.now()+2)
                XCTAssertFalse(cancelled()); inspected.signal()
                _ = checkCurrent.wait(timeout:.now()+2)
                XCTAssertTrue(cancelled()); XCTAssertTrue(cancelled())
            }
            return .init(outcome:.cancelled)
        })
        defer { inspect.signal(); checkCurrent.signal() }
        let request = req(71)
        let old = start(set,request) { _ in done.signal(); return false }
        XCTAssertEqual(done.wait(timeout:.now()+1),.success)
        let current = start(set,request) { outcome in XCTAssertEqual(outcome,.cancelled); done.signal(); return false }
        XCTAssertEqual(entered.wait(timeout:.now()+1),.success)
        if case .started(let handle) = old { handle.requestCancellation(); handle.requestCancellation() }
        inspect.signal(); XCTAssertEqual(inspected.wait(timeout:.now()+1),.success)
        if case .started(let handle) = current { handle.requestCancellation(); handle.requestCancellation() }
        checkCurrent.signal(); XCTAssertEqual(done.wait(timeout:.now()+1),.success)
    }
}


/// Direct bridge red: body assertions are independently counted and deferred if inert entry refuses.
final class ModuleSourceAdapterMonitoringBridgeTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 777)
    private func notReached(_ s: String, file: StaticString = #filePath, line: UInt = #line) { XCTFail("Not reached: \(s)", file: file, line: line) }
    private func m(_ name: String) -> MetricID { MetricCatalog.standard.resolve(name)! }
    private func req(_ source: SourceID = .diskFast, _ metrics: Set<MetricID>? = nil, _ details: Set<DetailKind> = []) -> RichAcquisitionRequest {
        RichAcquisitionRequest(source: source, acquisitionID: 71, generation: 9, metrics: metrics ?? [m("disk.read-rate")], details: details)!
    }
    private func sample(_ name: String = "disk.read-rate", _ unit: MetricUnit = .bytesPerSecond) -> MetricSample {
        MetricSample(id: m(name), unit: unit, state: .available(FiniteNumber(7)!), capturedAt: 123, displayTime: wall)!
    }
    private func result(_ q: RichAcquisitionRequest) -> MonitoringResult {
        let samples = q.metrics.map { sample($0.rawValue, $0.rawValue == "battery.health" ? .percent : .bytesPerSecond) }
        let details = q.details.map { DetailSample(kind: $0, state: .unavailable(.unsupported), capturedAt: 123, displayTime: wall, completeness: .complete)! }
        return MonitoringResult(samples: samples, details: details)!
    }
    private func bridge(_ set: ModuleSourceSet, _ source: SourceID) -> DetailedMonitoringSource { set.monitoringSources.first { $0.source == source }! }
    private func assertStarted(_ receipt: MonitoringStart, _ name: String) -> Bool {
        if case .started = receipt { return true }
        XCTFail(name + ": bridge refused a valid acquisition; inner assertions deferred")
        return false
    }
    func testAllElevenMetadataAndSharedFamiliesRegisterInCore() {
        let set = ModuleSourceSet(clock: {123}, wallClock: {self.wall}, acquire: {_,_,_,_,_ in .init(outcome:.cancelled)})
        let entries = set.monitoringSources
        XCTAssertEqual(Set(entries.map(\.source)), Set(SourceID.allCases)); XCTAssertEqual(entries.count,11)
        for p in set.sources { let b = bridge(set,p.source); XCTAssertEqual(b.supportedMetrics,p.supportedMetrics); XCTAssertEqual(b.supportedDetails,p.supportedDetails) }
        for pair: [SourceID] in [[.cpuFast,.processDetail],[.diskFast,.diskCapacity],[.networkFast,.networkDetail],[.batteryCharge,.batteryHealth]] {
            XCTAssertEqual(bridge(set,pair[0]).family,bridge(set,pair[1]).family)
        }
        XCTAssertEqual(Set(entries.map(\.family)).count,7)
        _ = MonitoringService(sources: entries, clock: {123})
    }
    func testRichAndDetailOnlyEnterActualWorkerAndPreserveReceiptIdentityAndTimes() {
        for q in [req(), req(.processDetail,[],[.processes]), req(.networkDetail,[],[.networkInterface])] {
            let lock = NSLock(); var bodies = 0; var terminals = 0; var hooks = 0
            let done = DispatchSemaphore(value:0)
            let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{actual,_,clock,wall,_ in
                XCTAssertEqual(actual,q); XCTAssertEqual(clock,123); XCTAssertEqual(wall,self.wall)
                lock.lock(); bodies += 1; lock.unlock(); return .init(outcome:.result(self.result(q)))
            },afterAcceptedBeforeRelease:{_ in lock.lock(); hooks += 1; lock.unlock(); done.signal()})
            let receipt = bridge(set,q.source).startResult(q) { actual in
                XCTAssertEqual(actual,self.result(q)); lock.lock(); terminals += 1; lock.unlock(); return true
            }
            if assertStarted(receipt,"valid.\(q.source)") { XCTAssertEqual(done.wait(timeout:.now()+1),.success) }
            else { notReached("valid.worker/terminal/hook.\(q.source)") }
            lock.lock(); let counts = [bodies,terminals,hooks]; lock.unlock()
            XCTAssertEqual(counts,[1,1,1])
        }
    }
    func testFalseTerminalReceiptReachesPlatformAndSuppressesAcceptedHook() {
        let done = DispatchSemaphore(value:0); let lock = NSLock(); var bodyCount = 0; var terminalCount = 0; var hooks = 0
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,_,_,_,_ in
            lock.lock(); bodyCount += 1; lock.unlock(); return .init(outcome:.result(self.result(q)),proposedState:.disk(read:1,written:2,capturedAt:123))
        },afterAcceptedBeforeRelease:{_ in lock.lock(); hooks += 1; lock.unlock()})
        let receipt = bridge(set,.diskFast).startResult(req()) { _ in lock.lock(); terminalCount += 1; lock.unlock(); done.signal(); return false }
        if assertStarted(receipt,"falseReceipt") { XCTAssertEqual(done.wait(timeout:.now()+1),.success) } else { notReached("falseReceipt.actualBoolAndBaseline") }
        lock.lock(); let counts = [bodyCount,terminalCount,hooks]; lock.unlock(); XCTAssertEqual(counts,[1,1,0])
    }
    func testRefusalsMapOneToOneWithoutTerminalOrBody() {
        var bodies = 0; var terminals = 0
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{_,_,_,_,_ in bodies += 1; return .init(outcome:.cancelled)})
        let b = bridge(set,.diskFast)
        let cases: [(RichAcquisitionRequest,MonitoringRefusal)] = [(req(.cpuFast,[m("cpu.usage")]),.wrongSource),(req(.diskFast,[m("cpu.usage")]),.unsupportedMetrics),(req(.diskFast,[],[.processes]),.unsupportedDetails)]
        for (q,expected) in cases {
            let receipt = b.startResult(q) { _ in terminals += 1; return false }; 
            if case .refused(let actual) = receipt { XCTAssertEqual(actual,expected) } else { XCTFail("must refuse \(expected)") }
        }
        XCTAssertEqual(bodies,0); XCTAssertEqual(terminals,0)
    }
    func testBusyMappingUsesRealHeldPhysicalSiblingLease() {
        let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0), done = DispatchSemaphore(value:0)
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{_,_,_,_,_ in entered.signal(); _ = release.wait(timeout:.now()+2); return .init(outcome:.cancelled)})
        defer { release.signal() }
        let direct = set.sources.first {$0.source == .diskFast}!.beginResult(req()) {_ in done.signal(); return false}
        if case .started = direct {} else { XCTFail("direct physical control must start") }
        XCTAssertEqual(entered.wait(timeout:.now()+1),.success)
        let receipt = bridge(set,.diskCapacity).startResult(req(.diskCapacity,[],[.diskCapacity])) {_ in XCTFail("busy cannot terminal"); return false}
        if case .refused(let reason) = receipt { XCTAssertEqual(reason,.busy) } else { XCTFail("held sibling must refuse busy") }
        release.signal(); XCTAssertEqual(done.wait(timeout:.now()+1),.success)
    }
    func testFailuresSynthesizeExactRequestedFieldsWithInjectedClocks() {
        for (outcome,reason) in [(SourceOutcome.failed(.readFailed),UnavailableReason.failed),(.failed(.invalidOutput),.failed),(.failed(.oversized),.oversized),(.cancelled,.cancelled)] {
            let q = req(.batteryHealth,[m("battery.cycles"),m("battery.health")],[.batteryHealth])
            let done = DispatchSemaphore(value:0); let lock = NSLock(); var bodies = 0; var terminals = 0
            let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{_,_,_,_,_ in lock.lock(); bodies += 1; lock.unlock(); return .init(outcome:outcome)})
            let receipt = bridge(set,.batteryHealth).startResult(q) { result in
                XCTAssertEqual(Set(result.samples.map(\.id)),q.metrics); XCTAssertEqual(Set(result.details.map(\.kind)),q.details)
                for s in result.samples { XCTAssertEqual(s.state,.unavailable(reason)); XCTAssertEqual(s.capturedAt,123); XCTAssertEqual(s.displayTime,self.wall); XCTAssertEqual(s.unit,s.id == self.m("battery.health") ? .percent : .count) }
                for d in result.details { XCTAssertEqual(d.state,.unavailable(reason)); XCTAssertEqual(d.capturedAt,123); XCTAssertEqual(d.displayTime,self.wall) }
                lock.lock(); terminals += 1; lock.unlock(); done.signal(); return true
            }
            if assertStarted(receipt,"failure.\(reason)") { XCTAssertEqual(done.wait(timeout:.now()+1),.success) } else { notReached("failure.payload.\(reason)") }
            lock.lock(); let counts = [bodies,terminals]; lock.unlock(); XCTAssertEqual(counts,[1,1])
        }
    }
    func testNumericBridgeStartsActualSourceAndProjectsNumericOnly() {
        let done = DispatchSemaphore(value:0); let lock = NSLock(); var bodies = 0; var terminals = 0
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,_,_,_,_ in
            XCTAssertTrue(q.details.isEmpty); XCTAssertEqual(q.acquisitionID,71); XCTAssertEqual(q.generation,9)
            lock.lock(); bodies += 1; lock.unlock(); return .init(outcome:.result(self.result(q)))
        })
        let q = MonitoringInvocation(id:71,generation:9,source:.diskFast,metrics:[m("disk.read-rate")])
        let cancel = bridge(set,.diskFast).start(q) { samples in XCTAssertEqual(samples,[self.sample()]); lock.lock(); terminals += 1; lock.unlock(); done.signal() }
        XCTAssertNotNil(cancel)
        // nil remains legal in the legacy protocol; counts, not nil, prove inert failure.
        _ = done.wait(timeout:.now()+2)
        lock.lock(); let counts = [bodies,terminals]; lock.unlock(); XCTAssertEqual(counts,[1,1])
    }
}


extension ModuleSourceAdapterMonitoringBridgeTests {
    /// Direct platform setup/probe avoid treating a missing bridge callback as the baseline assertion.
    private func direct(_ set: ModuleSourceSet, id: UInt64, accept: Bool) {
        let done = DispatchSemaphore(value:0)
        let q = RichAcquisitionRequest(source:.diskFast,acquisitionID:id,generation:9,metrics:[m("disk.read-rate")],details:[])!
        let source = set.sources.first {$0.source == .diskFast}!
        let limit = Date().addingTimeInterval(1)
        var receipt: SourceStart
        repeat {
            receipt = source.beginResult(q) {_ in done.signal(); return accept}
            if case .refused(.busy) = receipt { Thread.sleep(forTimeInterval:0.001) } else { break }
        } while Date() < limit
        if case .started = receipt { XCTAssertEqual(done.wait(timeout:.now()+1),.success) } else { XCTFail("direct platform control failed") }
    }
    func testStartedFailuresInvalidatePreviouslyAcceptedPhysicalBaseline() {
        for outcome in [SourceOutcome.failed(.readFailed),.failed(.invalidOutput),.failed(.oversized)] {
            let done = DispatchSemaphore(value:0)
            let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,state,_,_,_ in
                switch q.acquisitionID {
                case 1: return .init(outcome:.result(self.result(q)),proposedState:.disk(read:40,written:50,capturedAt:123))
                case 71:
                    if case .disk(let r,_,_) = state { XCTAssertEqual(r,40) } else { XCTFail("seed must be accepted before bridge failure") }
                    return .init(outcome:outcome)
                default:
                    if case .unchanged = state {} else { XCTFail("bridge failure must invalidate established shared-family delta baseline") }
                    return .init(outcome:.result(self.result(q)))
                }
            })
            direct(set,id:1,accept:true)
            // First wait for the genuine seed worker's release; only busy is retried.
            let limit = Date().addingTimeInterval(1); var receipt: MonitoringStart
            repeat {
                receipt = bridge(set,.diskFast).startResult(req()) {_ in done.signal(); return true}
                if case .refused(.busy) = receipt { Thread.sleep(forTimeInterval:0.001) } else { break }
            } while Date() < limit
            if assertStarted(receipt,"failure.baseline.\(outcome)") {
                let completed = done.wait(timeout:.now()+1) == .success
                XCTAssertTrue(completed)
                if completed { direct(set,id:2,accept:false) } else { notReached("failure.baselineProbe: no terminal") }
            } else { notReached("failure.startedBodyAndBaselineProbe.\(outcome)") }
        }
    }
    func testFalseReceiptCannotAdvancePhysicalBaseline() {
        let done = DispatchSemaphore(value:0); let lock = NSLock(); var bridgeBodies = 0
        let set = ModuleSourceSet(clock:{123},wallClock:{self.wall},acquire:{q,state,_,_,_ in
            if q.acquisitionID == 71 {
                lock.lock(); bridgeBodies += 1; lock.unlock()
                return .init(outcome:.result(self.result(q)),proposedState:.disk(read:99,written:100,capturedAt:123))
            }
            if case .unchanged = state {} else { XCTFail("false bridge receipt committed state") }
            return .init(outcome:.result(self.result(q)))
        })
        let receipt = bridge(set,.diskFast).startResult(req()) {_ in done.signal(); return false}
        if assertStarted(receipt,"falseReceipt.baseline") { XCTAssertEqual(done.wait(timeout:.now()+1),.success) }
        else { notReached("falseReceipt.baselineSensitivity: bridge never entered") }
        direct(set,id:2,accept:false)
        lock.lock(); let count = bridgeBodies; lock.unlock(); XCTAssertEqual(count,1)
    }
}

@testable import BatteryBarPlatform

/// Stage4b calls the very projection used by ModuleMonitoringBridge; nil is compared whole.
final class ModuleSourceAdapterFailureProjectionTests: XCTestCase {
    func testWholeFailureResultsAllSourcesAndRequestedShapes() {
        let mappings: [(SourceID, [(String,MetricUnit)], [DetailKind])] = [
            (.cpuFast,[("cpu.usage",.percent)],[.cpu]),
            (.gpuFast,[("gpu.usage",.percent)],[.gpu]),
            (.memoryFast,[("memory.used",.bytes),("memory.total",.bytes),("memory.pressure",.percent)],[.memory]),
            (.diskFast,[("disk.read-rate",.bytesPerSecond),("disk.write-rate",.bytesPerSecond)],[.diskActivity]),
            (.diskCapacity,[("disk.used",.bytes)],[.diskCapacity]),
            (.networkFast,[("network.download-rate",.bytesPerSecond),("network.upload-rate",.bytesPerSecond)],[.networkTraffic]),
            (.networkDetail,[],[.networkInterface]),(.processDetail,[],[.processes]),
            (.sensors,[("sensors.temperature",.celsius),("sensors.fan-speed",.count)],[.sensors]),
            (.batteryCharge,[("battery.charge",.percent)],[.batteryCharge]),
            (.batteryHealth,[("battery.cycles",.count),("battery.health",.percent)],[.batteryHealth])]
        let failures: [(String,SourceOutcome,UnavailableReason)] = [("read",.failed(.readFailed),.failed),("invalid",.failed(.invalidOutput),.failed),("oversized",.failed(.oversized),.oversized),("cancelled",.cancelled,.cancelled)]
        let wall = Date(timeIntervalSince1970:777)
        for (source, fields, kinds) in mappings {
            var shapes = [("all",fields,kinds)]
            if !fields.isEmpty && !kinds.isEmpty { shapes += [("numeric",fields,[]),("detail",[],kinds)] }
            if fields.count > 1 { shapes.append(("subset",Array(fields.prefix(1)),[])) }
            for (shape, metrics, details) in shapes {
                let ids = Set(metrics.map { MetricCatalog.standard.resolve($0.0)! })
                let q = RichAcquisitionRequest(source:source,acquisitionID:71,generation:9,metrics:ids,details:Set(details))!
                for (name,outcome,reason) in failures {
                    let expected = MonitoringResult(samples:metrics.map { MetricSample(id:MetricCatalog.standard.resolve($0.0)!,unit:$0.1,state:.unavailable(reason),capturedAt:123,displayTime:wall)! },details:details.map { DetailSample(kind:$0,state:.unavailable(reason),capturedAt:123,displayTime:wall,completeness:.complete)! })
                    XCTAssertNotNil(expected,"valid expected fixture")
                    let id = "PROJECTION.\(source).\(shape).\(name)"
                    XCTAssertEqual(ModuleFailureProjection.make(request:q,outcome:outcome,capturedAt:123,displayTime:wall),expected,id)
                }
            }
        }
    }
    func testSuccessfulOutcomeIsNotFailureProjection() {
        let m = MetricCatalog.standard.resolve("cpu.usage")!, wall = Date(timeIntervalSince1970:777)
        let q = RichAcquisitionRequest(source:.cpuFast,acquisitionID:1,generation:0,metrics:[m],details:[])!
        let s = MetricSample(id:m,unit:.percent,state:.available(FiniteNumber(3)!),capturedAt:123,displayTime:wall)!
        let r = MonitoringResult(samples:[s],details:[])!
        XCTAssertNil(ModuleFailureProjection.make(request:q,outcome:.result(r),capturedAt:123,displayTime:wall))
    }
}

final class ModuleSourceAdapterPhysicalCoreRaceTests: XCTestCase {
    private final class State {
        let lock = NSLock(); var time = 20.0; var requests: [RichAcquisitionRequest] = []; var cancels = 0
        func now() -> Double { lock.lock(); defer { lock.unlock() }; return time }
        func advance(_ t: Double) { lock.lock(); time = t; lock.unlock() }
        func snapshot() -> [RichAcquisitionRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    }
    func testRichBusyAfterAcceptedFinishBeforePhysicalRelease() {
        for forced in [false,true] {
            let state = State(), held = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0), second = DispatchSemaphore(value:0)
            let wall = Date(timeIntervalSince1970:777), disk = MetricCatalog.standard.resolve("disk.read-rate")!, gpu = MetricCatalog.standard.resolve("gpu.usage")!
            let set = ModuleSourceSet(clock:{state.now()},wallClock:{wall},acquire:{q,baseline,t,w,cancelled in
                state.lock.lock(); state.requests.append(q); let count = state.requests.filter {$0.source == .diskFast}.count; state.lock.unlock()
                if cancelled() { state.lock.lock(); state.cancels += 1; state.lock.unlock() }
                if q.source == .diskFast && count == 2 {
                    if forced { if case .unchanged = baseline {} else { XCTFail("refresh invalidation must clear accepted baseline") } }
                    else { if case .disk(let read,_,_) = baseline { XCTAssertEqual(read,40) } else { XCTFail("accepted baseline must survive busy refusals") } }
                }
                let samples = q.metrics.map { MetricSample(id:$0,unit:q.source == .gpuFast ? .percent : .bytesPerSecond,state:.available(FiniteNumber(7)!),capturedAt:t,displayTime:w)! }
                return .init(outcome:.result(MonitoringResult(samples:samples,details:[])!),proposedState:q.source == .diskFast ? .disk(read:40,written:50,capturedAt:t) : .unchanged)
            },afterAcceptedBeforeRelease:{source in
                guard source == .diskFast else { return }
                if state.snapshot().filter({$0.source == .diskFast}).count == 1 { held.signal(); XCTAssertEqual(release.wait(timeout:.now()+5),.success) }
                else { second.signal() }
            })
            defer { release.signal() }
            var gaps = 0
            let core = MonitoringService(sources:set.monitoringSources,clock:{state.now()},invalidateBaseline:{set.invalidate(source:$0)},recordGap:{_ in gaps += 1})
            let who = SubscriptionIdentity(consumer:"physical-race",incarnation:1)!
            XCTAssertTrue(core.register(MonitoringDemand(identity:who,source:.diskFast,metrics:[disk],details:[],requestedInterval:2)!))
            core.drain(); XCTAssertEqual(held.wait(timeout:.now()+1),.success)
            let first = core.takeLatestDelivery(for:who)
            XCTAssertEqual(first?.first?.samples.first?.state,.available(FiniteNumber(7)!))
            XCTAssertEqual(core.diagnostics(.diskFast).pending,0)
            state.advance(22); if forced { core.refresh(.diskFast) }
            let before = core.diagnostics(.diskFast)
            for _ in 0..<2 {
                core.drain()
                XCTAssertEqual(core.diagnostics(.diskFast).pending,0)
                XCTAssertEqual(core.diagnostics(.diskFast).nextDeadline,before.nextDeadline)
                XCTAssertEqual(core.diagnostics(.diskFast).forceQueued,forced)
                XCTAssertEqual(core.takeLatestDelivery(for:who),nil)
                XCTAssertEqual(state.snapshot().count,1); XCTAssertEqual(gaps,0)
            }
            state.advance(33); core.drain(); core.drain()
            XCTAssertEqual(core.diagnostics(.diskFast).pending,0); XCTAssertEqual(core.diagnostics(.diskFast).status,.idle)
            XCTAssertEqual(core.diagnostics(.diskFast).nextDeadline,before.nextDeadline); XCTAssertEqual(gaps,0)
            // Normal stale aging may publish; its identity/capture must remain the accepted frame.
            if let stale = core.takeLatestDelivery(for:who)?.first {
                XCTAssertEqual(stale.acquisitionID,first?.first?.acquisitionID)
                XCTAssertEqual(stale.samples.first?.capturedAt,20)
                XCTAssertEqual(stale.samples.first?.state,.stale(FiniteNumber(7)!))
            }
            XCTAssertTrue(core.register(MonitoringDemand(identity:who,source:.gpuFast,metrics:[gpu],details:[],requestedInterval:2)!))
            core.drain()
            // A queue fence is provided by a bounded synchronous callback from the GPU worker.
            let limit = Date().addingTimeInterval(1)
            while state.snapshot().filter({$0.source == .gpuFast}).isEmpty && Date() < limit { Thread.sleep(forTimeInterval:0.001) }
            XCTAssertEqual(state.snapshot().filter({$0.source == .gpuFast}).count,1)
            release.signal()
            // Worker release is private; retry only busy refusal, bounded, with no native extra start.
            let until = Date().addingTimeInterval(1)
            while state.snapshot().filter({$0.source == .diskFast}).count < 2 && Date() < until { core.drain(); Thread.sleep(forTimeInterval:0.001) }
            XCTAssertEqual(second.wait(timeout:.now()+1),.success)
            let disks = state.snapshot().filter {$0.source == .diskFast}
            XCTAssertEqual(disks.count,2)
            if disks.count == 2 { XCTAssertGreaterThan(disks[1].acquisitionID,disks[0].acquisitionID); XCTAssertEqual(disks[1].generation,forced ? 1 : 0) }
            XCTAssertEqual(core.diagnostics(.diskFast).forceQueued,false); XCTAssertEqual(core.diagnostics(.diskFast).nextDeadline,35)
            state.lock.lock(); let cancels = state.cancels; state.lock.unlock(); XCTAssertEqual(cancels,0); XCTAssertEqual(gaps,0)
        }
    }
}

extension ModuleSourceAdapterPhysicalCoreRaceTests {
    func testActualFamilyOldEpochCallbackCannotRestoreBaselineThenFreshAcceptanceCan() {
        let state = State(), entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0), oldDone = DispatchSemaphore(value:0), freshDone = DispatchSemaphore(value:0), probeDone = DispatchSemaphore(value:0)
        let metric = MetricCatalog.standard.resolve("disk.read-rate")!, wall = Date(timeIntervalSince1970:777)
        let set = ModuleSourceSet(clock:{state.now()},wallClock:{wall},acquire:{q,baseline,t,w,_ in
            state.lock.lock(); state.requests.append(q); let n = state.requests.count; state.lock.unlock()
            if n == 1 { entered.signal(); XCTAssertEqual(release.wait(timeout:.now()+3),.success) }
            if n == 2 { if case .unchanged = baseline {} else { XCTFail("old epoch restored baseline") } }
            if n == 3 { if case .disk(let r,_,_) = baseline { XCTAssertEqual(r,40) } else { XCTFail("fresh acceptance failed to commit") }; probeDone.signal() }
            let sample = MetricSample(id:metric,unit:.bytesPerSecond,state:.available(FiniteNumber(7)!),capturedAt:t,displayTime:w)!
            return .init(outcome:.result(MonitoringResult(samples:[sample],details:[])!),proposedState:.disk(read:40,written:50,capturedAt:t))
        },afterAcceptedBeforeRelease:{_ in freshDone.signal()})
        defer { release.signal() }
        let bridge = set.monitoringSources.first {$0.source == .diskFast}!
        func q(_ id:UInt64,_ generation:UInt64) -> RichAcquisitionRequest { RichAcquisitionRequest(source:.diskFast,acquisitionID:id,generation:generation,metrics:[metric],details:[])! }
        if case .started = bridge.startResult(q(1,0),terminal:{_ in oldDone.signal(); return true}) {} else { XCTFail("old start") }
        XCTAssertEqual(entered.wait(timeout:.now()+1),.success)
        set.invalidateAll(epoch:1)
        release.signal(); XCTAssertEqual(oldDone.wait(timeout:.now()+1),.success)
        // Callback receipt alone cannot commit a candidate captured before invalidation.
        let until = Date().addingTimeInterval(1); var started = false
        repeat {
            if case .started = bridge.startResult(q(2,1),terminal:{_ in true}) { started = true; break }
            Thread.sleep(forTimeInterval:0.001)
        } while Date() < until
        XCTAssertTrue(started); XCTAssertEqual(freshDone.wait(timeout:.now()+1),.success)
        // Hook is before commit/release; use bounded busy-only retries for the genuine next worker.
        let limit = Date().addingTimeInterval(1); var probed = false
        repeat {
            if case .started = bridge.startResult(q(3,1),terminal:{_ in false}) { probed = true; break }
            Thread.sleep(forTimeInterval:0.001)
        } while Date() < limit
        XCTAssertTrue(probed); XCTAssertEqual(probeDone.wait(timeout:.now()+1),.success)
        XCTAssertEqual(state.snapshot().count,3)
    }
}

extension ModuleSourceAdapterPhysicalCoreRaceTests {
    func testActualFamilyBusyRefusalsPreserveSiblingCursor() {
        let state = State(), held = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0), capacityEntered = DispatchSemaphore(value:0)
        let wall = Date(timeIntervalSince1970:777), metric = MetricCatalog.standard.resolve("disk.read-rate")!
        let set = ModuleSourceSet(clock:{state.now()},wallClock:{wall},acquire:{q,_,t,w,_ in
            state.lock.lock(); state.requests.append(q); state.lock.unlock()
            if q.source == .diskCapacity { capacityEntered.signal() }
            let samples = q.metrics.map { MetricSample(id:$0,unit:.bytesPerSecond,state:.available(FiniteNumber(7)!),capturedAt:t,displayTime:w)! }
            let details = q.details.map { DetailSample(kind:$0,state:.unavailable(.unsupported),capturedAt:t,displayTime:w,completeness:.complete)! }
            return .init(outcome:.result(MonitoringResult(samples:samples,details:details)!))
        },afterAcceptedBeforeRelease:{source in
            if source == .diskFast && state.snapshot().count == 1 { held.signal(); XCTAssertEqual(release.wait(timeout:.now()+3),.success) }
        })
        defer { release.signal() }
        let core = MonitoringService(sources:set.monitoringSources,clock:{state.now()},invalidateBaseline:{set.invalidate(source:$0)})
        let who = SubscriptionIdentity(consumer:"sibling-cursor",incarnation:1)!
        XCTAssertTrue(core.register(MonitoringDemand(identity:who,source:.diskFast,metrics:[metric],details:[],requestedInterval:2)!))
        core.drain(); XCTAssertEqual(held.wait(timeout:.now()+1),.success)
        XCTAssertTrue(core.register(MonitoringDemand(identity:who,source:.diskCapacity,metrics:[],details:[.diskCapacity],requestedInterval:30)!))
        state.advance(22); core.refresh(.diskFast)
        core.drain(); core.drain()
        XCTAssertEqual(state.snapshot().map(\.source),[.diskFast])
        XCTAssertEqual(core.diagnostics(.diskCapacity).pending,0)
        XCTAssertEqual(core.diagnostics(.diskFast).forceQueued,true)
        release.signal()
        let until = Date().addingTimeInterval(1)
        while state.snapshot().count < 2 && Date() < until { core.drain(); Thread.sleep(forTimeInterval:0.001) }
        XCTAssertEqual(capacityEntered.wait(timeout:.now()+1),.success)
        let requests = state.snapshot()
        XCTAssertEqual(requests.map(\.source),[.diskFast,.diskCapacity])
        XCTAssertEqual(core.diagnostics(.diskFast).forceQueued,true)
    }
}

/// Prospective SA06 serialization contract. No native reads and no parser replica.
/// Numeric-only bytes keep the original numeric row schema.
/// Rich bytes wrap those rows and typed detail rows in sorted-key JSON.
final class ModuleSourceAdapterCodecTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 0)
    private func sample(_ name: String) -> MetricSample {
        MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: .percent,
                     state: .available(FiniteNumber(7)!), capturedAt: 12, displayTime: wall)!
    }
    func testNumericLiteralContractAndCanonicalPermutation() {
        let cpu = sample("cpu.usage"), gpu = sample("gpu.usage")
        let expected = Data(#"[{"capturedAt":12,"displayTime":0,"id":"cpu.usage","state":"available","unit":"percent","value":7},{"capturedAt":12,"displayTime":0,"id":"gpu.usage","state":"available","unit":"percent","value":7}]"#.utf8)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[cpu,gpu],details:[]),expected)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[gpu,cpu],details:[]),expected)
        XCTAssertNotNil(MonitoringResult(samples:[gpu,cpu],details:[]))
    }
    func testRichTypedPayloadLiteralContract() {
        let gpu = GPUDetail(model:"synthetic\n\"gpu",cores:2,devicePercent:FiniteNumber(7),rendererPercent:nil,tilerPercent:nil,memoryBytes:0)
        XCTAssertNotNil(gpu)
        // Optional chaining deliberately continues to the targeted byte assertion if setup fails.
        let detail = gpu.flatMap { DetailSample(kind:.gpu,state:.available(.gpu($0)),capturedAt:12,displayTime:wall,completeness:.complete) }
        XCTAssertNotNil(detail)
        let expected = Data(#"{"details":[{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"gpu","payload":{"cores":2,"devicePercent":7,"memoryBytes":0,"model":"synthetic\n\"gpu","rendererPercent":null,"tilerPercent":null},"state":"available"}],"samples":[]}"#.utf8)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[],details:detail.map {[$0]} ?? []),expected)
        XCTAssertNotNil(MonitoringResult(samples:[],details:detail.map {[$0]} ?? []))
    }
    func testNumeric128ActualEncodedControlAndSharedCodec() throws {
        let catalog = MetricCatalog(rawValues:(0..<128).map { "fixture." + String(repeating:"a",count:51) + String(format:"%03d",$0) })!
        let samples = catalog.allIDs.reversed().map { MetricSample(id:$0,unit:.bytes,state:.available(FiniteNumber(Double.greatestFiniteMagnitude)!),capturedAt:12,displayTime:wall)! }
        // This is the existing documented numeric representation, a byte oracle,
        // not an alternative parser or a guessed bytes-per-field estimate.
        let rows:[[String:Any]] = samples.sorted {$0.id.rawValue < $1.id.rawValue}.map { item in
            ["id":item.id.rawValue,"unit":"bytes","state":"available","value":Double.greatestFiniteMagnitude,"capturedAt":12,"displayTime":0]
        }
        let expected = try JSONSerialization.data(withJSONObject:rows,options:[.sortedKeys])
        XCTAssertLessThan(expected.count,65536); XCTAssertEqual(samples.count,128)
        XCTAssertNotNil(MonitoringResult(samples:samples,details:[]))
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:samples,details:[]),expected)
    }
    func testMaxTypedCollectionsAreRealConstructibleControls() {
        let levels = (0..<8).map {_ in CPULevel(name:String(repeating:"\u{0000}",count:256),cpuIndices:Array(repeating:UInt32.max,count:128),busyPercent:FiniteNumber(100))! }
        let cpu = CPUDetail(userPercent:FiniteNumber(100)!,systemPercent:FiniteNumber(0)!,idlePercent:FiniteNumber(0)!,loadAverages:[nil,nil,nil],topologyVerified:true,levels:levels)
        let records = (0..<5).map {_ in ProcessRecord(rawExecutableName:String(repeating:"\u{0000}",count:256),cpuPercent:FiniteNumber(Double.greatestFiniteMagnitude)!,rssBytes:UInt64.max)!}
        let processes = ProcessDetail(records: records, memoryRecords: records)
        let fans = SensorsDetail(hidCapability:.available,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,fans:(0..<9).map {_ in FanRecord(rpm:FiniteNumber(100000)!,maximum:FiniteNumber(100000))!})
        XCTAssertNotNil(cpu); XCTAssertNotNil(processes); XCTAssertNotNil(fans)
        XCTAssertEqual(levels.reduce(0) {$0+$1.cpuIndices.count},1024)
        // Array row-bearing collections: 8 levels + 5 CPU + 5 RSS + 9 fans = 27.
        // Indices are topology metadata, not 1024 fabricated display rows.
        XCTAssertEqual(levels.count + (processes?.records.count ?? 0) + (processes?.memoryRecords.count ?? 0) + (fans?.fans.count ?? 0),27, "Bounded payload carries both process rankings")
    }
}

extension ModuleSourceAdapterCodecTests {
    /// A complete, independently specified wire fixture. No production encoder is
    /// copied: these dictionaries freeze field names/nulls for all ten payloads.
    private func richFixture(controls: Int, modelLength: Int) throws -> (samples:[MetricSample],details:[DetailSample],bytes:Data) {
        let label = String(repeating:"\u{0000}",count:controls) + String(repeating:"a",count:256-controls)
        let hostile = String(repeating:"\u{0000}",count:256), model = String(repeating:"m",count:modelLength)
        let zero = FiniteNumber(0)!, null = NSNull()
        let levels = (0..<8).map {_ in CPULevel(name:label,cpuIndices:Array(repeating:UInt32.max,count:128),busyPercent:zero)!}
        let fan = FanRecord(rpm:zero,maximum:zero)!, process = ProcessRecord(rawExecutableName:hostile,cpuPercent:zero,rssBytes:0)!
        let payloads:[(DetailKind,ModuleDetail,[String:Any])] = [
            (.cpu,.cpu(CPUDetail(userPercent:zero,systemPercent:zero,idlePercent:FiniteNumber(100)!,loadAverages:[nil,nil,nil],topologyVerified:true,levels:levels)!),
             ["userPercent":0,"systemPercent":0,"idlePercent":100,"loadAverages":[null,null,null],"topologyVerified":true,"levels":(0..<8).map {_ in ["name":label,"cpuIndices":Array(repeating:UInt32.max,count:128),"busyPercent":0,"coreBusyPercents":[]] as [String:Any]}]),
            (.gpu,.gpu(GPUDetail(model:model,cores:2,devicePercent:zero,rendererPercent:nil,tilerPercent:nil,memoryBytes:0)!),["model":model,"cores":2,"devicePercent":0,"rendererPercent":null,"tilerPercent":null,"memoryBytes":0]),
            (.memory,.memory(MemoryDetail(total:1,app:0,wired:0,compressed:0,cached:0,used:0,swap:MemorySwap(used:0,total:0),pressureLevel:0,freePercent:zero)!),["total":1,"app":0,"wired":0,"compressed":0,"cached":0,"used":0,"swap":["used":0,"total":0],"pressureLevel":0,"freePercent":0]),
            (.diskCapacity,.diskCapacity(DiskCapacityDetail(used:0,total:1,free:1)!),["used":0,"total":1,"free":1,"volumeName":null]),
            (.networkTraffic,.networkTraffic(NetworkTrafficDetail(downRate:zero,upRate:zero,totalIn:0,totalOut:0,coverage:.complete)!),["downRate":0,"upRate":0,"totalIn":0,"totalOut":0,"coverage":"complete"]),
            (.networkInterface,.networkInterface(NetworkInterfaceDetail(bsdName:hostile,displayName:hostile,ipv4:hostile)!),["bsdName":hostile,"displayName":hostile,"ipv4":hostile,"router":null]),
            (.sensors,.sensors(SensorsDetail(hidCapability:.available,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,fans:Array(repeating:fan,count:9))!),["hidCapability":"available","cpuMaximum":null,"cpuAverage":null,"ssd":null,"battery":null,"fans":Array(repeating:["rpm":0,"maximum":0],count:9)]),
            (.batteryCharge,.batteryCharge(BatteryChargeDetail(presence:.present,chargePercent:zero,charging:false,powerSource:.adapter,
                timeRemaining:BatteryTimeEstimate(direction:.untilFull,minutes:6000),adapterWatts:1000,livePowerWatts:FiniteNumber(-1000))!),
             ["presence":"present","chargePercent":0,"charging":false,"powerSource":"adapter","timeRemaining":["direction":"untilFull","minutes":6000],
              "adapterWatts":1000,"livePowerWatts":-1000,"remainingCapacityMilliampHours":null,"fullChargeCapacityMilliampHours":null,
              "voltageMillivolts":null,"currentMilliamps":null,"systemPowerMilliwatts":null,"adapterVoltageMillivolts":null,"adapterCurrentMilliamps":null]),
            (.batteryHealth,.batteryHealth(BatteryHealthDetail(presence:.present,cycles:0,rawCondition:hostile,rawMaximumCapacity:hostile,capacitySource:.macOS)!),["presence":"present","cycles":0,"rawCondition":hostile,"rawMaximumCapacity":hostile,"capacitySource":"macOS","designCapacityMilliampHours":null]),
            (.processes,.processes(ProcessDetail(records:Array(repeating:process,count:5),memoryRecords:Array(repeating:process,count:5))!),
             ["records":Array(repeating:["rawExecutableName":hostile,"cpuPercent":0,"rssBytes":0,"pid":null] as [String:Any],count:5),
              "memoryRecords":Array(repeating:["rawExecutableName":hostile,"cpuPercent":0,"rssBytes":0,"pid":null] as [String:Any],count:5)])
        ]
        let catalog = MetricCatalog(rawValues:(0..<128).map {"fixture."+String(repeating:"a",count:51)+String(format:"%03d",$0)})!
        let samples = catalog.allIDs.map {MetricSample(id:$0,unit:.bytes,state:.available(FiniteNumber(Double.greatestFiniteMagnitude)!),capturedAt:Double.greatestFiniteMagnitude,displayTime:wall)!}
        let rows:[[String:Any]] = samples.map { ["id":$0.id.rawValue,"unit":"bytes","state":"available","value":Double.greatestFiniteMagnitude,"capturedAt":Double.greatestFiniteMagnitude,"displayTime":0] }
        let details = payloads.map {DetailSample(kind:$0.0,state:.available($0.1),capturedAt:Double.greatestFiniteMagnitude,displayTime:wall,completeness:.complete)!}
        let detailRows:[[String:Any]] = payloads.sorted {$0.0.rawValue < $1.0.rawValue}.map {["kind":$0.0.rawValue,"state":"available","payload":$0.2,"capturedAt":Double.greatestFiniteMagnitude,"displayTime":0,"completeness":"complete"]}
        return (samples,details,try JSONSerialization.data(withJSONObject:["samples":rows,"details":detailRows],options:[.sortedKeys]))
    }
    func testAllPayloadsAndActualExact64KiBConstructorBoundary() throws {
        let low = try richFixture(controls:0,modelLength:0), high = try richFixture(controls:256,modelLength:256)
        XCTAssertLessThan(low.bytes.count,65536); XCTAssertGreaterThan(high.bytes.count,65537)
        // Replacing 'a' with NUL costs exactly five JSON bytes per label and
        // eight levels share it. Varying an ASCII model fills the remaining gap.
        let n = max(0,min(256,(65536-low.bytes.count)/40))
        let base = try richFixture(controls:n,modelLength:0)
        let remainder = 65536-base.bytes.count
        XCTAssertTrue((0...255).contains(remainder))
        // No early return: even a failed search/setup control reaches the named
        // actual constructor comparisons with bounded fixture parameters.
        let edge = try richFixture(controls:n,modelLength:max(0,min(255,remainder)))
        let over = try richFixture(controls:n,modelLength:max(1,min(256,remainder+1)))
        XCTAssertEqual(edge.bytes.count,65536)
        XCTAssertEqual(over.bytes.count,65537)
        XCTAssertNotNil(MonitoringResult(samples:edge.samples,details:edge.details))
        XCTAssertTrue(MonitoringResult(samples:over.samples,details:over.details) == nil, "A 65,537-byte batch including both process rankings must be rejected")
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:edge.samples,details:edge.details),edge.bytes)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:over.samples,details:over.details),over.bytes)
    }
}

extension ModuleSourceAdapterCodecTests {
    /// 1.2 disk popover (Issue #353): the activity counters and the volume name travel in the batch.
    func testDiskActivityAndVolumeNameAreValidatedAndEncoded() throws {
        XCTAssertNil(DiskActivityDetail(readOps:FiniteNumber(-1),writeOps:nil,readErrors:0,writeErrors:0,readRetries:0,writeRetries:0), "No negative operations rate")
        XCTAssertNil(DiskActivityDetail(readOps:nil,writeOps:FiniteNumber(-0.5),readErrors:0,writeErrors:0,readRetries:0,writeRetries:0))
        XCTAssertNil(DiskCapacityDetail(used:0,total:1,free:1,volumeName:String(repeating:"x",count:257)), "The name is a bounded label")
        let activity = DiskActivityDetail(readOps:FiniteNumber(12.5),writeOps:nil,readErrors:1,writeErrors:2,readRetries:3,writeRetries:UInt64.max)!
        let capacity = DiskCapacityDetail(used:1,total:3,free:2,volumeName:"Macintosh \"HD\"")!
        let details = [DetailSample(kind:.diskCapacity,state:.available(.diskCapacity(capacity)),capturedAt:12,displayTime:wall,completeness:.complete)!,
                       DetailSample(kind:.diskActivity,state:.available(.diskActivity(activity)),capturedAt:12,displayTime:wall,completeness:.complete)!]
        let expected = Data(#"{"details":[{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"diskActivity","payload":{"readErrors":1,"readOps":12.5,"readRetries":3,"writeErrors":2,"writeOps":null,"writeRetries":18446744073709551615},"state":"available"},{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"diskCapacity","payload":{"free":2,"total":3,"used":1,"volumeName":"Macintosh \"HD\""},"state":"available"}],"samples":[]}"#.utf8)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[],details:details),expected)
        let unnamed = DetailSample(kind:.diskCapacity,state:.available(.diskCapacity(DiskCapacityDetail(used:1,total:3,free:2)!)),capturedAt:12,displayTime:wall,completeness:.complete)!
        let encoded = MonitoringBatchCodec.encode(samples:[],details:[unnamed]).flatMap { String(data:$0,encoding:.utf8) } ?? ""
        XCTAssertTrue(encoded.contains(#""volumeName":null"#), "No name is an explicit null")
        let unknown = DetailSample(kind:.diskActivity,state:.available(.diskActivity(DiskActivityDetail(readOps:nil,writeOps:nil,readErrors:nil,writeErrors:nil,readRetries:nil,writeRetries:nil)!)),capturedAt:12,displayTime:wall,completeness:.complete)!
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[],details:[unknown]),
                       Data(#"{"details":[{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"diskActivity","payload":{"readErrors":null,"readOps":null,"readRetries":null,"writeErrors":null,"writeOps":null,"writeRetries":null},"state":"available"}],"samples":[]}"#.utf8),
                       "Unknown counters are explicit nulls, never zero")
        // The disk.fast batch at its largest: both rates and the activity detail at their extremes.
        let rates = ["disk.read-rate","disk.write-rate"].map { MetricSample(id:MetricCatalog.standard.resolve($0)!,unit:.bytesPerSecond,state:.available(FiniteNumber(Double.greatestFiniteMagnitude)!),capturedAt:12,displayTime:wall)! }
        let extreme = DiskActivityDetail(readOps:FiniteNumber(Double.greatestFiniteMagnitude),writeOps:FiniteNumber(Double.greatestFiniteMagnitude),
                                         readErrors:UInt64.max,writeErrors:UInt64.max,readRetries:UInt64.max,writeRetries:UInt64.max)!
        let batch = [DetailSample(kind:.diskActivity,state:.available(.diskActivity(extreme)),capturedAt:12,displayTime:wall,completeness:.complete)!]
        XCTAssertNotNil(MonitoringResult(samples:rates,details:batch))
        XCTAssertLessThan(MonitoringBatchCodec.encode(samples:rates,details:batch)?.count ?? .max, 65536)
    }

    /// 1.2 CPU popover: per-core values travel with their cluster and are checked like it.
    func testPerCoreBusyPercentsAreValidatedEncodedAndFitAtTheLimit() throws {
        XCTAssertNil(CPULevel(name:"Super",cpuIndices:[0,1],busyPercent:nil,coreBusyPercents:[FiniteNumber(1)]), "One value per core or none")
        XCTAssertNil(CPULevel(name:"Super",cpuIndices:[0],busyPercent:nil,coreBusyPercents:[FiniteNumber(101)]), "A core is at most 100 % busy")
        XCTAssertNil(CPULevel(name:"Super",cpuIndices:[0],busyPercent:nil,coreBusyPercents:[FiniteNumber(-1)]))
        XCTAssertNotNil(CPULevel(name:"Super",cpuIndices:[0,1],busyPercent:nil,coreBusyPercents:[FiniteNumber(12.5),nil]))
        let level = CPULevel(name:"Super",cpuIndices:[3,4],busyPercent:FiniteNumber(30),coreBusyPercents:[FiniteNumber(12.5),nil])!
        let cpu = CPUDetail(userPercent:FiniteNumber(20)!,systemPercent:FiniteNumber(10)!,idlePercent:FiniteNumber(70)!,loadAverages:[nil,nil,nil],topologyVerified:true,levels:[level])!
        let detail = DetailSample(kind:.cpu,state:.available(.cpu(cpu)),capturedAt:12,displayTime:wall,completeness:.complete)!
        let expected = Data(#"{"details":[{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"cpu","payload":{"idlePercent":70,"levels":[{"busyPercent":30,"coreBusyPercents":[12.5,null],"cpuIndices":[3,4],"name":"Super"}],"loadAverages":[null,null,null],"systemPercent":10,"topologyVerified":true,"userPercent":20},"state":"available"}],"samples":[]}"#.utf8)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[],details:[detail]),expected)
        // The largest CPU reading: 1,024 cores, each with the longest percent text, still fits one batch.
        let longest = FiniteNumber(99.99999999999999)!
        let levels = (0..<8).map {_ in CPULevel(name:String(repeating:"\u{0000}",count:256),cpuIndices:Array(repeating:UInt32.max,count:128),busyPercent:longest,coreBusyPercents:Array(repeating:longest,count:128))! }
        let largest = CPUDetail(userPercent:longest,systemPercent:FiniteNumber(0)!,idlePercent:FiniteNumber(0)!,loadAverages:[longest,longest,longest],topologyVerified:true,levels:levels)!
        let usage = MetricSample(id:MetricCatalog.standard.resolve("cpu.usage")!,unit:.percent,state:.available(longest),capturedAt:Double.greatestFiniteMagnitude,displayTime:wall)!
        let full = DetailSample(kind:.cpu,state:.available(.cpu(largest)),capturedAt:Double.greatestFiniteMagnitude,displayTime:wall,completeness:.complete)!
        XCTAssertNotNil(MonitoringResult(samples:[usage],details:[full]))
    }
    func testProcessPidsAreEncoded() {
        let record = ProcessRecord(rawExecutableName:"helper",cpuPercent:FiniteNumber(4)!,pid:42)!
        let detail = DetailSample(kind:.processes,state:.available(.processes(ProcessDetail(records:[record])!)),capturedAt:12,displayTime:wall,completeness:.complete)!
        let expected = Data(#"{"details":[{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"processes","payload":{"memoryRecords":[],"records":[{"cpuPercent":4,"pid":42,"rawExecutableName":"helper","rssBytes":null}]},"state":"available"}],"samples":[]}"#.utf8)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[],details:[detail]),expected)
    }
}

extension ModuleSourceAdapterCodecTests {
    func testActualCorePlatformSmallBatchAcceptanceControl() {
        let metric = MetricCatalog.standard.resolve("gpu.usage")!
        let payload = GPUDetail(model:"synthetic",cores:2,devicePercent:FiniteNumber(7),rendererPercent:nil,tilerPercent:nil,memoryBytes:0)!
        let result = MonitoringResult(samples:[sample("gpu.usage")],details:[DetailSample(kind:.gpu,state:.available(.gpu(payload)),capturedAt:12,displayTime:wall,completeness:.complete)!])!
        let cleaned = DispatchSemaphore(value:0)
        let set = ModuleSourceSet(clock:{12},wallClock:{Date(timeIntervalSince1970:0)},acquire:{_,_,_,_,_ in
            .init(outcome:.result(result))
        },afterAcceptedBeforeRelease:{_ in cleaned.signal()})
        let core = MonitoringService(sources:set.monitoringSources,clock:{12})
        let who = SubscriptionIdentity(consumer:"codec-control",incarnation:1)!
        XCTAssertTrue(core.register(MonitoringDemand(identity:who,source:.gpuFast,metrics:[metric],details:[.gpu],requestedInterval:2)!))
        core.drain()
        XCTAssertEqual(cleaned.wait(timeout:.now()+2),.success)
        let delivery = core.takeLatestDelivery(for:who)?.first
        XCTAssertEqual(delivery?.samples,result.samples); XCTAssertEqual(delivery?.details,result.details)
    }
}

/// Issue42 prospective CPU lifecycle checks; no native acquisition.
final class ModuleSourceAdapterCPUContinuityTests: XCTestCase {
    private let cpu = SubscriptionIdentity(consumer:"cpu-continuity",incarnation:1)!
    private let processes = SubscriptionIdentity(consumer:"process-continuity",incarnation:1)!
    private func cpuDemand() -> MonitoringDemand {
        MonitoringDemand(identity:cpu,source:.cpuFast,metrics:[MetricCatalog.standard.resolve("cpu.usage")!],details:[],requestedInterval:2)!
    }
    private func fixture() -> (ModuleSourceSet, MonitoringService) {
        let set = ModuleSourceSet(clock:{22},wallClock:{Date(timeIntervalSince1970:0)},acquire:{q,baseline,t,w,_ in
            let previous: [UInt32]?
            if case .nativeCPU(let ticks,_,_,_,_) = baseline { previous = ticks } else { previous = nil }
            let next: [UInt32] = previous.map { $0.map { $0 + 20 } } ?? [10,0,10,0]
            let state: SampleState
            if let previous {
                let delta = zip(next,previous).map { Double($0.0 - $0.1) }
                state = .available(FiniteNumber(100 * (delta[0] + delta[1] + delta[3]) / delta.reduce(0,+))!)
            } else { state = .measuring }
            let samples = q.metrics.map { MetricSample(id:$0,unit:.percent,state:state,capturedAt:t,displayTime:w)! }
            let details = q.details.map { DetailSample(kind:$0,state:.measuring,capturedAt:t,displayTime:w,completeness:.complete)! }
            return .init(outcome:.result(MonitoringResult(samples:samples,details:details)!),proposedState:.nativeCPU(ticks:next,capturedAt:t,topology:[],topologyVerified:false,cachedCPUCount:1))
        })
        // Existing synchronous facade fences terminal acceptance, state commit AND worker
        // release. afterAcceptedBeforeRelease alone cannot establish the retained state.
        XCTAssertEqual(fencedRead(set, .cpuFast)?.samples.first?.state,.measuring,
                       "setup: first real family acquisition measures before committing ticks")
        let core = MonitoringService(sources:set.monitoringSources,clock:{22},invalidateBaseline:{set.invalidate(source:$0)})
        XCTAssertTrue(core.register(cpuDemand()))
        return (set,core)
    }
    private func delivery(_ core: MonitoringService) -> MonitoringDelivery? {
        core.drain()
        // Only observe Core's accepted delivery; no next acquisition races worker release.
        let deadline = Date().addingTimeInterval(2)
        var result: MonitoringDelivery?
        repeat {
            result = core.takeLatestDelivery(for:cpu)?.first
            if result != nil { break }
            Thread.sleep(forTimeInterval:0.001)
        } while Date() < deadline
        XCTAssertNotNil(result,"setup: real CPU terminal must be accepted")
        XCTAssertEqual(core.diagnostics(.cpuFast).pending,0)
        return result
    }
    func testAcceptedSyntheticCPUTicksProduceNextPercentageWithoutInvalidation() {
        let (set,core) = fixture()
        withExtendedLifetime(set) {
            XCTAssertEqual(delivery(core)?.samples.first?.state,.available(FiniteNumber(75)!))
        }
    }
    func testFinalProcessCancellationPreservesStillDemandedCPUTickBaseline() {
        let (set,core) = fixture()
        withExtendedLifetime(set) {
            XCTAssertTrue(core.register(MonitoringDemand(identity:processes,source:.processDetail,metrics:[],details:[.processes],requestedInterval:5)!))
            core.cancel(processes,source:.processDetail)
            XCTAssertEqual(core.diagnostics(.processDetail).requests,0)
            XCTAssertEqual(core.diagnostics(.cpuFast).requests,1,"setup: CPU demand survives page departure")
            XCTAssertNil(core.takeLatestDelivery(for:processes),"cancelled process audience has no delivery")
            XCTAssertEqual(delivery(core)?.samples.first?.state,.available(FiniteNumber(75)!),
                           "final process cancellation must preserve accepted CPU ticks")
        }
    }
    func testRealCPURefreshWakeAndFinalCancellationStillResetTickBaseline() {
        // Independent fixtures avoid using a terminal receipt as a commit/release fence.
        for control in ["refresh","wake","final-cancel"] {
            let (set,core) = fixture()
            withExtendedLifetime(set) {
                switch control {
                case "refresh": core.refresh(.cpuFast)
                case "wake": core.wake(epoch:1)
                default: core.cancel(cpu,source:.cpuFast); XCTAssertTrue(core.register(cpuDemand()))
                }
                XCTAssertEqual(delivery(core)?.samples.first?.state,.measuring,"real CPU \(control) must reset ticks")
            }
        }
    }
}

/// Issue42 deterministic late terminals through the real bridge, worker and Core.
final class ModuleSourceAdapterCPUInFlightCancellationTests: XCTestCase {
    private final class Observer: DetailedMonitoringSource {
        let base: DetailedMonitoringSource
        let observe: (SourceID, Bool) -> Void
        init(_ base: DetailedMonitoringSource, _ observe: @escaping (SourceID, Bool) -> Void) { self.base = base; self.observe = observe }
        var source: SourceID { base.source }
        var family: String { base.family }
        var supportedMetrics: Set<MetricID> { base.supportedMetrics }
        var supportedDetails: Set<DetailKind> { base.supportedDetails }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? { base.start(invocation, terminal: terminal) }
        func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
            base.startResult(request) { result in
                let accepted = terminal(result)
                self.observe(self.source, accepted)
                return accepted
            }
        }
    }
    private func lateTerminal(failure: Bool, cpuFailure: Bool = false) {
        let acquired = DispatchSemaphore(value: 0), candidateGate = DispatchSemaphore(value: 0)
        let terminal = DispatchSemaphore(value: 0), terminalGate = DispatchSemaphore(value: 0)
        let cpuTerminal = DispatchSemaphore(value: 0)
        let cpu = SubscriptionIdentity(consumer: "inflight-cpu", incarnation: 1)!
        let process = SubscriptionIdentity(consumer: "inflight-process", incarnation: 1)!
        let metric = MetricCatalog.standard.resolve("cpu.usage")!
        let wall = Date(timeIntervalSince1970: 0)
        let set = ModuleSourceSet(clock: { 22 }, wallClock: { wall }, acquire: { q, baseline, t, w, cancelled in
            if q.source == .processDetail {
                // Hold AFTER the native boundary's last cancellation check.
                XCTAssertFalse(cancelled(), "setup: process enters before cancellation")
                acquired.signal()
                XCTAssertEqual(candidateGate.wait(timeout: .now() + 3), .success, "setup: candidate gate")
                if failure { return .init(outcome: .failed(.readFailed)) }
                let d = DetailSample(kind: .processes, state: .available(.processes(ProcessDetail(records: [])!)), capturedAt: t, displayTime: w, completeness: .complete)!
                return .init(outcome: .result(MonitoringResult(samples: [], details: [d])!))
            }
            // Legacy seed/probe requests details; the actual Core CPU demand does not.
            if cpuFailure && q.details.isEmpty { return .init(outcome: .failed(.readFailed)) }
            let state: SampleState
            if case .nativeCPU = baseline { state = .available(FiniteNumber(75)!) } else { state = .measuring }
            let s = q.metrics.map { MetricSample(id: $0, unit: .percent, state: state, capturedAt: t, displayTime: w)! }
            let d = q.details.map { DetailSample(kind: $0, state: .measuring, capturedAt: t, displayTime: w, completeness: .complete)! }
            return .init(outcome: .result(MonitoringResult(samples: s, details: d)!), proposedState: .nativeCPU(ticks: [10,0,10,0], capturedAt: t, topology: [], topologyVerified: false, cachedCPUCount: 1))
        })
        // Existing facade fences seed acceptance, state commit AND physical release.
        XCTAssertEqual(fencedRead(set, .cpuFast)?.samples.first?.state, .measuring)
        let sources = set.monitoringSources.map { entry in
            Observer(entry) { source, accepted in
                if source == .processDetail {
                    XCTAssertFalse(accepted, "real Core must reject cancelled terminal")
                    terminal.signal()
                    XCTAssertEqual(terminalGate.wait(timeout: .now() + 3), .success, "setup: terminal gate")
                } else if source == .cpuFast {
                    XCTAssertTrue(accepted, "setup: surviving CPU terminal accepted")
                    cpuTerminal.signal()
                }
            }
        }
        let core = MonitoringService(sources: sources, clock: { 22 }, invalidateBaseline: { set.invalidate(source: $0) })
        defer { candidateGate.signal(); terminalGate.signal() }
        XCTAssertTrue(core.register(MonitoringDemand(identity: process, source: .processDetail, metrics: [], details: [.processes], requestedInterval: 5)!))
        core.drain()
        guard acquired.wait(timeout: .now() + 2) == .success else { XCTFail("setup: acquisition not reached"); return }
        XCTAssertTrue(core.register(MonitoringDemand(identity: cpu, source: .cpuFast, metrics: [metric], details: [], requestedInterval: 2)!))
        core.cancel(process, source: .processDetail)
        XCTAssertEqual(core.diagnostics(.cpuFast).requests, 1, "CPU demand survives cancellation")
        func leaseBusy(_ boundary: String) {
            let q = RichAcquisitionRequest(source: .cpuFast, acquisitionID: 999, generation: 999, metrics: [metric], details: [])!
            let receipt = set.sources.first { $0.source == .cpuFast }!.beginResult(q) { _ in false }
            if case .refused(.busy) = receipt {} else { XCTFail("physical lease released during \(boundary)") }
        }
        leaseBusy("held acquisition")
        candidateGate.signal()
        guard terminal.wait(timeout: .now() + 2) == .success else { XCTFail("setup: real Core terminal not reached"); return }
        leaseBusy("terminal callback before return")
        XCTAssertNil(core.takeLatestDelivery(for: process), "cancelled terminal cannot publish")
        terminalGate.signal()
        // Drive the existing scheduler retry seam until an actual CPU terminal is
        // witnessed. Deadline is a missing-start guard, never a scheduling delay.
        let deadline = Date().addingTimeInterval(2)
        var completed = false
        repeat {
            core.drain()
            if cpuTerminal.wait(timeout: .now()) == .success { completed = true; break }
        } while Date() < deadline
        guard completed else { XCTFail("setup: surviving CPU terminal not reached"); return }
        XCTAssertEqual(core.takeLatestDelivery(for: cpu)?.first?.samples.first?.state,
                       cpuFailure ? .unavailable(.failed) : .available(FiniteNumber(75)!),
                       "cancelled process terminal must preserve accepted CPU ticks")
        if cpuFailure {
            // A fresh synchronous reader retries actual busy receipts, then fences
            // commit/release. It neither forces nor invalidates the CPU baseline.
            let deadline = Date().addingTimeInterval(2)
            var frame: MonitoringDelivery?
            repeat { frame = fencedRead(set, .cpuFast) } while frame == nil && Date() < deadline
            XCTAssertEqual(frame?.samples.first?.state, .measuring, "current CPU failure still clears ticks")
        }
    }
    func testLateProcessFailureAfterCancellationPreservesCPUAndRetainsPhysicalLease() { lateTerminal(failure: true) }
    func testLateProcessSuccessAfterCancellationPreservesCPUAndRetainsPhysicalLease() { lateTerminal(failure: false) }
    func testGenuineCurrentCPUFailureStillResetsAcceptedTicks() { lateTerminal(failure: false, cpuFailure: true) }
}

private let fencedReadIDs = NSLock()
private var nextFencedReadID: UInt64 = 10_000
/// One synchronous read of `source`: waits for its terminal, the state commit and
/// the worker release. Nil when the source refuses to start (e.g. busy) or fails.
func fencedRead(_ set: ModuleSourceSet, _ source: SourceID) -> MonitoringDelivery? {
    fencedReadIDs.lock(); let id = nextFencedReadID; nextFencedReadID += 1; fencedReadIDs.unlock()
    guard let entry = set.sources.first(where: { $0.source == source }),
          let request = RichAcquisitionRequest(source: source, acquisitionID: id, generation: 0,
                                               metrics: entry.supportedMetrics, details: entry.supportedDetails) else { return nil }
    let done = DispatchSemaphore(value: 0)
    var frame: MonitoringDelivery?
    let receipt = entry.beginResult(request) { outcome in
        defer { done.signal() }
        guard case .result(let result) = outcome else { return false }
        frame = MonitoringDelivery(source: source, acquisitionID: id, generation: 0, samples: result.samples, details: result.details)
        return frame != nil
    }
    guard case .started = receipt else { return nil }
    done.wait()
    set.waitUntilReleased(source)
    return frame
}

extension ModuleSourceAdapterCodecTests {
    /// 1.2 network popover (Issue #359): the router address is a bounded label and travels in the batch.
    func testTheRouterAddressIsValidatedAndEncoded() throws {
        XCTAssertNil(NetworkInterfaceDetail(bsdName:"en0",displayName:nil,ipv4:nil,router:String(repeating:"x",count:257)), "The router is a bounded label")
        XCTAssertNotNil(NetworkInterfaceDetail(bsdName:"en0",displayName:nil,ipv4:nil,router:String(repeating:"x",count:256)))
        let detail = NetworkInterfaceDetail(bsdName:"en0",displayName:"Wi-Fi",ipv4:"192.0.2.1",router:"192.0.2.254")!
        let sample = DetailSample(kind:.networkInterface,state:.available(.networkInterface(detail)),capturedAt:12,displayTime:wall,completeness:.complete)!
        let expected = Data(#"{"details":[{"capturedAt":12,"completeness":"complete","displayTime":0,"kind":"networkInterface","payload":{"bsdName":"en0","displayName":"Wi-Fi","ipv4":"192.0.2.1","router":"192.0.2.254"},"state":"available"}],"samples":[]}"#.utf8)
        XCTAssertEqual(MonitoringBatchCodec.encode(samples:[],details:[sample]),expected)
        let none = DetailSample(kind:.networkInterface,state:.available(.networkInterface(NetworkInterfaceDetail(bsdName:"en0",displayName:nil,ipv4:nil)!)),
                                capturedAt:12,displayTime:wall,completeness:.complete)!
        let encoded = MonitoringBatchCodec.encode(samples:[],details:[none]).flatMap { String(data:$0,encoding:.utf8) } ?? ""
        XCTAssertTrue(encoded.contains(#""router":null"#), "No router is an explicit null")
    }
}

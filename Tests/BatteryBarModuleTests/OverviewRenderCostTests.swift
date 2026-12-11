import AppKit
import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #388: the Overview page's presentation cost with the window open.
/// Synthetic sources, histories, clocks and delivery queues only; the view is
/// laid out offscreen and never shown in a window.
///
/// Passive inspection counts read here:
/// - `OverviewController.renderPassCount`: one per render pass.
/// - `SparklineView.modelPublishCount`: one per chart model actually drawn by the sparkline's layers.
/// - `OverviewView.arrangeCount`: one per page layout pass (`arrange()`).
/// - `OverviewFormat.dateFormatterCreations`: `DateFormatter`s created by the page's time strings.
final class OverviewRenderCostTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 1234)
    /// A fixed zone that differs from GMT, so a frozen or wrong zone shows.
    private let zone = TimeZone(secondsFromGMT: 3 * 3600)!

    // MARK: - Fixture

    private final class Fixture {
        var now: Double = 10
        var queued: [() -> Void] = []
        let sources = SourceID.allCases.map(FakeSource.init)
        let history = HistoryBuffer()
        lazy var service = MonitoringService(sources: sources, clock: { self.now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in { } },
                                                 clock: { self.now }, history: history)
        func controller(timeZone: TimeZone, breakdown: DiskBreakdown? = nil) -> OverviewController {
            let c = OverviewController(runtime: runtime, clock: { self.now }, deliverOnMain: { self.queued.append($0) },
                                       diskBreakdown: { breakdown }, timeZone: timeZone)
            c.view.frame = NSRect(origin: .zero, size: OverviewView.referenceSize)
            return c
        }
        /// Runs everything the injected main queue holds, including work it queues again.
        func drain() {
            for _ in 0..<6 where !queued.isEmpty { let work = queued; queued.removeAll(); work.forEach { $0() } }
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }

        /// The window's own main queue (`MainWindowController.live`): it runs the callback at once
        /// on the main thread, so nothing waits for a later run-loop turn.
        static let productionDeliverOnMain: (@escaping () -> Void) -> Void = { callback in
            if Thread.isMainThread { callback() } else { DispatchQueue.main.async(execute: callback) }
        }
        func productionController(timeZone: TimeZone, breakdown: DiskBreakdown? = nil) -> OverviewController {
            let c = OverviewController(runtime: runtime, clock: { self.now }, deliverOnMain: Self.productionDeliverOnMain,
                                       diskBreakdown: { breakdown }, timeZone: timeZone)
            c.view.frame = NSRect(origin: .zero, size: OverviewView.referenceSize)
            return c
        }
        /// Attaches as the window shell does: its page delivery hops through the same main queue.
        func attachInProduction(_ c: OverviewController) {
            let view = c.view
            c.attach(deliver: { mutation in Self.productionDeliverOnMain { mutation(view) } })
        }
        /// Completes the newest read the runtime started for each source.
        func complete(_ results: [(SourceID, MonitoringDelivery)], file: StaticString = #filePath, line: UInt = #line) {
            for (id, frame) in results {
                XCTAssertEqual(source(id).terminals.last?(MonitoringResult(samples: frame.samples, details: frame.details)!),
                               true, "Synthetic \(id) result accepted", file: file, line: line)
            }
        }
    }

    private func sample(_ name: String, _ value: Double, unit: MetricUnit = .percent, at: Double,
                        stale: Bool = false) -> MetricSample {
        let number = FiniteNumber(value)!
        return MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: unit,
                            state: stale ? .stale(number) : .available(number), capturedAt: at, displayTime: wall)!
    }
    private func detail(_ kind: DetailKind, _ payload: ModuleDetail, at: Double) -> DetailSample {
        DetailSample(kind: kind, state: .available(payload), capturedAt: at, displayTime: wall, completeness: .complete)!
    }
    private func delivery(_ source: SourceID, _ samples: [MetricSample], _ details: [DetailSample] = [],
                          id: UInt64) -> MonitoringDelivery {
        MonitoringDelivery(source: source, acquisitionID: id, generation: 0, samples: samples, details: details)!
    }

    private func cpuFrame(_ value: Double, at: Double, id: UInt64) -> MonitoringDelivery {
        let payload = CPUDetail(userPercent: FiniteNumber(value)!, systemPercent: FiniteNumber(0)!, idlePercent: FiniteNumber(100 - value)!,
                                loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!
        return delivery(.cpuFast, [sample("cpu.usage", value, at: at)], [detail(.cpu, .cpu(payload), at: at)], id: id)
    }
    private func processFrame(at: Double, id: UInt64) -> MonitoringDelivery {
        let payload = ProcessDetail(records: [ProcessRecord(rawExecutableName: "Synthetic Worker", cpuPercent: FiniteNumber(10)!, rssBytes: 300 << 20)!,
                                              ProcessRecord(rawExecutableName: "Synthetic Helper", cpuPercent: FiniteNumber(4)!, rssBytes: 100 << 20)!])!
        return delivery(.processDetail, [], [detail(.processes, .processes(payload), at: at)], id: id)
    }
    private func gpuFrame(at: Double, id: UInt64) -> MonitoringDelivery {
        delivery(.gpuFast, [sample("gpu.usage", 12, at: at)], id: id)
    }
    private func memoryFrame(at: Double, id: UInt64) -> MonitoringDelivery {
        let payload = MemoryDetail(total: 8 << 30, app: 2 << 30, wired: 1 << 30, compressed: 1 << 30, cached: 0, used: 4 << 30,
            swap: MemorySwap(used: 1 << 30, total: 8 << 30), pressureLevel: 1, freePercent: FiniteNumber(50))!
        return delivery(.memoryFast, [sample("memory.used", Double(4 << 30), unit: .bytes, at: at),
                                      sample("memory.total", Double(8 << 30), unit: .bytes, at: at),
                                      sample("memory.pressure", 50, at: at)],
                        [detail(.memory, .memory(payload), at: at)], id: id)
    }
    private func networkFrame(at: Double, id: UInt64) -> MonitoringDelivery {
        let payload = NetworkTrafficDetail(downRate: FiniteNumber(1250), upRate: FiniteNumber(125000),
                                           totalIn: 1_000_000, totalOut: 2_000_000, coverage: .complete)!
        return delivery(.networkFast, [sample("network.download-rate", 1250, unit: .bytesPerSecond, at: at),
                                       sample("network.upload-rate", 125000, unit: .bytesPerSecond, at: at)],
                        [detail(.networkTraffic, .networkTraffic(payload), at: at)], id: id)
    }
    /// The temperature is stale, so its caption, help and accessibility carry a time string.
    private func sensorsFrame(at: Double, id: UInt64, staleTemperature: Bool = true) -> MonitoringDelivery {
        let payload = SensorsDetail(hidCapability: .available, cpuMaximum: FiniteNumber(65), cpuAverage: FiniteNumber(60),
                                    ssd: FiniteNumber(40), battery: FiniteNumber(30), fans: [])!
        return delivery(.sensors, [sample("sensors.temperature", 65, unit: .celsius, at: at, stale: staleTemperature),
                                   sample("sensors.fan-speed", 1200, unit: .count, at: at)],
                        [detail(.sensors, .sensors(payload), at: at)], id: id)
    }
    private func diskFrame(at: Double, id: UInt64, free: UInt64 = 80_000_000_000) -> MonitoringDelivery {
        let total: UInt64 = 500_000_000_000
        return delivery(.diskCapacity, [], [detail(.diskCapacity,
            .diskCapacity(DiskCapacityDetail(used: total - free, total: total, free: free)!), at: at)], id: id)
    }
    private func batteryFrame(_ percent: Double = 50, at: Double, id: UInt64) -> MonitoringDelivery {
        delivery(.batteryCharge, [sample("battery.charge", percent, at: at)],
                 [detail(.batteryCharge, .batteryCharge(BatteryChargeDetail(presence: .present,
                    chargePercent: FiniteNumber(percent), charging: nil)!), at: at)], id: id)
    }
    private var breakdown: DiskBreakdown {
        DiskBreakdown(scope: "Home", date: Date(timeIntervalSince1970: 1_760_000_000),
                      items: [.init(name: "Library", bytes: 120_000_000_000), .init(name: "Documents", bytes: 60_000_000_000)],
                      categories: [.init(kind: .appData, bytes: 120_000_000_000), .init(kind: .documents, bytes: 60_000_000_000)])
    }

    /// One batch: every category's frame delivered before the injected main queue runs.
    private func deliverAll(_ c: OverviewController, at: Double, id: UInt64, cpu: Double = 42) {
        c.receive(category: .network, frames: [networkFrame(at: at, id: id)])
        c.receive(category: .cpu, frames: [cpuFrame(cpu, at: at, id: id), processFrame(at: at, id: id)])
        c.receive(category: .gpu, frames: [gpuFrame(at: at, id: id)])
        c.receive(category: .ram, frames: [memoryFrame(at: at, id: id)])
        c.receive(category: .disk, frames: [diskFrame(at: at, id: id)])
        c.receive(category: .sensors, frames: [sensorsFrame(at: at, id: id)])
        c.receive(category: .battery, frames: [batteryFrame(at: at, id: id)])
    }

    /// Graph history written as the runtime would, at `f.now`.
    private func seedHistory(_ f: Fixture, at: Double, cpu: Double? = nil, only: Set<String>? = nil) {
        let values: [(String, Double, MetricUnit)] = [
            ("cpu.usage", cpu ?? 20 + at, .percent), ("memory.used", Double(3 << 30) + at * 1000, .bytes),
            ("memory.total", Double(8 << 30), .bytes), ("sensors.temperature", 50 + at, .celsius),
            ("network.download-rate", 1000 + at, .bytesPerSecond), ("network.upload-rate", 500 + at, .bytesPerSecond)]
        for (name, value, unit) in values where only?.contains(name) ?? true {
            XCTAssertEqual(f.history.append(sample(name, value, unit: unit, at: at), now: f.now, effectiveInterval: 2), .accepted,
                           "history fixture \(name) at \(at)")
        }
    }

    private static let graphNames = ["cpu", "memory", "download", "upload"]
    private func graph(_ c: OverviewController, _ name: String) -> SparklineView {
        ovAll(c.view).compactMap { $0 as? SparklineView }.first { $0.accessibilityIdentifier() == "overview.sparkline.\(name)" }!
    }
    private func publishCounts(_ c: OverviewController) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: Self.graphNames.map { ($0, graph(c, $0).modelPublishCount) })
    }

    /// A page that is attached, laid out, and showing every category at time 10 with ten seconds of graph history.
    private func showingEverything(_ f: Fixture, timeZone: TimeZone? = nil) -> OverviewController {
        let c = f.controller(timeZone: timeZone ?? zone, breakdown: breakdown)
        for t in 1...10 { f.now = Double(t); seedHistory(f, at: Double(t)) }
        c.attach(); f.drain()
        deliverAll(c, at: 10, id: 1); f.drain()
        c.view.layoutSubtreeIfNeeded()
        return c
    }

    // MARK: - 1. Coalesced render

    func testSeveralCategoriesInOneBatchRenderOnceAndShowEveryNewestFrame() {
        let f = Fixture(), c = f.controller(timeZone: zone, breakdown: breakdown)
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(); f.drain()
        let renders = c.renderPassCount
        deliverAll(c, at: 10, id: 1)
        XCTAssertEqual(c.renderPassCount, renders, "Nothing renders before the main queue runs")
        f.drain()
        XCTAssertEqual(c.renderPassCount - renders, 1, "Seven category frames in one batch render once")
        XCTAssertEqual(c.display.cpu, .value(42, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.gpu, .value(12, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.memory, .value(50, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.download, .value(1250, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.temperature, .value(65, displayTime: wall, isStale: true))
        XCTAssertEqual(c.display.batteryCharge, .value(50, displayTime: wall, isStale: false))
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "42%")
        XCTAssertEqual(ovText(c.view, "overview.download"), "1.3 KB/s")
        XCTAssertEqual(ovText(c.view, "overview.battery.percent"), "50%")
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker", "Synthetic Helper"])

        // A later batch renders once more and shows its newest values.
        f.now = 11
        c.receive(category: .cpu, frames: [cpuFrame(55, at: 11, id: 2), processFrame(at: 11, id: 2)])
        c.receive(category: .battery, frames: [batteryFrame(60, at: 11, id: 2)])
        f.drain()
        XCTAssertEqual(c.renderPassCount - renders, 2, "The second batch renders once")
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "55%")
        XCTAssertEqual(ovText(c.view, "overview.battery.percent"), "60%")
    }

    func testTwoFramesOfOneCategoryInOneBatchShowTheNewestInOrder() {
        let f = Fixture(), c = f.controller(timeZone: zone)
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(); f.drain()
        let renders = c.renderPassCount
        f.now = 12
        c.receive(category: .cpu, frames: [cpuFrame(30, at: 11, id: 1)])
        c.receive(category: .network, frames: [networkFrame(at: 11, id: 1)])
        c.receive(category: .cpu, frames: [cpuFrame(42, at: 12, id: 2)])
        f.drain()
        XCTAssertEqual(c.renderPassCount - renders, 1, "One batch, one render")
        XCTAssertEqual(c.display.cpu, .value(42, displayTime: wall, isStale: false), "The newer CPU frame wins")
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "42%")
        XCTAssertEqual(c.display.download, .value(1250, displayTime: wall, isStale: false), "No frame of the batch is lost")
    }

    func testAttachingIsOneBatchAndOldGenerationDeliveriesAreDropped() {
        let f = Fixture(), c = f.controller(timeZone: zone)
        defer { c.detach(); f.runtime.shutdown() }
        let before = c.renderPassCount
        c.attach(); f.drain()
        XCTAssertEqual(c.renderPassCount - before, 1, "Attach subscribes seven categories and pulls once: one batch, one render")
        c.receive(category: .cpu, frames: [cpuFrame(70, at: 10, id: 1)])
        c.detach()
        c.attach()
        f.drain()
        XCTAssertEqual(c.display.cpu, .unavailable(.missingSource), "A delivery queued before detach is dropped after re-attach")
        XCTAssertNotEqual(ovText(c.view, "overview.value.cpu"), "70%")
        let renders = c.renderPassCount
        c.receive(category: .cpu, frames: [cpuFrame(30, at: 10, id: 2)])
        c.detach()
        f.drain()
        XCTAssertEqual(c.renderPassCount, renders, "Nothing renders after detach")
    }

    func testOneRuntimePulseIsOneBatch() {
        let f = Fixture(), c = f.controller(timeZone: zone)
        defer { c.detach(); f.runtime.shutdown() }
        c.attach(); f.drain()
        f.runtime.pulse(); f.drain()
        let results: [(SourceID, MonitoringDelivery)] = [
            (.cpuFast, cpuFrame(42, at: 10, id: 1)), (.memoryFast, memoryFrame(at: 10, id: 1)),
            (.networkFast, networkFrame(at: 10, id: 1)), (.sensors, sensorsFrame(at: 10, id: 1, staleTemperature: false)),
            (.batteryCharge, batteryFrame(at: 10, id: 1))]
        for (source, frame) in results {
            XCTAssertEqual(f.source(source).terminals.last?(MonitoringResult(samples: frame.samples, details: frame.details)!),
                           true, "Synthetic \(source) result accepted")
        }
        let renders = c.renderPassCount
        f.runtime.pulse(); f.drain()
        XCTAssertEqual(c.renderPassCount - renders, 1, "The runtime's one pulse delivers five categories: one render")
        XCTAssertEqual(c.display.cpu, .value(42, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.memory, .value(50, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.download, .value(1250, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.temperature, .value(65, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.batteryCharge, .value(50, displayTime: wall, isStale: false))
    }

    // MARK: - 1b. Coalesced render with the production main queue
    //
    // In the app, the window's `deliverOnMain` runs its callback at once on the main thread, and the
    // runtime's pulse calls each subscriber in turn on the main thread. The batch must therefore end
    // where the runtime's delivery ends, not where a deferring test queue happens to run.

    /// Attaching renders exactly once, synchronously inside the shell's attach hook (the shell publishes
    /// the attachment before entering the hook so that this first render is valid), and that one render
    /// already shows the newest frame another consumer holds.
    func testProductionQueueAttachingRendersOnceWithTheNewestFrames() {
        let f = Fixture(), c = f.productionController(timeZone: zone, breakdown: breakdown)
        defer { c.detach(); f.runtime.shutdown() }
        // A menu consumer already holds a CPU reading.
        let menu = f.runtime.subscribe(category: .cpu) { _ in }
        XCTAssertNotNil(menu)
        f.runtime.pulse()
        f.complete([(.cpuFast, cpuFrame(42, at: 10, id: 1))])
        f.runtime.pulse()
        let before = c.renderPassCount
        f.attachInProduction(c)
        XCTAssertEqual(c.renderPassCount - before, 1,
                       "Attach subscribes seven categories, requests a return refresh and pulls: one synchronous render")
        XCTAssertEqual(c.display.cpu, .value(42, displayTime: wall, isStale: false), "The single attach render shows the held reading")
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "42%")
        XCTAssertTrue(f.queued.isEmpty, "Nothing waits on a deferred queue")
    }

    func testProductionQueueOneRuntimePulseRendersOnce() {
        let f = Fixture(), c = f.productionController(timeZone: zone, breakdown: breakdown)
        defer { c.detach(); f.runtime.shutdown() }
        // Another consumer (a menu item) is served by the same pulse; it must not split the Overview's batch.
        var menuDeliveries = 0
        let menu = f.runtime.subscribe(category: .ram) { _ in menuDeliveries += 1 }
        XCTAssertNotNil(menu)
        f.attachInProduction(c)
        f.runtime.pulse()
        f.complete([(.cpuFast, cpuFrame(42, at: 10, id: 1)), (.memoryFast, memoryFrame(at: 10, id: 1)),
                    (.networkFast, networkFrame(at: 10, id: 1)), (.sensors, sensorsFrame(at: 10, id: 1, staleTemperature: false)),
                    (.batteryCharge, batteryFrame(at: 10, id: 1))])
        let renders = c.renderPassCount, menuBefore = menuDeliveries
        c.view.layoutSubtreeIfNeeded()
        let publishes = publishCounts(c), arranges = c.view.arrangeCount
        f.runtime.pulse()
        XCTAssertEqual(c.renderPassCount - renders, 1, "One pulse completes five categories: exactly one Overview render")
        XCTAssertGreaterThan(menuDeliveries, menuBefore, "The other consumer is still served by the same pulse")
        XCTAssertEqual(c.display.cpu, .value(42, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.memory, .value(50, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.download, .value(1250, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.temperature, .value(65, displayTime: wall, isStale: false))
        XCTAssertEqual(c.display.batteryCharge, .value(50, displayTime: wall, isStale: false))
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "42%")
        XCTAssertEqual(ovText(c.view, "overview.battery.percent"), "50%")
        let after = publishCounts(c)
        for name in Self.graphNames {
            XCTAssertEqual(after[name]! - publishes[name]!, 1, "\(name) has one new observation and publishes once")
        }
        c.view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(c.view.arrangeCount - arranges, 1, "One render, at most one layout pass")

        // The next pulse, ten seconds later, again renders once, with no new formatter, and shows the newest values.
        f.now = 20
        XCTAssertTrue(startReads(f, [.cpuFast, .memoryFast, .networkFast, .sensors]), "New reads started at 20")
        f.complete([(.cpuFast, cpuFrame(55, at: 20, id: 2)), (.memoryFast, memoryFrame(at: 20, id: 2)),
                    (.networkFast, networkFrame(at: 20, id: 2)), (.sensors, sensorsFrame(at: 20, id: 2))])
        let renders2 = c.renderPassCount, arranges2 = c.view.arrangeCount
        let created = OverviewFormat.dateFormatterCreations
        f.runtime.pulse()
        c.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(c.renderPassCount - renders2, 1, "The second pulse renders once")
        XCTAssertLessThanOrEqual(c.view.arrangeCount - arranges2, 1)
        XCTAssertEqual(OverviewFormat.dateFormatterCreations - created, 0, "No formatter is created by the second pulse")
        XCTAssertEqual(c.display.cpu, .value(55, displayTime: wall, isStale: false), "The newest CPU frame is shown")
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "55%")
        XCTAssertEqual(temperatureHelp(c.view), "Stale, as of 3:20 AM")
        XCTAssertEqual(graph(c, "cpu").chartModel.series.last?.points.last, SparklinePoint(at: 20, value: 55))
        XCTAssertTrue(f.queued.isEmpty, "Nothing waits on a deferred queue")

        // After detach, a pulse with new results renders nothing.
        c.detach()
        f.now = 30
        f.runtime.pulse()
        f.complete([(.memoryFast, memoryFrame(at: 30, id: 3))])
        let detached = c.renderPassCount, menuDetached = menuDeliveries
        f.runtime.pulse()
        XCTAssertGreaterThan(menuDeliveries, menuDetached, "The pulse did deliver")
        XCTAssertEqual(c.renderPassCount, detached, "A detached page never renders")
    }

    /// Pulses at `f.now` until each of `wanted` has started a new read. The top-process read shares the
    /// CPU family's slot and the connection read the Network family's (Issue #439), so one in flight is
    /// finished first; its frame is harvested before the measured pulse.
    private func startReads(_ f: Fixture, _ wanted: [SourceID]) -> Bool {
        let starts = Dictionary(uniqueKeysWithValues: wanted.map { ($0, f.source($0).terminals.count) })
        func started() -> Bool { wanted.allSatisfy { f.source($0).terminals.count > starts[$0]! } }
        let process = processFrame(at: f.now, id: 0)
        let connection = DetailSample(kind: .networkInterface, state: .unavailable(.unsupported), capturedAt: f.now,
                                      displayTime: wall, completeness: .complete)!
        for _ in 0..<4 where !started() {
            _ = f.source(.processDetail).terminals.last?(MonitoringResult(samples: [], details: process.details)!)
            _ = f.source(.networkDetail).terminals.last?(MonitoringResult(samples: [], details: [connection])!)
            f.runtime.pulse()
        }
        return started()
    }

    /// Deliveries outside the runtime (tests, unit changes) are not held: they render at once.
    func testProductionQueueADeliveryOutsideTheRuntimeRendersAtOnce() {
        let f = Fixture(), c = f.productionController(timeZone: zone)
        defer { c.detach(); f.runtime.shutdown() }
        f.attachInProduction(c)
        let renders = c.renderPassCount
        c.receive(category: .cpu, frames: [cpuFrame(33, at: 10, id: 1)])
        XCTAssertEqual(c.renderPassCount - renders, 1, "Rendered before receive returns")
        XCTAssertEqual(ovText(c.view, "overview.value.cpu"), "33%")
    }

    // MARK: - 2. Charts publish only on new data

    func testOtherCategoriesDoNotRepublishTheCharts() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        let before = publishCounts(c)
        f.now = 11
        c.receive(category: .battery, frames: [batteryFrame(51, at: 11, id: 2)]); f.drain()
        XCTAssertEqual(ovText(c.view, "overview.battery.percent"), "51%", "The battery batch did render")
        XCTAssertEqual(publishCounts(c), before, "A battery-only batch republishes no chart")
        f.now = 12
        c.receive(category: .disk, frames: [diskFrame(at: 12, id: 2, free: 70_000_000_000)]); f.drain()
        XCTAssertEqual(publishCounts(c), before, "A disk-capacity-only batch republishes no chart")
    }

    func testANewCPUObservationRepublishesOnlyTheCPUChartAndItsDomainFollowsIt() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        let before = publishCounts(c)
        f.now = 13
        seedHistory(f, at: 13, cpu: 77, only: ["cpu.usage"])
        c.receive(category: .cpu, frames: [cpuFrame(77, at: 13, id: 2), processFrame(at: 13, id: 2)]); f.drain()
        let after = publishCounts(c)
        XCTAssertEqual(after["cpu"]! - before["cpu"]!, 1, "The CPU chart publishes its new point once")
        for name in ["memory", "download", "upload"] {
            XCTAssertEqual(after[name], before[name], "\(name) has no new observation and must not republish")
        }
        let cpu = graph(c, "cpu").chartModel
        XCTAssertEqual(cpu.series.last?.points.last, SparklinePoint(at: 13, value: 77), "The chart ends at the newest sample")
        XCTAssertEqual(cpu.xDomain.upperBound, 13, "The domain end follows the newest sample")
        XCTAssertEqual(cpu.xDomain.upperBound - cpu.xDomain.lowerBound, 60)
        XCTAssertEqual(cpu.series.flatMap(\.points).count, 11, "Ten old points and the new one")
        for name in ["memory", "download", "upload"] {
            let model = graph(c, name).chartModel
            XCTAssertEqual(model.series.flatMap(\.points).count, 10, "\(name) still shows its ten points")
            XCTAssertEqual(model.series.last?.points.last?.at, 10)
            XCTAssertGreaterThanOrEqual(model.xDomain.upperBound, 10, "\(name)'s newest point stays inside its domain")
        }
    }

    func testSwitchingTheWindowRepublishesEveryChart() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        let before = publishCounts(c)
        c.selectWindow(.fiveMinutes)
        let after = publishCounts(c)
        for name in Self.graphNames {
            XCTAssertGreaterThanOrEqual(after[name]! - before[name]!, 1, "\(name) republishes for the 5 min window")
            let model = graph(c, name).chartModel
            XCTAssertEqual(model.xDomain.upperBound - model.xDomain.lowerBound, 300, "\(name) shows five minutes")
            XCTAssertTrue(graph(c, name).accessibilityLabel()?.contains("last 5 minutes") == true)
        }
        let back = publishCounts(c)
        c.selectWindow(.oneMinute)
        for name in Self.graphNames {
            XCTAssertGreaterThanOrEqual(publishCounts(c)[name]! - back[name]!, 1, "\(name) republishes for the 1 min window")
            XCTAssertEqual(graph(c, name).chartModel.xDomain.upperBound - graph(c, name).chartModel.xDomain.lowerBound, 60)
        }
    }

    func testAGapStillSplitsTheChart() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        // Twenty seconds without CPU samples at a 2 s interval leaves a gap before the new point.
        f.now = 30
        seedHistory(f, at: 30, cpu: 33, only: ["cpu.usage"])
        c.receive(category: .cpu, frames: [cpuFrame(33, at: 30, id: 2)]); f.drain()
        let cpu = graph(c, "cpu")
        XCTAssertEqual(cpu.segments.count, 2, "The gap splits the line")
        XCTAssertEqual(cpu.segments.last, [SparklinePoint(at: 30, value: 33)])
        XCTAssertEqual(cpu.chartModel.series.count, 2)
        XCTAssertEqual(cpu.chartModel.xDomain.upperBound, 30)
    }

    /// A chart whose source went silent keeps sliding with the clock while other categories render,
    /// but at a bounded rate; a chart with fresh data is never republished by other categories.
    func testASilentChartStillDriftsWithTheClock() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        let cpu = graph(c, "cpu")
        let before = cpu.modelPublishCount
        let others: Set<String> = ["memory.used", "memory.total", "sensors.temperature",
                                   "network.download-rate", "network.upload-rate"]
        func otherCategories(at t: Double) {
            f.now = t
            seedHistory(f, at: t, only: others)
            let id = UInt64(t)
            c.receive(category: .network, frames: [networkFrame(at: t, id: id)])
            c.receive(category: .ram, frames: [memoryFrame(at: t, id: id)])
            c.receive(category: .sensors, frames: [sensorsFrame(at: t, id: id)])
            c.receive(category: .battery, frames: [batteryFrame(at: t, id: id)])
            f.drain()
        }
        // CPU silent from 10; the other categories arrive every second until 30.
        for t in 11...30 { otherCategories(at: Double(t)) }
        XCTAssertGreaterThanOrEqual(cpu.chartModel.xDomain.upperBound, 25, "The silent CPU chart still follows the clock")
        XCTAssertEqual(cpu.chartModel.xDomain.upperBound - cpu.chartModel.xDomain.lowerBound, 60)
        XCTAssertEqual(cpu.chartModel.series.flatMap(\.points).count, 10, "The silent chart keeps its ten points")
        let maximum = Int((Double(30 - 14) / 5).rounded(.up)) + 1
        XCTAssertLessThanOrEqual(cpu.modelPublishCount - before, maximum,
                                 "A silent chart drifts at most once every five seconds")
        XCTAssertEqual(graph(c, "memory").chartModel.xDomain.upperBound, 30, "Fresh charts end at their newest sample")
        XCTAssertEqual(graph(c, "download").chartModel.series.last?.points.last?.at, 30)

        // A fresh CPU point publishes; other categories then don't republish the fresh CPU chart.
        f.now = 31
        seedHistory(f, at: 31, cpu: 50, only: ["cpu.usage"])
        c.receive(category: .cpu, frames: [cpuFrame(50, at: 31, id: 31)]); f.drain()
        XCTAssertEqual(cpu.chartModel.xDomain.upperBound, 31)
        let fresh = cpu.modelPublishCount
        otherCategories(at: 32)
        XCTAssertEqual(cpu.modelPublishCount, fresh, "Other categories don't republish a fresh CPU chart")
    }

    // Issue #491 removed the Overview's temperature chart, and with it the 5 s sensors case of the
    // silent-chart rule; the rule's per-source interval stays pinned by the CPU case below.

    /// The silent threshold follows the runtime's real interval for each graph's source. With CPU read every
    /// 10 s, a CPU reading up to 20 s old is between its own samples, not silent; only after that does it drift.
    func testALongerConfiguredCPUIntervalIsNotSilentBetweenItsOwnSamples() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        var intervals = Dictionary(uniqueKeysWithValues: SourceID.allCases.map { ($0.rawValue, f.runtime.effectiveInterval($0)) })
        intervals[SourceID.cpuFast.rawValue] = 10
        XCTAssertTrue(f.runtime.configure(intervals: intervals))
        XCTAssertEqual(f.runtime.effectiveInterval(.cpuFast), 10)
        let cpu = graph(c, "cpu")
        let atTen = cpu.modelPublishCount
        func batteryBatch(at t: Double) {
            f.now = t
            c.receive(category: .battery, frames: [batteryFrame(at: t, id: UInt64(t))]); f.drain()
        }
        // Last CPU reading at 10; battery-only batches every second until 30 (age at most 20 s).
        for t in 11...30 {
            batteryBatch(at: Double(t))
            XCTAssertEqual(cpu.modelPublishCount, atTen,
                           "At \(t) the CPU reading is \(t - 10) s old at a 10 s interval, not silent: no republish")
        }
        for t in 31...36 { batteryBatch(at: Double(t)) }
        XCTAssertGreaterThanOrEqual(cpu.modelPublishCount - atTen, 1, "Older than 2 × 10 s, the CPU chart drifts")
        XCTAssertGreaterThan(cpu.chartModel.xDomain.upperBound, 30, "The drifted chart follows the clock")
        XCTAssertEqual(cpu.chartModel.series.flatMap(\.points).count, 10, "The drifted chart keeps its ten points")
    }

    // MARK: - 3. One layout pass per render

    func testOneLayoutPassPerRenderWithProcessesAndMemoryDetails() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        for step in 1...3 {
            let renders = c.renderPassCount, arranges = c.view.arrangeCount
            f.now = 10 + Double(step)
            let id = UInt64(step + 1)
            c.receive(category: .cpu, frames: [cpuFrame(40 + Double(step), at: f.now, id: id), processFrame(at: f.now, id: id)])
            c.receive(category: .ram, frames: [memoryFrame(at: f.now, id: id)])
            f.drain()
            c.view.layoutSubtreeIfNeeded()
            let rendered = c.renderPassCount - renders, arranged = c.view.arrangeCount - arranges
            XCTAssertGreaterThanOrEqual(rendered, 1, "step \(step) rendered")
            XCTAssertLessThanOrEqual(arranged, rendered,
                                     "step \(step): \(arranged) layout passes for \(rendered) renders that set CPU processes and memory details")
        }
        XCTAssertEqual(topCPUVisibleRows(c.view).map(\.name), ["Synthetic Worker", "Synthetic Helper"])
    }

    func testABatteryOnlyRenderLaysOutOnce() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        let renders = c.renderPassCount, arranges = c.view.arrangeCount
        f.now = 11
        c.receive(category: .battery, frames: [batteryFrame(52, at: 11, id: 2)]); f.drain()
        c.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(c.renderPassCount - renders, 1)
        XCTAssertLessThanOrEqual(c.view.arrangeCount - arranges, 1, "One render, at most one layout pass")
    }

    // MARK: - 4. Cached time formatters

    func testRendersCreateNoNewDateFormatters() {
        let f = Fixture(), c = showingEverything(f)
        defer { c.detach(); f.runtime.shutdown() }
        // Warm-up: one more full batch.
        f.now = 11; deliverAll(c, at: 11, id: 2); f.drain(); c.view.layoutSubtreeIfNeeded()
        let created = OverviewFormat.dateFormatterCreations
        for step in 0..<10 {
            f.now = 12 + Double(step)
            deliverAll(c, at: f.now, id: UInt64(step + 3), cpu: 30 + Double(step)); f.drain()
            c.view.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(OverviewFormat.dateFormatterCreations - created, 0, "Ten renders with stale times and a scan note create no formatter")
        XCTAssertEqual(temperatureHelp(c.view), "Stale, as of 3:20 AM", "Same time text, injected zone")
    }

    func testTimeStringsAreUnchangedForEachInjectedZone() {
        let date = Date(timeIntervalSince1970: 1234)
        let scan = OverviewDiskSource(scope: "Home", date: Date(timeIntervalSince1970: 1_760_000_000))
        let auto = OverviewDiskSource(scope: "Home", date: Date(timeIntervalSince1970: 1_760_000_000), automatic: true)
        let plus3 = OverviewFormat(timeZone: zone), gmt = OverviewFormat(timeZone: TimeZone(secondsFromGMT: 0)!)
        let minus5 = OverviewFormat(timeZone: TimeZone(secondsFromGMT: -5 * 3600)!)
        // Interleaved, twice: a cache must never hand one zone's formatter to another.
        for _ in 0..<2 {
            XCTAssertEqual(plus3.timeString(date), "3:20 AM")
            XCTAssertEqual(gmt.timeString(date), "12:20 AM")
            XCTAssertEqual(minus5.timeString(date), "7:20 PM")
            XCTAssertEqual(plus3.staleCaption(date), "Stale · 3:20 AM")
            XCTAssertEqual(gmt.help(date: date, stale: false), "Current, updated 12:20 AM")
            XCTAssertEqual(minus5.help(date: date, stale: true), "Stale, as of 7:20 PM")
            XCTAssertEqual(plus3.scanNote(scan, now: date), "From your scan of Home, Oct 9 at 11:53 AM")
            XCTAssertEqual(gmt.scanNote(scan, now: date), "From your scan of Home, Oct 9 at 8:53 AM")
            XCTAssertEqual(minus5.scanNote(scan, now: date), "From your scan of Home, Oct 9 at 3:53 AM")
            XCTAssertEqual(plus3.scanNote(auto, now: Date(timeIntervalSince1970: 1_760_007_200)), "Updated automatically, 2 hours ago")
            XCTAssertNil(plus3.timeString(Date(timeIntervalSince1970: .infinity)))
            XCTAssertNil(gmt.timeString(Date(timeIntervalSince1970: 300_000_000_000)))
            // The formats made from a unit change keep their zone.
            XCTAssertEqual(plus3.with(temperatureUnit: .fahrenheit).with(networkUnit: .bits).timeString(date), "3:20 AM")
        }
        // The Mac's own zone stays the default.
        let reference = DateFormatter()
        reference.locale = Locale(identifier: "en_US"); reference.calendar = Calendar(identifier: .gregorian)
        reference.timeZone = .current; reference.dateFormat = "h:mm a"
        XCTAssertEqual(OverviewFormat().timeString(date), reference.string(from: date))
    }

    func testTheControllerShowsTimesInItsInjectedZone() {
        for (zone, time) in [(TimeZone(secondsFromGMT: 0)!, "12:20 AM"), (self.zone, "3:20 AM")] {
            let f = Fixture(), c = showingEverything(f, timeZone: zone)
            XCTAssertEqual(temperatureHelp(c.view), "Stale, as of \(time)")
            XCTAssertEqual((ovFind(c.view, "overview.cpu.temperature") as? NSTextField)?.textColor, NSColor.secondaryLabelColor)
            c.detach(); f.runtime.shutdown()
        }
    }

    // MARK: - 5. Guard: no visible change

    /// Every shown text with its colour, every identified element's accessibility label, value and help,
    /// each card's synthesized accessibility children, each chart's points, and the key-view loop.
    /// Issue #491: the stale temperature's time is in the CPU card's Temperature row, not a caption.
    private func temperatureHelp(_ view: NSView) -> String? {
        (ovFind(view, "overview.card.cpu")?.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
            .first { $0.accessibilityLabel() == "Temperature" }?.accessibilityHelp()
    }

    private func visibleState(_ c: OverviewController) -> [String] {
        var lines: [String] = []
        func color(_ value: NSColor?) -> String { value.map { "\($0)" } ?? "nil" }
        for view in ovAll(c.view) {
            let id = view.accessibilityIdentifier()
            if let field = view as? NSTextField, ovShown(field) {
                lines.append("T \(id)|\(field.stringValue)|\(color(field.textColor))")
            }
            if let button = view as? NSButton, ovShown(button) {
                lines.append("B \(id)|\(button.title)|\(button.isEnabled)|\(button.toolTip ?? "nil")")
            }
            if !id.isEmpty {
                lines.append("A \(id)|\(view.accessibilityLabel() ?? "nil")|\(view.accessibilityValue().map { "\($0)" } ?? "nil")|\(view.accessibilityHelp() ?? "nil")")
            }
            if view is OverviewCardView {
                for child in view.accessibilityChildren() ?? [] {
                    guard let element = child as? NSAccessibilityElement else { continue }
                    lines.append("C \(id)|\(element.accessibilityLabel() ?? "nil")|\(element.accessibilityValue().map { "\($0)" } ?? "nil")|\(element.accessibilityHelp() ?? "nil")")
                }
            }
            if let graph = view as? SparklineView {
                let points = graph.chartModel.series.map { $0.points.map { "\($0.at):\($0.value)" }.joined(separator: ",") }
                lines.append("G \(id)|\(points.joined(separator: " / "))|\(graph.chartModel.yDomain)|\(color(graph.chartModel.strokeColor))")
            }
        }
        var loop: [String] = []
        var next = c.view.firstControl
        for _ in 0..<20 {
            guard let control = next else { break }
            loop.append(control.accessibilityIdentifier().isEmpty ? (control as? NSButton)?.title ?? "?" : control.accessibilityIdentifier())
            next = control.nextKeyView
            if next === c.view.firstControl { loop.append("(loop)"); break }
        }
        lines.append("K " + loop.joined(separator: " > "))
        return lines
    }

    /// Fixed input: everything at 10, a battery-only batch at 11, a CPU point at 13, then a battery-only batch at 14.
    private func guardSequence(_ f: Fixture) -> OverviewController {
        let c = showingEverything(f)
        f.now = 11; c.receive(category: .battery, frames: [batteryFrame(51, at: 11, id: 2)]); f.drain()
        f.now = 13; seedHistory(f, at: 13, cpu: 77, only: ["cpu.usage"])
        c.receive(category: .cpu, frames: [cpuFrame(77, at: 13, id: 2), processFrame(at: 13, id: 2)]); f.drain()
        f.now = 14; c.receive(category: .battery, frames: [batteryFrame(52, at: 14, id: 3)]); f.drain()
        c.view.layoutSubtreeIfNeeded()
        return c
    }

    func testGuardVisibleTextsAccessibilityAndChartsAreUnchanged() {
        let f = Fixture(), c = guardSequence(f)
        defer { c.detach(); f.runtime.shutdown() }
        let actual = visibleState(c)
        if ProcessInfo.processInfo.environment["OVERVIEW_GUARD_DUMP"] != nil {
            print(actual.map { "GUARD>" + $0 }.joined(separator: "\n"))
        }
        let expected = Self.guardExpected
        XCTAssertEqual(actual.count, expected.count, "Number of visible lines")
        for (index, line) in expected.enumerated() where index < actual.count {
            XCTAssertEqual(actual[index], line, "line \(index)")
        }
    }

    func testGuardFiveMinuteWindowChartsAreUnchanged() {
        let f = Fixture(), c = guardSequence(f)
        defer { c.detach(); f.runtime.shutdown() }
        c.selectWindow(.fiveMinutes); c.view.layoutSubtreeIfNeeded()
        let graphs = visibleState(c).filter { $0.hasPrefix("G ") || $0.hasPrefix("A overview.sparkline") }
        if ProcessInfo.processInfo.environment["OVERVIEW_GUARD_DUMP"] != nil {
            print(graphs.map { "GUARD5>" + $0 }.joined(separator: "\n"))
        }
        XCTAssertEqual(graphs, Self.guardFiveMinutesExpected)
    }

    /// Captured from main a6f2a86 (before Issue #388) for `guardSequence`, in view order; Issue #439 added
    /// the Network card's connection rows and changed no other line. Issue #491 removed the Temperature card
    /// and its chart, and added the CPU card's Temperature | Fan row (its two accessibility rows and eight lines).
    /// B9 step 6 (Issue #527): with no capacity figure the battery row has the neutral name "Maximum Capacity" and
    /// the estimate explanation is hidden (its accessibility line stays).
    private static let guardExpected: [String] = [
        "A overview.root|nil|nil|nil",
        "T overview.header.title|Overview|Catalog color: System labelColor",
        "A overview.header.title|nil|Overview|nil",
        "T overview.header.subtitle|Your Mac at a glance|Catalog color: System secondaryLabelColor",
        "A overview.header.subtitle|nil|Your Mac at a glance|nil",
        "A overview.header.specs|This Mac|nil|nil",
        "T overview.header.status|Stale|Catalog color: System secondaryLabelColor",
        "A overview.header.status|Status: Stale|Stale|nil",
        "A overview.header.statusdot|nil|nil|nil",
        "T overview.header.refresh.status|Refreshing readings|Catalog color: System secondaryLabelColor",
        "A overview.header.refresh.status|Refreshing readings|Refreshing readings|nil",
        "A overview.header.refresh|nil|1|nil",
        "A overview.card.cpu|CPU 77 percent|nil|nil",
        "C overview.card.cpu|CPU usage|77 percent|Current, updated 3:20 AM",
        "C overview.card.cpu|GPU usage|12 percent|Current, updated 3:20 AM",
        "C overview.card.cpu|Temperature|65 degrees Celsius|Stale, as of 3:20 AM",
        "C overview.card.cpu|Fan speed|1,200 rpm|Current, updated 3:20 AM",
        "T overview.title.cpu|CPU|Catalog color: System labelColor",
        "A overview.title.cpu|nil|CPU|nil",
        "A overview.graph.cpu|nil|nil|nil",
        "A overview.sparkline.cpu|CPU Sparkline graph, last 1 minute, 11 samples in 1 segment|nil|Top processes: Synthetic Worker, Synthetic Helper",
        "G overview.sparkline.cpu|1.0:21.0,2.0:22.0,3.0:23.0,4.0:24.0,5.0:25.0,6.0:26.0,7.0:27.0,8.0:28.0,9.0:29.0,10.0:30.0,13.0:77.0|0.0...100.0|sRGB IEC61966-2.1 colorspace 0.0392157 0.517647 1 1",
        "T overview.value.cpu|77%|Catalog color: System labelColor",
        "A overview.value.cpu|nil|77%|nil",
        "T overview.secondary.cpu|GPU 12%|Catalog color: System secondaryLabelColor",
        "A overview.secondary.cpu|nil|GPU 12%|nil",
        "A overview.caption.cpu|nil||nil",
        "T overview.cpu.temperature.label|Temperature|Catalog color: System secondaryLabelColor",
        "A overview.cpu.temperature.label|nil|Temperature|nil",
        "T overview.cpu.fan.label|Fan|Catalog color: System secondaryLabelColor",
        "A overview.cpu.fan.label|nil|Fan|nil",
        "T overview.cpu.temperature|65 °C|Catalog color: System secondaryLabelColor",
        "A overview.cpu.temperature|nil|65 °C|nil",
        "T overview.cpu.fan|1,200 rpm|Catalog color: System labelColor",
        "A overview.cpu.fan|nil|1,200 rpm|nil",
        "A overview.cpu.separator.0|nil|nil|nil",
        "A overview.cpu.separator.1|nil|nil|nil",
        "T |Top processes · CPU|Catalog color: System secondaryLabelColor",
        "A overview.cpu.info|info|nil|CPU % is measured over the past few seconds; 100% is one core.",
        "T |Synthetic Worker|Catalog color: System labelColor",
        "T |10%|Catalog color: System secondaryLabelColor",
        "T |Synthetic Helper|Catalog color: System labelColor",
        "T |4%|Catalog color: System secondaryLabelColor",
        "A overview.card.memory|Memory 50 percent|nil|nil",
        "C overview.card.memory|Memory usage|50 percent|Current, updated 3:20 AM",
        "T overview.title.memory|Memory|Catalog color: System labelColor",
        "A overview.title.memory|nil|Memory|nil",
        "A overview.graph.memory|nil|nil|nil",
        "A overview.sparkline.memory|Memory Sparkline graph, last 1 minute, 10 samples in 1 segment|nil|Memory process ranking unavailable: no supported source",
        "G overview.sparkline.memory|1.0:37.50001164153218,2.0:37.500023283064365,3.0:37.50003492459655,4.0:37.50004656612873,5.0:37.50005820766091,6.0:37.500069849193096,7.0:37.50008149072528,8.0:37.50009313225746,9.0:37.500104773789644,10.0:37.50011641532183|0.0...100.0|sRGB IEC61966-2.1 colorspace 0.686275 0.321569 0.870588 1",
        "T overview.value.memory|50%|Catalog color: System labelColor",
        "A overview.value.memory|nil|50%|nil",
        "A overview.caption.memory|nil||nil",
        "T |Used|Catalog color: System secondaryLabelColor",
        "T |Swap|Catalog color: System secondaryLabelColor",
        "T overview.memory.used|4 GB|Catalog color: System labelColor",
        "A overview.memory.used|nil|4 GB|nil",
        "T overview.memory.swap|1 GB|Catalog color: System labelColor",
        "A overview.memory.swap|nil|1 GB|nil",
        "A overview.memory.separator.0|nil|nil|nil",
        "A overview.memory.separator.1|nil|nil|nil",
        "T |Top processes · RSS|Catalog color: System secondaryLabelColor",
        "A overview.memory.rssInfo|info|nil|RSS is resident memory, not Activity Monitor's Memory column. Shared memory counts in each process, so rows don't add up to the total.",
        "T |Not available right now|Catalog color: System secondaryLabelColor",
        "B overview.memory.openActivityMonitor|Activity Monitor|true|Open Activity Monitor",
        "A overview.memory.openActivityMonitor|Up-right diagonal arrow|nil|Open Activity Monitor",
        "A overview.memory.pressure|nil|nil|nil",
        "T |Normal pressure|Catalog color: System systemGreenColor",
        "A overview.card.network|Network, download 1.3 KB/s, upload 125 KB/s|nil|nil",
        "C overview.card.network|Download speed|1.3 KB/s|Current, updated 3:20 AM",
        "C overview.card.network|Upload speed|125 KB/s|Current, updated 3:20 AM",
        "T overview.title.network|Network|Catalog color: System labelColor",
        "A overview.title.network|nil|Network|nil",
        "A overview.graph.network|nil|nil|nil",
        "A overview.sparkline.download|Download Bytes per second Sparkline graph, last 1 minute, 10 samples in 1 segment|nil|nil",
        "G overview.sparkline.download|1.0:1001.0,2.0:1002.0,3.0:1003.0,4.0:1004.0,5.0:1005.0,6.0:1006.0,7.0:1007.0,8.0:1008.0,9.0:1009.0,10.0:1010.0|1001.0...1010.0|sRGB IEC61966-2.1 colorspace 0.188235 0.690196 0.780392 1",
        "A overview.sparkline.upload|Upload Bytes per second Sparkline graph, last 1 minute, 10 samples in 1 segment|nil|nil",
        "G overview.sparkline.upload|1.0:501.0,2.0:502.0,3.0:503.0,4.0:504.0,5.0:505.0,6.0:506.0,7.0:507.0,8.0:508.0,9.0:509.0,10.0:510.0|501.0...510.0|sRGB IEC61966-2.1 colorspace 0.188235 0.690196 0.780392 1",
        "A overview.download.arrow|Down|nil|nil",
        "A overview.upload.arrow|Up|nil|nil",
        "T overview.download|1.3 KB/s|Catalog color: System labelColor",
        "A overview.download|nil|1.3 KB/s|nil",
        "T overview.upload|125 KB/s|Catalog color: System labelColor",
        "A overview.upload|nil|125 KB/s|nil",
        "A overview.network.connection.badge|nil|nil|nil",
        "A overview.network.connection.icon|Network nodes connected by lines|nil|nil",
        "T overview.network.connection.label|Connection|Catalog color: System secondaryLabelColor",
        "A overview.network.connection.label|nil|Connection|nil",
        "T overview.network.connection|Measuring…|Catalog color: System secondaryLabelColor",
        "A overview.network.connection|nil|Measuring…|nil",
        "T overview.network.localIP.label|Local IP|Catalog color: System secondaryLabelColor",
        "A overview.network.localIP.label|nil|Local IP|nil",
        "T overview.network.localIP|—|Catalog color: System tertiaryLabelColor",
        "A overview.network.localIP|nil|—|nil",
        "T overview.network.router.label|Router|Catalog color: System secondaryLabelColor",
        "A overview.network.router.label|nil|Router|nil",
        "T overview.network.router|—|Catalog color: System tertiaryLabelColor",
        "A overview.network.router|nil|—|nil",
        "A overview.caption.network|nil||nil",
        "A overview.card.battery|Battery 52 percent|nil|nil",
        "C overview.card.battery|Charge|52 percent|Current, updated 3:20 AM",
        "C overview.card.battery|Maximum Capacity|unavailable|nil",
        "C overview.card.battery|Cycles|unavailable|nil",
        "C overview.card.battery|Temperature|30 degrees Celsius|Current, updated 3:20 AM",
        "T overview.title.battery|Battery|Catalog color: System labelColor",
        "A overview.title.battery|nil|Battery|nil",
        "T overview.battery.percent|52%|Catalog color: System labelColor",
        "A overview.battery.percent|nil|52%|nil",
        "A overview.battery.glyph|nil|nil|nil",
        "A overview.battery.bar|nil|nil|nil",
        "T overview.battery.health.label|Maximum Capacity|Catalog color: System secondaryLabelColor",
        "A overview.battery.health.label|nil|Maximum Capacity|nil",
        "T overview.battery.health|—|Catalog color: System tertiaryLabelColor",
        "A overview.battery.health|nil|—|nil",
        "T overview.battery.cycles.label|Cycles|Catalog color: System secondaryLabelColor",
        "A overview.battery.cycles.label|nil|Cycles|nil",
        "T overview.battery.cycles|—|Catalog color: System tertiaryLabelColor",
        "A overview.battery.cycles|nil|—|nil",
        "T overview.battery.temperature.label|Temperature|Catalog color: System secondaryLabelColor",
        "A overview.battery.temperature.label|nil|Temperature|nil",
        "T overview.battery.temperature|30 °C|Catalog color: System labelColor",
        "A overview.battery.temperature|nil|30 °C|nil",
        "A overview.battery.capacityExplanation|nil|Read from macOS once a day. Not Apple's official health figure.|nil",
        "B overview.button.viewBattery|View Battery|true|Opens the Battery page",
        "A overview.button.viewBattery|View Battery|nil|Opens the Battery page",
        "A overview.card.disk|Disk, 420 GB used of 500 GB|nil|nil",
        "C overview.card.disk|Disk usage|420 GB used of 500 GB|Current, updated 3:20 AM",
        "C overview.card.disk|Disk available|80 GB available|Current, updated 3:20 AM",
        "C overview.card.disk|App data & caches|120 GB|Current, updated 3:20 AM",
        "C overview.card.disk|Documents|60 GB|Current, updated 3:20 AM",
        "C overview.card.disk|Other|240 GB|Current, updated 3:20 AM",
        "C overview.card.disk|Available|80 GB|Current, updated 3:20 AM",
        "C overview.card.disk|From your scan of Home, Oct 9 at 11:53 AM||nil",
        "A overview.disk.health|nil|nil|nil",
        "T overview.title.disk|Disk|Catalog color: System labelColor",
        "A overview.title.disk|nil|Disk|nil",
        "T overview.disk.summary|420 GB used of 500 GB|Catalog color: System labelColor",
        "A overview.disk.summary|nil|420 GB used of 500 GB|nil",
        "T overview.disk.available|80 GB available|Catalog color: System secondaryLabelColor",
        "A overview.disk.available|nil|80 GB available|nil",
        "A overview.disk.caption|nil||nil",
        "T overview.disk.note|From your scan of Home, Oct 9 at 11:53 AM|Catalog color: System secondaryLabelColor",
        "A overview.disk.note|nil|From your scan of Home, Oct 9 at 11:53 AM|nil",
        "A overview.disk.icon|Internal hard drive, filled|nil|nil",
        "A overview.disk.bar|nil|nil|nil",
        "A overview.disk.legend.0.dot|nil|nil|nil",
        "T overview.disk.legend.0.name|App data & caches|Catalog color: System labelColor",
        "A overview.disk.legend.0.name|nil|App data & caches|nil",
        "T overview.disk.legend.0.value|120 GB|Catalog color: System secondaryLabelColor",
        "A overview.disk.legend.0.value|nil|120 GB|nil",
        "A overview.disk.legend.1.dot|nil|nil|nil",
        "T overview.disk.legend.1.name|Documents|Catalog color: System labelColor",
        "A overview.disk.legend.1.name|nil|Documents|nil",
        "T overview.disk.legend.1.value|60 GB|Catalog color: System secondaryLabelColor",
        "A overview.disk.legend.1.value|nil|60 GB|nil",
        "A overview.disk.legend.2.dot|nil|nil|nil",
        "T overview.disk.legend.2.name|Other|Catalog color: System labelColor",
        "A overview.disk.legend.2.name|nil|Other|Space the scan couldn't attribute: macOS's helper volumes (virtual memory, recovery), other volumes on the same disk, protected or unreadable files, and the smaller categories. It also includes macOS, apps and everything outside your Home folder.",
        "T overview.disk.legend.2.value|240 GB|Catalog color: System secondaryLabelColor",
        "A overview.disk.legend.2.value|nil|240 GB|Space the scan couldn't attribute: macOS's helper volumes (virtual memory, recovery), other volumes on the same disk, protected or unreadable files, and the smaller categories. It also includes macOS, apps and everything outside your Home folder.",
        "A overview.disk.legend.3.dot|nil|nil|nil",
        "T overview.disk.legend.3.name|Available|Catalog color: System labelColor",
        "A overview.disk.legend.3.name|nil|Available|nil",
        "T overview.disk.legend.3.value|80 GB|Catalog color: System secondaryLabelColor",
        "A overview.disk.legend.3.value|nil|80 GB|nil",
        "A overview.disk.legend.4.dot|nil|nil|nil",
        "A overview.disk.legend.4.name|nil||nil",
        "A overview.disk.legend.4.value|nil||nil",
        "A overview.disk.legend.5.dot|nil|nil|nil",
        "A overview.disk.legend.5.name|nil||nil",
        "A overview.disk.legend.5.value|nil||nil",
        "A overview.disk.legend.6.dot|nil|nil|nil",
        "A overview.disk.legend.6.name|nil||nil",
        "A overview.disk.legend.6.value|nil||nil",
        "B overview.button.analyzeDisk|Analyze Disk|true|Opens the Disk page",
        "A overview.button.analyzeDisk|Analyze Disk|nil|Opens the Disk page",
        "A overview.duration|Graph duration|nil|Choose one minute or five minutes of history",
        "K overview.duration > overview.button.viewBattery > overview.button.analyzeDisk > overview.memory.openActivityMonitor > (loop)",
    ]
    /// Captured from main a6f2a86 (before Issue #388): the charts after switching to five minutes (no temperature chart since Issue #491).
    private static let guardFiveMinutesExpected: [String] = [
        "A overview.sparkline.cpu|CPU Sparkline graph, last 5 minutes, 11 samples in 1 segment|nil|Top processes: Synthetic Worker, Synthetic Helper",
        "G overview.sparkline.cpu|1.0:21.0,2.0:22.0,3.0:23.0,4.0:24.0,5.0:25.0,6.0:26.0,7.0:27.0,8.0:28.0,9.0:29.0,10.0:30.0,13.0:77.0|0.0...100.0|sRGB IEC61966-2.1 colorspace 0.0392157 0.517647 1 1",
        "A overview.sparkline.memory|Memory Sparkline graph, last 5 minutes, 10 samples in 1 segment|nil|Memory process ranking unavailable: no supported source",
        "G overview.sparkline.memory|1.0:37.50001164153218,2.0:37.500023283064365,3.0:37.50003492459655,4.0:37.50004656612873,5.0:37.50005820766091,6.0:37.500069849193096,7.0:37.50008149072528,8.0:37.50009313225746,9.0:37.500104773789644,10.0:37.50011641532183|0.0...100.0|sRGB IEC61966-2.1 colorspace 0.686275 0.321569 0.870588 1",
        "A overview.sparkline.download|Download Bytes per second Sparkline graph, last 5 minutes, 10 samples in 1 segment|nil|nil",
        "G overview.sparkline.download|1.0:1001.0,2.0:1002.0,3.0:1003.0,4.0:1004.0,5.0:1005.0,6.0:1006.0,7.0:1007.0,8.0:1008.0,9.0:1009.0,10.0:1010.0|1001.0...1010.0|sRGB IEC61966-2.1 colorspace 0.188235 0.690196 0.780392 1",
        "A overview.sparkline.upload|Upload Bytes per second Sparkline graph, last 5 minutes, 10 samples in 1 segment|nil|nil",
        "G overview.sparkline.upload|1.0:501.0,2.0:502.0,3.0:503.0,4.0:504.0,5.0:505.0,6.0:506.0,7.0:507.0,8.0:508.0,9.0:509.0,10.0:510.0|501.0...510.0|sRGB IEC61966-2.1 colorspace 0.188235 0.690196 0.780392 1",
    ]
}

import Foundation
import XCTest
@testable import BatteryBarCore

final class MonitoringTests: XCTestCase {
    final class Clock { var now = 0.0 }
    final class Source: MonitoringSource {
        let source: SourceID
        let family: String
        let supportedMetrics: Set<MetricID>
        var calls: [MonitoringInvocation] = []
        var callbacks: [([MetricSample]) -> Void] = []
        var cancels = 0
        init(_ source: SourceID = .cpuFast, family: String = "cpu", metrics: [String] = ["cpu.usage"]) {
            self.source = source; self.family = family
            supportedMetrics = Set(metrics.map { MetricCatalog.standard.resolve($0)! })
        }
        init(supported: Set<MetricID>) {
            source = .cpuFast; family = "fixture"; supportedMetrics = supported
        }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            calls.append(invocation); callbacks.append(terminal)
            return { self.cancels += 1 }
        }
        func finish(_ index: Int, value: Double = 7) {
            guard callbacks.indices.contains(index) else { return }
            callbacks[index]([MetricSample(id: calls[index].metrics.sorted { $0.rawValue < $1.rawValue }[0], unit: .percent, state: .available(FiniteNumber(value)!), capturedAt: Double(index), displayTime: Date(timeIntervalSince1970: 0))!])
        }
    }
    func identity(_ name: String = "A", _ incarnation: UInt64 = 1) -> SubscriptionIdentity { SubscriptionIdentity(consumer: name, incarnation: incarnation)! }
    func request(_ name: String = "A", _ interval: Double = 2, source: SourceID = .cpuFast, metric: String = "cpu.usage", incarnation: UInt64 = 1) -> SamplingRequest {
        SamplingRequest(identity: identity(name, incarnation), source: source, metrics: [MetricCatalog.standard.resolve(metric)!], requestedInterval: interval)!
    }

    // Prospective r2 assertions: requestRead is deliberately inert before the red gate.
    func testRetainedRefreshFinalCancellationPreservesOnlyExplicitCadence() {
        for preserve in [false, true] {
            let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
            XCTAssertTrue(m.register(request())); m.drain(); s.finish(0)
            m.cancel(identity(), source: .cpuFast, preserveCadence: preserve)
            XCTAssertNil(m.takeLatest(for: identity()))
            XCTAssertEqual(m.diagnostics(.cpuFast).requests, 0)
            XCTAssertTrue(m.register(request("B")))
            XCTAssertEqual(m.requestRead(identity("B"), source: .cpuFast), preserve ? .deferred(until: 2) : .queued,
                           "REACHED cadence request after real accepted acquisition")
            m.drain(); XCTAssertEqual(s.calls.count, preserve ? 1 : 2)
            c.now = 2; m.drain(); XCTAssertEqual(s.calls.count, 2)
        }
    }
    func testRetainedRefreshCompatibleJoinAddsAudienceWithoutSecondPhysicalRead() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain()
        XCTAssertTrue(m.register(request("B")))
        XCTAssertEqual(m.requestRead(identity("B"), source: .cpuFast), .joined, "REACHED live compatible pending")
        m.drain(); XCTAssertEqual(s.calls.count, 1); s.finish(0, value: 42)
        XCTAssertEqual(m.takeLatest(for: identity("B"))?.first?.state, .available(FiniteNumber(42)!))
        XCTAssertEqual(m.requestRead(identity("missing"), source: .cpuFast), .failed)
    }
    func testRetainedRefreshObsoletePendingCannotJoinAndKeepsLeaseUntilTerminal() {
        for wake in [false, true] {
            let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
            XCTAssertTrue(m.register(request())); m.drain()
            if wake { m.wake(epoch: 1) } else { m.refresh(.cpuFast) }
            XCTAssertTrue(m.register(request("B")))
            XCTAssertEqual(m.requestRead(identity("B"), source: .cpuFast), .queued,
                           "REACHED obsolete physically owned acquisition")
            m.drain(); XCTAssertEqual(s.calls.count, 1)
            s.finish(0); XCTAssertNil(m.takeLatest(for: identity("B")))
            m.drain(); XCTAssertEqual(s.calls.count, 2); s.finish(1)
            XCTAssertEqual(m.takeLatest(for: identity("B"))?.count, 1)
        }
    }
    func testRetainedRefreshTimedOutPendingFailsWithoutReleasingPhysicalOwnership() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain(); c.now = 11; m.drain()
        XCTAssertEqual(m.diagnostics(.cpuFast).status, .timedOut)
        XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .unavailable(.failed), "consume the genuine timeout failure before probing late-terminal rejection")
        XCTAssertEqual(m.requestRead(identity(), source: .cpuFast), .failed)
        m.drain(); XCTAssertEqual(s.calls.count, 1)
        s.finish(0); XCTAssertNil(m.takeLatest(for: identity()))
    }
    func testRetainedRefreshDormantWakeAndScopedRefreshClearPreservedDeadline() {
        for wake in [false, true] {
            let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
            XCTAssertTrue(m.register(request())); m.drain(); s.finish(0)
            m.cancel(identity(), source: .cpuFast, preserveCadence: true)
            if wake { m.wake(epoch: 1) } else { m.refresh(.cpuFast) }
            m.drain(); XCTAssertEqual(s.calls.count, 1, "zero demand must never acquire")
            XCTAssertTrue(m.register(request("B")))
            XCTAssertEqual(m.requestRead(identity("B"), source: .cpuFast), .queued)
            m.drain(); XCTAssertEqual(s.calls.count, 2)
        }
    }


    func testRetainedRefreshCancelledPhysicalLeaseReleaseImmediatelyRevealsCadenceDeferral() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain()
        m.cancel(identity(), source: .cpuFast, preserveCadence: true)
        XCTAssertEqual(s.cancels, 1)
        XCTAssertTrue(m.register(request("B")))
        XCTAssertEqual(m.requestRead(identity("B"), source: .cpuFast), .queued)
        m.drain(); XCTAssertEqual(s.calls.count, 1, "cancel callback must not release physical lease")
        s.finish(0); XCTAssertNil(m.takeLatest(for: identity("B")))
        XCTAssertEqual(m.requestRead(identity("B"), source: .cpuFast), .deferred(until: 2),
                       "REACHED canceled terminal released; known deadline stops waiting immediately")
        m.drain(); XCTAssertEqual(s.calls.count, 1)
    }

    func testMergeMinimaReplacementCancellationAndActualReads() {
        let clock = Clock(), source = Source(); let service = MonitoringService(sources: [source], clock: { clock.now })
        XCTAssertTrue(service.register(request("A", 4))); XCTAssertTrue(service.register(request("B", 1)))
        service.drain(); XCTAssertEqual(source.calls.count, 1); source.finish(0)
        XCTAssertEqual(service.takeLatest(for: identity("A"))?.count, 1); XCTAssertEqual(service.takeLatest(for: identity("B"))?.count, 1)
        XCTAssertEqual(service.diagnostics(.cpuFast).nextDeadline, 2)
        XCTAssertTrue(service.register(request("A", 3))); service.cancel(identity("B"), source: .cpuFast)
        clock.now = 2; service.drain(); XCTAssertEqual(source.calls.count, 1)
        clock.now = 3; service.drain(); XCTAssertEqual(source.calls.count, 2); source.finish(1)
        XCTAssertNil(service.takeLatest(for: identity("B"))); XCTAssertEqual(service.takeLatest(for: identity())?.count, 1)
        service.cancel(identity(), source: .cpuFast); clock.now = 100; service.drain(); XCTAssertEqual(source.calls.count, 2)
    }
    func testDuplicateInvocationCannotClearNewPendingInSameGeneration() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain(); s.finish(0)
        c.now = 2; m.drain(); XCTAssertEqual(s.calls.count, 2)
        s.finish(0); c.now = 4; m.drain(); XCTAssertEqual(s.calls.count, 2); XCTAssertEqual(m.diagnostics(.cpuFast).pending, 1)
        XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .available(FiniteNumber(7)!))
        s.finish(1, value: 8); s.finish(1, value: 99)
        XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .available(FiniteNumber(8)!))
        XCTAssertEqual(s.calls.first?.generation, s.calls.dropFirst().first?.generation)
        XCTAssertNotEqual(s.calls.first?.id, s.calls.dropFirst().first?.id)
    }
    func testIndividualAndAllCancellationAndReincarnation() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); XCTAssertTrue(m.register(request("B"))); m.drain()
        m.cancel(identity(), source: .cpuFast); XCTAssertEqual(s.cancels, 0); s.finish(0)
        XCTAssertNil(m.takeLatest(for: identity())); XCTAssertEqual(m.takeLatest(for: identity("B"))?.count, 1)
        c.now = 2; m.drain(); m.cancel(identity("B"), source: .cpuFast); XCTAssertEqual(s.cancels, 1)
        XCTAssertTrue(m.register(request("B", incarnation: 2))); s.finish(1)
        XCTAssertNil(m.takeLatest(for: identity("B", 2))); m.drain(); XCTAssertEqual(s.calls.count, 3)
        s.finish(2); XCTAssertEqual(m.takeLatest(for: identity("B", 2))?.count, 1)
    }
    func testTimeoutRetainsSlotAndRefreshBitCoalescesUntilTerminal() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain()
        for _ in 0..<100 { m.refresh(.cpuFast) }
        c.now = 11; m.drain(); XCTAssertEqual(s.calls.count, 1); XCTAssertEqual(m.diagnostics(.cpuFast).status, .timedOut)
        XCTAssertTrue(m.diagnostics(.cpuFast).forceQueued); s.finish(0); XCTAssertNil(m.takeLatest(for: identity()))
        m.drain(); XCTAssertEqual(s.calls.count, 2); s.finish(0); m.drain(); XCTAssertEqual(s.calls.count, 2)
        s.finish(1); XCTAssertEqual(m.takeLatest(for: identity())?.count, 1)
    }
    func testIndependentMinimaAndFairSharedFamily() {
        let c = Clock(), fast = Source(), process = Source(.processDetail, family: "cpu"), health = Source(.batteryHealth, family: "health", metrics: ["battery.health"]), detail = Source(.networkDetail, family: "network", metrics: ["network.download-rate"])
        let m = MonitoringService(sources: [fast, process, health, detail], clock: { c.now })
        XCTAssertTrue(m.register(request())); XCTAssertTrue(m.register(request("P", 1, source: .processDetail)))
        XCTAssertTrue(m.register(request("H", 1, source: .batteryHealth, metric: "battery.health")))
        XCTAssertTrue(m.register(request("N", 1, source: .networkDetail, metric: "network.download-rate")))
        m.drain(); XCTAssertEqual(fast.calls.count + process.calls.count, 1); XCTAssertEqual(health.calls.count, 1); XCTAssertEqual(detail.calls.count, 1)
        fast.finish(0); health.finish(0); detail.finish(0); m.drain(); XCTAssertEqual(process.calls.count, 1); process.finish(0)
        XCTAssertEqual(m.diagnostics(.batteryHealth).nextDeadline, 86_400); XCTAssertEqual(m.diagnostics(.networkDetail).nextDeadline, 10)
        XCTAssertEqual(m.diagnostics(.processDetail).nextDeadline, 10, "Issue #429: the top-process list is read every 10 s")
        c.now = 20; m.drain(); fast.finish(1); m.drain(); XCTAssertEqual(process.calls.count, 2)
    }
    // 1.1.1 T5: battery health runs system_profiler, so it is read once a day, as the UI says.
    func testBatteryHealthIsReadOnceADayEvenFromASavedTenMinuteInterval() {
        XCTAssertEqual(SourceCapability.forSource(.batteryHealth).minimumInterval, 86_400)
        XCTAssertEqual(PreferencesSchema().intervals["battery.health"], 86_400, "New installs ask for once a day")
        let c = Clock(), health = Source(.batteryHealth, family: "health", metrics: ["battery.health"])
        let m = MonitoringService(sources: [health], clock: { c.now })
        XCTAssertTrue(m.register(request("H", 600, source: .batteryHealth, metric: "battery.health")), "A saved 600 s preference is still accepted")
        m.drain(); XCTAssertEqual(health.calls.count, 1, "Launch reads at once")
        health.finish(0)
        for second in stride(from: 600.0, to: 86_400, by: 600) { c.now = second; m.drain() }
        XCTAssertEqual(health.calls.count, 1, "No second read within a day")
        c.now = 86_400; m.drain(); XCTAssertEqual(health.calls.count, 2, "The next read is due a day later")
    }
    func testBatteryHealthIsReadAgainAfterWakeAndOnManualRefresh() {
        let c = Clock(), health = Source(.batteryHealth, family: "health", metrics: ["battery.health"])
        let m = MonitoringService(sources: [health], clock: { c.now })
        XCTAssertTrue(m.register(request("H", 86_400, source: .batteryHealth, metric: "battery.health")))
        m.drain(); health.finish(0)
        c.now = 3_600; m.wake(epoch: 1); m.drain()
        XCTAssertEqual(health.calls.count, 2, "Waking from sleep reads again")
        health.finish(1); c.now = 7_200; m.drain(); XCTAssertEqual(health.calls.count, 2)
        m.refresh(.batteryHealth); m.drain()
        XCTAssertEqual(health.calls.count, 3, "A manual refresh reads again")
    }
    func testWakeDeduplicatesInvalidationAndRejectsOldTerminal() {
        let c = Clock(), s = Source(); var invalid: [SourceID] = [], gaps: [SourceID] = []
        let m = MonitoringService(sources: [s], clock: { c.now }, invalidateBaseline: { invalid.append($0) }, recordGap: { gaps.append($0) })
        XCTAssertTrue(m.register(request())); m.drain(); c.now = 120
        m.wake(epoch: 1); m.wake(epoch: 1); XCTAssertEqual(invalid, [.cpuFast]); XCTAssertEqual(gaps, [.cpuFast])
        s.finish(0); XCTAssertNil(m.takeLatest(for: identity())); m.drain(); XCTAssertEqual(s.calls.count, 2)
        s.finish(0); XCTAssertEqual(m.diagnostics(.cpuFast).pending, 1); s.finish(1); XCTAssertEqual(m.takeLatest(for: identity())?.count, 1)
    }
    func testRoutingMailboxStaleAndFiniteDeadline() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertFalse(m.register(request(source: .cpuFast, metric: "gpu.usage")))
        XCTAssertTrue(m.register(request())); m.drain(); s.finish(0, value: 0)
        c.now = 5; m.drain(); XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .stale(FiniteNumber(0)!))
        s.finish(1); c.now = 7; m.drain(); s.finish(2); XCTAssertEqual(m.diagnostics(.cpuFast).mailbox, 1)
        XCTAssertTrue(m.register(request("A", Double.greatestFiniteMagnitude))); c.now = Double.greatestFiniteMagnitude
        m.drain(); XCTAssertTrue(m.diagnostics(.cpuFast).nextDeadline?.isFinite == true)
    }
    func testInput128And129IncludingDuplicatesAndInvalidIntervals() {
        let metric = MetricCatalog.standard.resolve("cpu.usage")!, id = identity()
        XCTAssertNotNil(SamplingRequest(identity: id, source: .cpuFast, metrics: Array(repeating: metric, count: 128), requestedInterval: 2))
        XCTAssertNil(SamplingRequest(identity: id, source: .cpuFast, metrics: Array(repeating: metric, count: 129), requestedInterval: 2))
        let catalog = MetricCatalog(rawValues: (0..<129).map { "fixture.\($0)" })!
        XCTAssertNil(SamplingRequest(identity: id, source: .cpuFast, metrics: catalog.allIDs, requestedInterval: 2, catalog: catalog))
        for interval in [0, -1, Double.nan, Double.infinity, -Double.infinity] { XCTAssertNil(SamplingRequest(identity: id, source: .cpuFast, metrics: [metric], requestedInterval: interval)) }
    }
    func testRequestCapacityRefusalPreservesExistingDemand() {
        let s = Source(); let m = MonitoringService(sources: [s], clock: { 0 })
        for index in 0..<256 { XCTAssertTrue(m.register(request("C\(index)"))) }
        XCTAssertFalse(m.register(request("overflow"))); XCTAssertEqual(m.diagnostics(.cpuFast).requests, 256)
        XCTAssertTrue(m.register(request("C0", 4))); m.drain(); XCTAssertEqual(s.calls.count, 1)
    }
    func testSourceRetainedThroughTerminalAfterExternalRelease() {
        var source: Source? = Source(); weak var weakSource = source
        let m = MonitoringService(sources: [source!], clock: { 0 }); XCTAssertTrue(m.register(request())); m.drain(); source = nil
        XCTAssertNotNil(weakSource); weakSource?.finish(0); XCTAssertEqual(m.takeLatest(for: identity())?.count, 1)
    }
    func testActiveMetricCapacity128Then129RefusesWithoutChangingPending() {
        let catalog = MetricCatalog(rawValues: (0..<129).map { "fixture.\($0)" })!
        let source = Source(supported: Set(catalog.allIDs))
        let service = MonitoringService(sources: [source], clock: { 0 })
        let first = SamplingRequest(identity: identity(), source: .cpuFast, metrics: Array(catalog.allIDs.prefix(128)), requestedInterval: 2, catalog: catalog)!
        let overflow = SamplingRequest(identity: identity("B"), source: .cpuFast, metrics: [catalog.allIDs[128]], requestedInterval: 2, catalog: catalog)!
        XCTAssertTrue(service.register(first)); XCTAssertFalse(service.register(overflow)); service.drain()
        XCTAssertEqual(source.calls.first?.metrics.count, 128); XCTAssertEqual(service.diagnostics(.cpuFast).requests, 1)
    }
    func testUnmatchedDuplicateAndOversizedTerminalPublishFailure() {
        for kind in 0..<3 {
            let source = Source()
            let m = MonitoringService(sources: [source], clock: { 0 })
            XCTAssertTrue(m.register(request())); m.drain()
            guard let callback = source.callbacks.first else { XCTFail("source not started"); continue }
            let id = MetricCatalog.standard.resolve(kind == 0 ? "gpu.usage" : "cpu.usage")!
            let sample = MetricSample(id: id, unit: .percent, state: .available(FiniteNumber(0)!), capturedAt: 0, displayTime: Date(timeIntervalSince1970: 0))!
            callback(Array(repeating: sample, count: kind == 0 ? 1 : kind == 1 ? 2 : 129))
            XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .unavailable(kind == 2 ? .oversized : .failed)); XCTAssertEqual(m.diagnostics(.cpuFast).pending, 0)
        }
    }
    func testMetricFiniteValuesAndCaptureTimestampsRejectInvalidInput() {
        let id = MetricCatalog.standard.resolve("cpu.usage")!
        for value in [Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertNil(FiniteNumber(value))
            XCTAssertNil(MetricSample(id: id, unit: .percent, state: .measuring, capturedAt: value, displayTime: Date(timeIntervalSince1970: 0)))
            XCTAssertNil(MetricSample(id: id, unit: .percent, state: .measuring, capturedAt: 0, displayTime: Date(timeIntervalSince1970: value)))
        }
        XCTAssertNil(MetricSample(id: id, unit: .percent, state: .measuring, capturedAt: -1, displayTime: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual(FiniteNumber(0)?.value, 0); XCTAssertEqual(FiniteNumber(-0.0)?.value, 0)
    }
    func testSerializedConcurrentRegistrationsRemainBounded() {
        let source = Source()
        let m = MonitoringService(sources: [source], clock: { 0 })
        DispatchQueue.concurrentPerform(iterations: 300) { index in
            _ = m.register(request("parallel\(index)"))
        }
        XCTAssertEqual(m.diagnostics(.cpuFast).requests, 256); m.drain(); XCTAssertEqual(source.calls.count, 1)
    }

    func testBusyIndependentFamilyCannotStarveSharedFamilyWaiter() {
        let c = Clock(), fast = Source(), process = Source(.processDetail, family: "cpu"), network = Source(.networkFast, family: "network", metrics: ["network.download-rate"])
        let m = MonitoringService(sources: [fast, process, network], clock: { c.now })
        XCTAssertTrue(m.register(request())); XCTAssertTrue(m.register(request("P", 5, source: .processDetail)))
        XCTAssertTrue(m.register(request("N", 1, source: .networkFast, metric: "network.download-rate")))
        m.drain(); fast.finish(0); network.finish(0); c.now = 6; m.drain()
        XCTAssertEqual(process.calls.count, 1); XCTAssertEqual(fast.calls.count, 1)
    }

    func testReplacementDropsPreviouslyQueuedUnrequestedMetrics() {
        let s = Source(metrics: ["cpu.usage", "gpu.usage"])
        let m = MonitoringService(sources: [s], clock: { 0 })
        XCTAssertTrue(m.register(request())); m.drain(); s.finish(0)
        XCTAssertTrue(m.register(request(metric: "gpu.usage")))
        XCTAssertNil(m.takeLatest(for: identity()))
    }

    func testTerminalLeaseSurvivesServiceReleaseAndThenReleasesSource() {
        var source: Source? = Source(); weak var observed = source
        var service: MonitoringService? = MonitoringService(sources: [source!], clock: { 0 })
        XCTAssertTrue(service!.register(request())); service!.drain()
        let terminal = source!.callbacks[0]
        service = nil; source = nil
        XCTAssertNotNil(observed)
        terminal([])
        XCTAssertNil(observed)
    }

    func testMalformedAfterSuccessAndMissingMetricPublishFailureThenRecover() {
        for kind in 0..<5 {
            let c = Clock(), s = Source(metrics: ["cpu.usage", "gpu.usage"])
            var invalid = 0, gaps = 0
            let m = MonitoringService(sources: [s], clock: { c.now }, invalidateBaseline: { _ in invalid += 1 }, recordGap: { _ in gaps += 1 })
            XCTAssertTrue(m.register(request()))
            if kind == 4 { XCTAssertTrue(m.register(request("B", metric: "gpu.usage"))) }
            func sample(_ name: String, _ value: Double) -> MetricSample { MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: .percent, state: .available(FiniteNumber(value)!), capturedAt: c.now, displayTime: Date())! }
            m.drain(); s.callbacks[0](s.calls[0].metrics.map { sample($0.rawValue, 7) }); _ = m.takeLatest(for: identity()); _ = m.takeLatest(for: identity("B"))
            c.now = 2; m.drain()
            let valid = sample("cpu.usage", 8)
            let batches = [[], [valid, valid], [sample("battery.charge", 8)], Array(repeating: valid, count: 129), [valid]]
            s.callbacks[1](batches[kind])
            XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .unavailable(kind == 3 ? .oversized : .failed))
            if kind == 4 { XCTAssertEqual(m.takeLatest(for: identity("B"))?.first?.state, .unavailable(.failed)) }
            XCTAssertEqual(invalid, 1); XCTAssertEqual(gaps, 1)
            s.callbacks[1]([]); XCTAssertNil(m.takeLatest(for: identity())); XCTAssertEqual(invalid, 1)
            c.now = 4; m.drain(); s.callbacks[2](s.calls[2].metrics.map { sample($0.rawValue, 9) })
            XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .available(FiniteNumber(9)!))
        }
    }
    /// 1.2.0 memory popover: a failed memory read publishes every memory metric in its canonical
    /// unit, the new pressure % included, so a failure frame never changes a metric's unit.
    func testMemoryFirstReadFailurePublishesCanonicalUnits() {
        let names = ["memory.used", "memory.total", "memory.pressure"]
        let c = Clock(), s = Source(.memoryFast, family: "memory", metrics: names)
        let m = MonitoringService(sources: [s], clock: { c.now })
        let metrics = names.map { MetricCatalog.standard.resolve($0)! }
        XCTAssertTrue(m.register(SamplingRequest(identity: identity(), source: .memoryFast, metrics: metrics, requestedInterval: 2)!))
        m.drain(); c.now = 11; m.drain()
        let failures = m.takeLatest(for: identity()) ?? []
        XCTAssertEqual(failures.map(\.state), Array(repeating: .unavailable(.failed), count: 3))
        let units = Dictionary(uniqueKeysWithValues: failures.map { ($0.id.rawValue, $0.unit) })
        XCTAssertEqual(units, ["memory.used": .bytes, "memory.total": .bytes, "memory.pressure": .percent])
    }
    func testFirstReadTimeoutBothOrdersPublishesOnceAndRetainsPhysicalSlot() {
        for terminalFirst in [false, true] {
            let c = Clock(), s = Source(); var invalid = 0, gaps = 0
            let m = MonitoringService(sources: [s], clock: { c.now }, invalidateBaseline: { _ in invalid += 1 }, recordGap: { _ in gaps += 1 })
            XCTAssertTrue(m.register(request())); m.drain(); c.now = 11
            if terminalFirst { s.finish(0) } else { m.drain() }
            let failure = m.takeLatest(for: identity())?.first
            XCTAssertEqual(failure?.state, .unavailable(.failed)); XCTAssertEqual(failure?.unit, .percent); XCTAssertEqual(failure?.capturedAt, 11)
            XCTAssertEqual(invalid, 1); XCTAssertEqual(gaps, 1)
            if !terminalFirst {
                for _ in 0..<5 { m.drain() }
                XCTAssertEqual(s.calls.count, 1); XCTAssertEqual(m.diagnostics(.cpuFast).status, .timedOut)
                s.finish(0)
            }
            XCTAssertNil(m.takeLatest(for: identity())); XCTAssertEqual(invalid, 1); XCTAssertEqual(gaps, 1)
            m.drain(); XCTAssertEqual(s.calls.count, 2); s.finish(0); XCTAssertEqual(m.diagnostics(.cpuFast).pending, 1)
            s.finish(1); XCTAssertEqual(m.takeLatest(for: identity())?.first?.state, .available(FiniteNumber(7)!))
        }
    }

}

/// B7 (Issue #460): a process record can stand for a group of processes.
final class ProcessRecordGroupTests: XCTestCase {
    func testARecordKeepsItsGroup() throws {
        let record = try XCTUnwrap(ProcessRecord(rawExecutableName: "Claude", cpuPercent: XCTUnwrap(FiniteNumber(80)), rssBytes: 600, pid: 3,
                                                 groupKey: "/Applications/Claude.app", kind: .app, processCount: 3))
        XCTAssertEqual(record.groupKey, "/Applications/Claude.app")
        XCTAssertEqual(record.kind, .app)
        XCTAssertEqual(record.processCount, 3)
        let plain = try XCTUnwrap(ProcessRecord(rawExecutableName: "x", cpuPercent: XCTUnwrap(FiniteNumber(1))))
        XCTAssertNil(plain.groupKey)
        XCTAssertNil(plain.kind)
        XCTAssertEqual(plain.processCount, 1)
    }

    func testARecordSumsAtLeastOneProcessAndItsKeyIsBounded() throws {
        let cpu = try XCTUnwrap(FiniteNumber(1))
        XCTAssertNil(ProcessRecord(rawExecutableName: "x", cpuPercent: cpu, processCount: 0))
        XCTAssertNil(ProcessRecord(rawExecutableName: "x", cpuPercent: cpu, processCount: -2))
        XCTAssertNil(ProcessRecord(rawExecutableName: "x", cpuPercent: cpu, groupKey: ""))
        XCTAssertNil(ProcessRecord(rawExecutableName: "x", cpuPercent: cpu, groupKey: "/" + String(repeating: "a", count: 1024)))
        XCTAssertNotNil(ProcessRecord(rawExecutableName: "x", cpuPercent: cpu, groupKey: "/" + String(repeating: "a", count: 600)),
                        "an app path longer than a label is still a valid key")
    }

    func testGroupedRecordsKeepTheDetailBounds() throws {
        let records = try (0..<5).map { i in
            try XCTUnwrap(ProcessRecord(rawExecutableName: "app\(i)", cpuPercent: XCTUnwrap(FiniteNumber(Double(i))), rssBytes: UInt64(i), pid: Int32(i),
                                        groupKey: "/Applications/A\(i).app", kind: .app, processCount: i + 1))
        }
        XCTAssertNotNil(ProcessDetail(records: records, memoryRecords: records))
        XCTAssertNil(ProcessDetail(records: records + records.prefix(1)))
    }
}

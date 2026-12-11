import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.1.1 T4a item 1: the pulse wakes only when work is due. Virtual time only:
/// no real timers, sources or clock.
final class MonitoringPulseTests: XCTestCase {
    /// Virtual timers and jobs, run in time order.
    private final class Loop {
        var now = 0.0
        private var nextID = 0
        private(set) var timers: [(id: Int, at: Double, fire: () -> Void)] = []
        private var jobs: [(at: Double, run: () -> Void)] = []
        private(set) var fires: [Double] = []
        func after(_ delay: Double, _ fire: @escaping () -> Void) -> () -> Void {
            nextID += 1; let id = nextID
            timers.append((id, now + max(0, delay), fire))
            return { [weak self] in self?.timers.removeAll { $0.id == id } }
        }
        func at(_ time: Double, _ run: @escaping () -> Void) { jobs.append((time, run)) }
        func run(until end: Double) {
            while true {
                let timer = timers.min { $0.at < $1.at }
                let job = jobs.indices.min { jobs[$0].at < jobs[$1].at }
                if let job, jobs[job].at <= end, timer.map({ jobs[job].at <= $0.at }) ?? true {
                    let next = jobs.remove(at: job); now = max(now, next.at); next.run(); continue
                }
                guard let timer, timer.at <= end else { break }
                timers.removeAll { $0.id == timer.id }
                now = max(now, timer.at); fires.append(now); timer.fire()
            }
            now = max(now, end)
        }
    }
    /// A source whose reads finish 10 ms after they start, unless it hangs.
    private final class SimSource: DetailedMonitoringSource {
        let source: SourceID
        let family: String
        let supportedMetrics: Set<MetricID>
        let supportedDetails: Set<DetailKind>
        unowned let loop: Loop
        var starts: [Double] = []
        var hang = false
        var duration = 0.01
        init(_ id: SourceID, loop: Loop) {
            let shape = FakeSource(id)
            source = id; family = shape.family; supportedMetrics = shape.supportedMetrics; supportedDetails = shape.supportedDetails
            self.loop = loop
        }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            XCTFail("Rich sources use the detailed path"); return nil
        }
        func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
            starts.append(loop.now)
            if !hang { loop.at(loop.now + duration) { [unowned self] in _ = terminal(Self.result(request, at: loop.now)) } }
            return .started(cancel: {})
        }
        static func result(_ request: RichAcquisitionRequest, at: Double) -> MonitoringResult {
            let wall = Date(timeIntervalSince1970: 1234)
            let samples = request.metrics.map { MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(20)!), capturedAt: at, displayTime: wall)! }
            let details = request.details.map { kind -> DetailSample in
                let state: DetailState<ModuleDetail>
                switch kind {
                case .cpu:
                    state = .available(.cpu(CPUDetail(userPercent: FiniteNumber(20)!, systemPercent: FiniteNumber(0)!, idlePercent: FiniteNumber(80)!,
                                                      loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!))
                case .batteryCharge:
                    state = .available(.batteryCharge(BatteryChargeDetail(presence: .present, chargePercent: FiniteNumber(50)!, charging: false)!))
                default: state = .unavailable(.failed)
                }
                return DetailSample(kind: kind, state: state, capturedAt: at, displayTime: wall, completeness: .complete)!
            }
            return MonitoringResult(samples: samples, details: details)!
        }
    }
    private final class Fixture {
        let loop = Loop()
        lazy var sources = SourceID.allCases.map { SimSource($0, loop: loop) }
        lazy var pulse = MonitoringPulse(clock: { [unowned self] in loop.now }, after: { [unowned self] in loop.after($0, $1) })
        lazy var service = MonitoringService(sources: sources, clock: { [unowned self] in loop.now },
                                             settled: { [unowned self] in pulse.settled($0) })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { [unowned self] in pulse.start($0) },
                                                 scheduleNext: { [unowned self] in pulse.schedule($0) }, clock: { [unowned self] in loop.now })
        var deliveries: [(at: Double, frames: [MonitoringDelivery])] = []
        @discardableResult func subscribe(_ categories: [ModuleCategory]) -> [UInt64] {
            categories.compactMap { category in
                runtime.subscribe(category: category) { [unowned self] in deliveries.append((loop.now, $0)) }
            }
        }
        func source(_ id: SourceID) -> SimSource { sources.first { $0.source == id }! }
        func shown(_ id: SourceID) -> [(at: Double, frame: MonitoringDelivery)] {
            deliveries.flatMap { delivery in delivery.frames.filter { $0.source == id }.map { (delivery.at, $0) } }
        }
    }
    private func isStale(_ frame: MonitoringDelivery) -> Bool {
        frame.samples.contains { if case .stale = $0.state { return true }; return false }
    }
    private func isUnavailable(_ frame: MonitoringDelivery) -> Bool {
        frame.samples.contains { if case .unavailable = $0.state { return true }; return false }
    }

    // MARK: The scheduler alone

    func testStartFiresAtOnceAndEachScheduleNeverWithinAQuarterSecond() {
        let loop = Loop(); var ticks: [Double] = []
        let pulse = MonitoringPulse(clock: { loop.now }, after: loop.after)
        let stop = pulse.start { ticks.append(loop.now) }
        loop.run(until: 0)
        XCTAssertEqual(ticks, [0], "The first pulse runs at once")
        loop.at(0.05) { pulse.schedule(0.1) }
        loop.at(0.3) { pulse.schedule(2) }
        loop.run(until: 5)
        XCTAssertEqual(ticks, [0, 0.25, 2], "Never twice within 0.25 s; then the next due time")
        stop()
        loop.at(5) { pulse.schedule(6); pulse.settled(.prompt) }
        loop.run(until: 10)
        XCTAssertEqual(ticks, [0, 0.25, 2], "A stopped pulse never fires")
        XCTAssertTrue(loop.timers.isEmpty)
    }

    func testAFinishedReadWakesAtOnceIfPromptOrItsFamilyWaitedElseInTwoAndADueFireCoversIt() {
        let loop = Loop(); var ticks: [Double] = []
        let pulse = MonitoringPulse(clock: { loop.now }, after: loop.after)
        _ = pulse.start { ticks.append(loop.now) }
        loop.run(until: 0)
        loop.at(1) { pulse.schedule(nil) }
        loop.at(1.5) { pulse.settled(.prompt) }
        loop.at(3) { pulse.schedule(30) }
        loop.at(3.1) { pulse.settled(.ordinary) }
        loop.at(10) { pulse.schedule(10.5) }
        loop.at(10.1) { pulse.settled(.ordinary) }
        loop.at(20) { pulse.schedule(20.8) }
        loop.at(20.1) { pulse.settled(.familyDue) }
        loop.at(22) { pulse.schedule(30) }
        loop.at(22.1) { pulse.settled(.familyDue) }
        loop.at(40) { pulse.schedule(40.2); pulse.settled(.prompt) }
        loop.run(until: 45)
        guard ticks.count == 7 else { return XCTFail("Expected 7 pulses, got \(ticks)") }
        XCTAssertEqual(ticks[1], 1.5, accuracy: 1e-9, "A prompt read reaches the UI at once")
        XCTAssertEqual(ticks[2], 4.85, accuracy: 1e-9, "An ordinary read reaches it within 2 s, before the 30 s due time")
        XCTAssertEqual(ticks[3], 10.5, accuracy: 1e-9, "An earlier due fire delivers it; no second wake")
        XCTAssertEqual(ticks[4], 20.8, accuracy: 1e-9, "A read that waited for its family takes a wake due within 1 s")
        XCTAssertEqual(ticks[5], 22.1, accuracy: 1e-9, "Else it starts at once")
        XCTAssertEqual(ticks[6], 40.2, accuracy: 1e-9, "A delivery within 0.25 s of a due wake waits for it: one wake")
    }

    // MARK: The runtime with the scheduler, over virtual time

    func testSteadyStateWakesDropAtLeastFourfoldAndEveryReadStaysOnTime() {
        for network in [true, false] {
            let f = Fixture()
            f.subscribe([.cpu, .gpu, .ram, .disk, .sensors, .battery] + (network ? [.network] : []))
            f.loop.run(until: 3_660)
            let steady = f.loop.fires.filter { $0 >= 60 && $0 < 3_660 }.count
            XCTAssertGreaterThan(steady, 0)
            XCTAssertLessThanOrEqual(steady, 14_400 / 4, "The 0.25 s pulse woke 14,400 times an hour (network shown: \(network))")
            var checked: [(SourceID, Double, Double)] = [(.cpuFast, 2, 0.25), (.gpuFast, 2, 0.25), (.memoryFast, 2, 0.25),
                (.sensors, 5, 0.25), (.diskFast, 2, 1.25), (.diskCapacity, 30, 1.25), (.batteryCharge, 30, 1.25)]
            if network { checked.append((.networkFast, 1, 0.25)) }
            for (id, interval, slack) in checked {
                let starts = f.source(id).starts
                XCTAssertGreaterThan(starts.count, Int(3_000 / interval), "\(id) keeps being read")
                let gaps = zip(starts, starts.dropFirst()).map { $1 - $0 }
                XCTAssertGreaterThanOrEqual(gaps.min() ?? 0, interval - 1e-9, "\(id) is never read early")
                XCTAssertLessThanOrEqual(gaps.max() ?? .infinity, interval + slack + 1e-9, "\(id) is read on time")
            }
            XCTAssertFalse(f.deliveries.contains { $0.frames.contains(where: isStale) }, "No shown reading goes stale")
        }
    }

    func testFinishedReadsReachTheUIPromptlyOrWithinTwoSeconds() {
        let f = Fixture()
        f.subscribe([.sensors])
        f.loop.at(7.5) { f.runtime.readNow(.sensors) }
        f.loop.run(until: 12)
        XCTAssertEqual(f.source(.sensors).starts, [0, 5, 7.5], "Read at launch, at 5 s, and when asked at 7.5 s")
        let shown = f.shown(.sensors).map(\.at)
        for (finished, limit) in [(0.01, 0.3), (5.01, 2.0), (7.51, 0.3)] {
            XCTAssertTrue(shown.contains { $0 >= finished && $0 <= finished + limit + 1e-9 },
                          "The read finished at \(finished) is shown within \(limit) s: \(shown)")
        }
    }

    func testASlowPeriodicReadIsStillShownWithinTwoSeconds() {
        let f = Fixture()
        f.subscribe([.sensors])
        f.loop.at(4) { f.source(.sensors).duration = 2.8 }
        f.loop.run(until: 12)
        XCTAssertEqual(f.source(.sensors).starts.prefix(2), [0, 5])
        let shown = f.shown(.sensors).filter { $0.frame.samples.first?.capturedAt == 7.8 }.map(\.at)
        XCTAssertTrue(shown.contains { $0 >= 7.8 && $0 <= 9.8 + 1e-9 },
                      "The read that finished at 7.8 s is shown by 9.8 s, not held for the 10 s read: \(shown)")
    }

    func testStaleMarksAndTimeoutsArriveOnTimeWithNothingElseDue() {
        let f = Fixture()
        f.subscribe([.sensors])
        f.loop.at(1) { f.source(.sensors).hang = true }
        f.loop.run(until: 30)
        let stale = f.shown(.sensors).first { isStale($0.frame) }?.at
        let failed = f.shown(.sensors).first { isUnavailable($0.frame) }?.at
        XCTAssertNotNil(stale); XCTAssertNotNil(failed)
        XCTAssertEqual(stale ?? 0, 10.01, accuracy: 0.26, "The reading captured at 0.01 is marked stale after 10 s")
        XCTAssertEqual(failed ?? 0, 15, accuracy: 0.26, "The read that started at 5 s times out at 15 s")
        XCTAssertLessThan(f.loop.fires.count, 12, "A hung read does not make the pulse spin")
    }

    func testANewSubscriptionAndARefreshAreReadAtOnce() throws {
        let f = Fixture()
        let token = try XCTUnwrap(f.subscribe([.sensors]).first)
        f.loop.at(7.3) { f.subscribe([.gpu]) }
        f.loop.at(8.1) { f.runtime.refresh(token) }
        f.loop.run(until: 9)
        XCTAssertEqual(f.source(.gpuFast).starts.first ?? -1, 7.3, accuracy: 0.26, "A new subscription is read at once, not at the next sensors read")
        XCTAssertEqual(f.source(.sensors).starts.count, 3, "Read at 0 and 5 s, then on refresh")
        XCTAssertEqual(f.source(.sensors).starts.last ?? -1, 8.1, accuracy: 0.26, "A refresh is read at once")
    }

    func testADelayedDetailReopenIsReadAtItsOwnDeadline() throws {
        let f = Fixture()
        let token = try XCTUnwrap(f.subscribe([.cpu]).first)
        f.loop.at(1.5) { f.runtime.setMenuOpen(token, open: true) }
        f.loop.at(2.5) { f.runtime.setMenuOpen(token, open: false) }
        f.loop.at(3) { f.runtime.setMenuOpen(token, open: true) }
        f.loop.run(until: 14) // Issue #429: the process list's minimum is 10 s.
        let starts = f.source(.processDetail).starts
        XCTAssertEqual(starts.count, 2, "Read when the menu opens, then once the 10 s minimum has passed")
        XCTAssertEqual(starts.first ?? -1, 1.5, accuracy: 0.26, "Read soon after the menu opens")
        let reopen = starts.count > 1 ? starts[1] - starts[0] : 0
        XCTAssertGreaterThanOrEqual(reopen, 10 - 1e-9, "Not before its 10 s minimum")
        XCTAssertLessThanOrEqual(reopen, 10.26, "Not held until the next CPU read at an even second")
    }
}

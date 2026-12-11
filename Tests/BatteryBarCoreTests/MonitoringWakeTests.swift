import Foundation
import XCTest
@testable import BatteryBarCore

/// 1.1.1 T4a item 1: Core says when `drain()` next has work and when a finished
/// read needs a prompt wake. Synthetic sources and clock only.
final class MonitoringWakeTests: XCTestCase {
    private typealias Source = MonitoringTests.Source
    private final class Clock { var now = 0.0 }
    private func identity(_ name: String = "A") -> SubscriptionIdentity { SubscriptionIdentity(consumer: name, incarnation: 1)! }
    private func request(_ name: String = "A", _ interval: Double = 2, source: SourceID = .cpuFast, metric: String = "cpu.usage") -> SamplingRequest {
        SamplingRequest(identity: identity(name), source: source, metrics: [MetricCatalog.standard.resolve(metric)!], requestedInterval: interval)!
    }
    private func memory(family: String) -> Source { Source(.memoryFast, family: family, metrics: ["memory.used"]) }

    func testNextWakeIsNilWithoutDemandAndNowBeforeTheFirstRead() {
        let c = Clock(), s = Source(); c.now = 3
        let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertNil(m.nextWake(), "Nothing is demanded, so nothing is due")
        XCTAssertTrue(m.register(request()))
        XCTAssertEqual(m.nextWake(), 3, "A source never read is due now")
    }

    func testNextWakeIsTheDeadlineOfARunningReadAndThenAfterItFinishes() {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain()
        XCTAssertEqual(m.nextWake(), 2, "A running read that finishes in time is read again at its deadline")
        c.now = 0.5; s.finish(0)
        XCTAssertEqual(m.nextWake(), 2)
        c.now = 2; m.drain(); XCTAssertEqual(s.calls.count, 2)
        c.now = 4.5; m.drain()
        XCTAssertEqual(m.nextWake(), 12, "A read still running past its deadline wakes only for its 10 s timeout")
        c.now = 12; m.drain()
        XCTAssertEqual(m.diagnostics(.cpuFast).status, .timedOut)
        XCTAssertNotEqual(m.nextWake().map { $0 <= 12 }, true, "A timed-out read asks for no more wakes")
    }

    func testNextWakeGathersDeadlinesWithinAQuarterSecondIntoOne() {
        for (offset, expected) in [(0.2, 2.2), (0.4, 2.0)] {
            let c = Clock(), cpu = Source(), mem = memory(family: "memory")
            let m = MonitoringService(sources: [cpu, mem], clock: { c.now })
            XCTAssertTrue(m.register(request())); m.drain(); cpu.finish(0)
            c.now = offset
            XCTAssertTrue(m.register(request("B", source: .memoryFast, metric: "memory.used"))); m.drain(); mem.finish(0)
            XCTAssertEqual(m.nextWake() ?? -1, expected, accuracy: 1e-9, "Deadlines 2.0 and \(2 + offset)")
        }
    }

    func testNextWakeLeavesAFamilyMemberBlockedByARunningReadToTheSettle() {
        let c = Clock(), cpu = Source(), mem = memory(family: "cpu")
        var settles: [MonitoringSettle] = []
        let m = MonitoringService(sources: [cpu, mem], clock: { c.now }, settled: { settles.append($0) })
        XCTAssertTrue(m.register(request()))
        XCTAssertTrue(m.register(request("B", source: .memoryFast, metric: "memory.used")))
        m.drain()
        XCTAssertEqual(cpu.calls.count + mem.calls.count, 1, "One read per family at a time")
        XCTAssertEqual(m.nextWake(), 2, "The waiting member is not reported while its family is busy")
        c.now = 0.1
        if cpu.calls.isEmpty { mem.finish(0) } else { cpu.finish(0) }
        XCTAssertEqual(settles, [.prompt], "A first read finished, and a first read of its family now waits")
        XCTAssertEqual(m.nextWake(), 0.1, "The waiting member is due now")
        m.drain(); c.now = 0.2
        if mem.calls.isEmpty { cpu.finish(0) } else { mem.finish(0) }
        XCTAssertEqual(settles.last, .prompt, "The second member's own first read")
        c.now = 2.1; m.drain(); c.now = 2.2
        XCTAssertEqual(cpu.calls.count + mem.calls.count, 3, "Both are due at 2.1; one runs")
        if cpu.calls.count == 2 { cpu.finish(1) } else { mem.finish(1) }
        XCTAssertEqual(settles.last, .familyDue, "The other periodic member is due and waited")
    }

    func testNextWakeIncludesWhenAShownReadingTurnsStale() throws {
        let c = Clock(), s = Source(); let m = MonitoringService(sources: [s], clock: { c.now })
        XCTAssertTrue(m.register(request())); m.drain(); s.finish(0)
        _ = m.takeLatest(for: identity())
        c.now = 2; m.drain(); XCTAssertEqual(s.calls.count, 2)
        c.now = 3
        XCTAssertEqual(m.nextWake(), 4, "The running read's own deadline comes first")
        c.now = 4; m.drain()
        let wake = try XCTUnwrap(m.nextWake())
        XCTAssertGreaterThan(wake, 4, "Stale only after twice the interval")
        XCTAssertLessThan(wake, 4.001, "The reading captured at 0 turns stale at 4, before the 12 s timeout")
        c.now = wake; m.drain()
        guard case .stale = m.takeLatest(for: identity())?.first?.state else { return XCTFail("Marked stale at its wake") }
        XCTAssertEqual(m.nextWake(), 12, "A reading already marked stale asks for no more wakes")
    }

    func testSettleIsPromptOnlyForFirstForcedAndOverrunReads() {
        let c = Clock(), s = Source()
        var settles: [MonitoringSettle] = []
        let m = MonitoringService(sources: [s], clock: { c.now }, settled: { settles.append($0) })
        XCTAssertTrue(m.register(request())); m.drain(); c.now = 0.1; s.finish(0)
        c.now = 2; m.drain(); c.now = 2.1; s.finish(1)
        m.refresh(.cpuFast); m.drain(); c.now = 2.2; s.finish(2)
        c.now = 4.2; m.drain(); c.now = 6.5; s.finish(3)
        XCTAssertEqual(settles, [.prompt, .ordinary, .prompt, .prompt], "First, periodic, forced, then a read that overran its 6.2 deadline")
    }
}

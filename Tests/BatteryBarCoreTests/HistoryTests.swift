import XCTest
@testable import BatteryBarCore

final class HistoryTests: XCTestCase {
    private let cpu = MetricCatalog.standard.resolve("cpu.usage")!
    private let gpu = MetricCatalog.standard.resolve("gpu.usage")!
    private func sample(_ at: Double, id: MetricID? = nil, state: SampleState = .available(FiniteNumber(0)!), unit: MetricUnit = .percent, wall: Double = 1234) -> MetricSample {
        MetricSample(id: id ?? cpu, unit: unit, state: state, capturedAt: at, displayTime: Date(timeIntervalSince1970: wall))!
    }
    private func value(_ sample: MetricSample, _ segment: UInt64 = 0) -> HistoryObservation {
        .init(at: sample.capturedAt, segment: segment, content: .value(sample))
    }
    private func gap(_ at: Double, _ reason: HistoryGap, _ segment: UInt64) -> HistoryObservation {
        .init(at: at, segment: segment, content: .gap(reason))
    }
    private func all(_ h: HistoryBuffer, _ now: Double, id: MetricID? = nil) -> [HistoryObservation] {
        h.observations(for: id ?? cpu, window: .fiveMinutes, now: now)
    }
    func testAvailableZeroAndOriginalWallTimesAreRetainedWithoutWallOrdering() {
        let h = HistoryBuffer(); let a = sample(0, wall: 9999); let b = sample(1, wall: 1)
        XCTAssertEqual(h.append(a, now: 0, effectiveInterval: 2), .accepted)
        XCTAssertEqual(h.append(b, now: 1, effectiveInterval: 2), .accepted)
        XCTAssertEqual(all(h, 1), [value(a), value(b)])
        XCTAssertEqual(h.metricCount, 1); XCTAssertEqual(h.observationCount, 2)
    }
    func testExactDuplicateIsIgnoredAndConflictOlderFutureAndUnitChangeDoNotReplace() {
        let h = HistoryBuffer(); let a = sample(10)
        XCTAssertEqual(h.append(a, now: 10, effectiveInterval: 2), .accepted)
        XCTAssertEqual(h.append(a, now: 10, effectiveInterval: 2), .ignored)
        for invalid in [sample(10, state: .available(FiniteNumber(99)!)), sample(9), sample(11), sample(10, unit: .count)] {
            XCTAssertEqual(h.append(invalid, now: 10, effectiveInterval: 2), .rejected)
        }
        XCTAssertEqual(h.append(sample(11, unit: .count), now: 11, effectiveInterval: 2), .rejected, "A newer capture still cannot change retained units")
        XCTAssertEqual(all(h, 11), [value(a)])
    }
    func testInvalidClockIntervalAndUnknownCatalogIDCannotMutateRetainedHistory() {
        let h = HistoryBuffer(); let a = sample(10)
        XCTAssertEqual(h.append(a, now: 10, effectiveInterval: 2), .accepted)
        for now in [-1, .nan, .infinity, 9] {
            XCTAssertEqual(h.append(sample(10), now: now, effectiveInterval: 2), .rejected)
            h.prune(now: now)
            XCTAssertEqual(h.observations(for: cpu, window: .fiveMinutes, now: now), [])
        }
        for interval in [0, -1, .nan, .infinity] {
            XCTAssertEqual(h.append(sample(10), now: 10, effectiveInterval: interval), .rejected)
        }
        let foreign = MetricCatalog(rawValues: ["foreign.metric"])!.allIDs[0]
        XCTAssertEqual(h.append(sample(10, id: foreign), now: 10, effectiveInterval: 2), .rejected)
        XCTAssertEqual(all(h, 10), [value(a)])
        XCTAssertEqual(h.metricCount, 1)
    }
    func testMeasuringAndEveryUnavailableReasonAreExplicitGapsAndAdvanceSegments() {
        let h = HistoryBuffer(); let a = sample(0)
        h.append(a, now: 0, effectiveInterval: 2)
        var expected = [value(a)]
        let states: [(SampleState, HistoryGap)] = [(.measuring,.measuring)] +
            [UnavailableReason.unsupported,.noBattery,.baselineRequired,.nonFinite,.missingSource,.failed,.cancelled,.oversized].map { (.unavailable($0), .unavailable($0)) }
        for (i, pair) in states.enumerated() {
            let at = Double(i+1)
            XCTAssertEqual(h.append(sample(at, state: pair.0), now: at, effectiveInterval: 2), .accepted)
            expected.append(gap(at, pair.1, UInt64(i+1)))
        }
        let b = sample(10); h.append(b, now: 10, effectiveInterval: 2)
        expected.append(value(b, 9))
        XCTAssertEqual(all(h, 10), expected)
    }
    func testMissingCadenceCreatesOneOrderedGapAndQueriesNeverInventBaselines() {
        let h = HistoryBuffer(); let a = sample(0); let b = sample(6)
        h.append(a, now: 0, effectiveInterval: 2)
        XCTAssertEqual(h.append(b, now: 6, effectiveInterval: 2), .accepted)
        XCTAssertEqual(all(h, 6), [value(a), gap(4,.missing,1), value(b,1)])
        XCTAssertEqual(h.observations(for: cpu, window: .oneMinute, now: 65), [value(b,1)], "No carried-in value or gap before the inclusive query boundary")
    }
    func testStaleProjectionAddsGapAtObservationTimeOnceAndRejectsSupersededProjection() {
        let h = HistoryBuffer(); let a = sample(0); let b = sample(6)
        h.append(a, now: 0, effectiveInterval: 2)
        XCTAssertEqual(h.append(a.markingStale(), now: 5, effectiveInterval: 2), .accepted)
        XCTAssertEqual(h.append(a.markingStale(), now: 5, effectiveInterval: 2), .ignored)
        XCTAssertEqual(all(h, 5), [value(a), gap(5,.stale,1)])
        XCTAssertEqual(h.append(sample(4), now: 5, effectiveInterval: 2), .rejected, "Capture before latest audited gap is permitted bounded rejection")
        XCTAssertEqual(h.append(b, now: 6, effectiveInterval: 2), .accepted)
        XCTAssertEqual(h.append(a.markingStale(), now: 6, effectiveInterval: 2), .rejected)
        let expected = [value(a), gap(5,.stale,1), value(b,1)]
        let actual = all(h, 6)
        XCTAssertEqual(actual, expected, "Stale gap supersedes computed missing boundary 4")
        XCTAssertEqual(actual.map(\.at), [0,5,6])
        XCTAssertEqual(actual.map(\.segment), [0,1,1], "One gap, one segment advance")
    }
    func testWakeGapSupersedesEarlierCalculatedMissingBoundaryWithoutSecondAdvance() {
        let h = HistoryBuffer(); let a = sample(0); let b = sample(6)
        h.append(a, now: 0, effectiveInterval: 2)
        XCTAssertEqual(h.wake(epoch: 7, at: 5), .accepted)
        XCTAssertEqual(h.wake(epoch: 7, at: 5), .ignored)
        XCTAssertEqual(h.wake(epoch: 6, at: 5), .ignored)
        XCTAssertEqual(h.append(b, now: 6, effectiveInterval: 2), .accepted)
        let actual = all(h, 6)
        XCTAssertEqual(actual, [value(a), gap(5,.sleep,1), value(b,1)])
        XCTAssertEqual(actual.map(\.at), [0,5,6])
        XCTAssertEqual(actual.map(\.segment), [0,1,1])
    }
    func testWakeBoundaryRejectsLateAndNewMetricPrewakeSamplesAndOrdersEqualTimeFresh() {
        let h = HistoryBuffer(); let a = sample(0); let b = sample(5)
        h.append(a, now: 0, effectiveInterval: 2); h.wake(epoch: 1, at: 5)
        XCTAssertEqual(h.append(sample(4), now: 5, effectiveInterval: 2), .rejected)
        XCTAssertEqual(h.append(a.markingStale(), now: 5, effectiveInterval: 2), .rejected)
        XCTAssertEqual(h.append(sample(4,id:gpu), now: 5, effectiveInterval: 2), .rejected)
        XCTAssertEqual(h.append(b, now: 5, effectiveInterval: 2), .accepted)
        let newMetric = sample(5,id:gpu)
        XCTAssertEqual(h.append(newMetric, now: 5, effectiveInterval: 2), .accepted)
        XCTAssertEqual(all(h,5), [value(a),gap(5,.sleep,1),value(b,1)])
        XCTAssertEqual(all(h,5,id:gpu).map(\.content), [.value(newMetric)])
        XCTAssertEqual(h.wake(epoch: 2, at: 4), .rejected)
        XCTAssertEqual(h.wake(epoch: 2, at: .nan), .rejected)
        XCTAssertEqual(h.wake(epoch: 2, at: 6), .accepted, "Rejected wake must not consume epoch")
        XCTAssertEqual(all(h,6), [value(a),gap(5,.sleep,1),value(b,1),gap(6,.sleep,2)])
    }
    func testInclusiveMinuteAndFiveMinuteRetentionAndIdleQueryExpiry() {
        let h = HistoryBuffer(); let times: [Double] = [0,239,240,300]
        let samples = times.map { sample($0) }
        samples.forEach { h.append($0, now: $0.capturedAt, effectiveInterval: 150) }
        XCTAssertEqual(h.observations(for: cpu, window: .oneMinute, now: 300), [value(samples[2]),value(samples[3])])
        XCTAssertEqual(all(h,300), samples.map { value($0) })
        XCTAssertEqual(all(h,300.01), Array(samples.dropFirst()).map { value($0) })
        XCTAssertEqual(h.observationCount,3)
        XCTAssertEqual(all(h,601), [])
        XCTAssertEqual(h.observationCount,0); XCTAssertEqual(h.metricCount,0)
    }
    func testExplicitAdvancePrunesAllMetricsAndRejectsOverAgeCapture() {
        let h = HistoryBuffer(); h.append(sample(0),now:0,effectiveInterval:2)
        h.append(sample(0,id:gpu),now:0,effectiveInterval:2)
        XCTAssertEqual(h.metricCount,2)
        h.prune(now:301)
        XCTAssertEqual(h.metricCount,0); XCTAssertEqual(h.observationCount,0)
        XCTAssertEqual(h.append(sample(0),now:301,effectiveInterval:2),.rejected)
        let b = sample(301); XCTAssertEqual(h.append(b,now:301,effectiveInterval:2),.accepted)
        XCTAssertEqual(all(h,301),[value(b)])
    }
    func testThreeHundredObservationBoundIncludesGapsAndTrimsOldestFirst() {
        let h = HistoryBuffer()
        let samples = (0..<300).map { sample(Double($0)) }
        samples.forEach { h.append($0, now:$0.capturedAt, effectiveInterval:2) }
        h.append(sample(300,state:.measuring),now:300,effectiveInterval:2)
        let expected = Array(samples.dropFirst()).map { value($0) } + [gap(300,.measuring,1)]
        XCTAssertEqual(all(h,300),expected)
        XCTAssertEqual(h.observationCount,300)
    }
    func testMetricAndAggregateHardLimitsAndExpiredRecordsReleaseCapacity() {
        let catalog = MetricCatalog(rawValues: (0..<129).map { "test.m\($0)" })!
        let ids = catalog.allIDs; let h = HistoryBuffer(catalog:catalog)
        var accepted = 0
        for time in 0..<300 {
            for id in ids.prefix(128) {
                if h.append(sample(Double(time),id:id),now:Double(time),effectiveInterval:2) == .accepted { accepted += 1 }
            }
        }
        XCTAssertEqual(accepted,38400)
        XCTAssertEqual(h.metricCount,128); XCTAssertEqual(h.observationCount,38400)
        XCTAssertEqual(h.append(sample(299,id:ids[128]),now:299,effectiveInterval:2),.rejected)
        XCTAssertEqual(h.metricCount,128); XCTAssertEqual(h.observationCount,38400)
        XCTAssertEqual(all(h,299,id:ids[0]),(0..<300).map { value(sample(Double($0),id:ids[0])) })
        h.prune(now:600)
        XCTAssertEqual(h.metricCount,0); XCTAssertEqual(h.observationCount,0)
        let fresh = sample(600,id:ids[128])
        XCTAssertEqual(h.append(fresh,now:600,effectiveInterval:2),.accepted)
        XCTAssertEqual(all(h,600,id:ids[128]),[value(fresh)])
    }
    func testLongSleepPrunesExpiredValuesAndDoesNotFabricateCatchUpSamples() {
        let h = HistoryBuffer(); h.append(sample(0),now:0,effectiveInterval:2)
        XCTAssertEqual(h.wake(epoch:1,at:1000),.accepted)
        XCTAssertEqual(all(h,1000),[])
        XCTAssertEqual(h.metricCount,0)
        let fresh = sample(1000)
        XCTAssertEqual(h.append(fresh,now:1000,effectiveInterval:2),.accepted)
        XCTAssertEqual(all(h,1000).map(\.content),[.value(fresh)])
        XCTAssertEqual(h.observationCount,1)
    }
    func testHugeFiniteIntervalDoesNotOverflowIntoMissingGap() {
        let h = HistoryBuffer(); let a = sample(0); let b = sample(1)
        h.append(a,now:0,effectiveInterval:Double.greatestFiniteMagnitude)
        h.append(b,now:1,effectiveInterval:Double.greatestFiniteMagnitude)
        XCTAssertEqual(all(h,1),[value(a),value(b)])
    }
}

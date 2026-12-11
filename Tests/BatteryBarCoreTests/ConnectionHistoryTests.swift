import XCTest
@testable import BatteryBarCore

final class ConnectionHistoryPolicyTests: XCTestCase {
    func testTrustedClockPrunesOlderThanThirtyDaysAndFutureRowCannotPrunePeers() throws {
        let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory()
        h.observe(.available,wall:t,monotonic:0);h.end(.stopped,wall:t.addingTimeInterval(1),monotonic:1)
        // Load keeps every row; expiry is a view until ten consistent minutes prune it.
        var expired=try ConnectionHistory.decode(h.encoded(),now:t.addingTimeInterval(31*86400))
        XCTAssertEqual(expired.records.map(\.id),h.records.map(\.id));XCTAssertTrue(expired.visible(now:t.addingTimeInterval(31*86400)).isEmpty)
        expired.recoverInterrupted();expired.observe(.available,wall:t.addingTimeInterval(31*86400),monotonic:0)
        XCTAssertEqual(expired.records.count,3)
        expired.observe(.available,wall:t.addingTimeInterval(31*86400+600),monotonic:600)
        XCTAssertEqual(expired.records.count,1);XCTAssertEqual(expired.records.first?.startWall,t.addingTimeInterval(31*86400))
        var object=try XCTUnwrap(JSONSerialization.jsonObject(with:h.encoded()) as? [String:Any])
        var rows=try XCTUnwrap(object["records"] as? [[String:Any]])
        var future=rows[0];future["id"]=UUID().uuidString;future["startWall"]=t.addingTimeInterval(40*86400).timeIntervalSinceReferenceDate
        future.removeValue(forKey:"endWall");future.removeValue(forKey:"observedDurationSeconds");rows.append(future);object["records"]=rows
        let loaded=try ConnectionHistory.decode(JSONSerialization.data(withJSONObject:object),now:t.addingTimeInterval(86400))
        XCTAssertTrue(loaded.records.contains {$0.id == h.records[0].id});XCTAssertEqual(loaded.visible(now:t.addingTimeInterval(86400)).count,2)
    }
    func testLaunchWithWrongClockWhileRecordingThenCorrectionKeepsOldAndNewRows() throws {
        let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory();h.observe(.available,wall:t,monotonic:0)
        let old=try XCTUnwrap(h.records.first).id
        h=try ConnectionHistory.decode(h.encoded(),now:t.addingTimeInterval(40*86400));h.recoverInterrupted()
        // Observations under the wrong launch clock are recorded (no quarantine blocks
        // recording) and nothing is deleted inside the ten-minute trust window.
        h.observe(.unavailable,wall:t.addingTimeInterval(40*86400),monotonic:0)
        h.observe(.available,wall:t.addingTimeInterval(40*86400+1),monotonic:1)
        XCTAssertEqual(h.records.count,3);XCTAssertEqual(h.records.first?.id,old)
        // The correction is a detected jump: it closes the open row and is not stamped.
        h.observe(.available,wall:t.addingTimeInterval(86400),monotonic:2)
        XCTAssertEqual(h.records.count,3);XCTAssertEqual(h.records.last?.endReason,.clockChanged)
        // Fresh baseline: the next consistent corrected-time event is recorded.
        h.observe(.unavailable,wall:t.addingTimeInterval(86460),monotonic:62)
        XCTAssertTrue(h.records.contains {$0.id == old});XCTAssertEqual(h.records.count,4)
        let fresh=try XCTUnwrap(h.records.last);XCTAssertEqual(fresh.startWall,t.addingTimeInterval(86460));XCTAssertFalse(fresh.startKnown)
        XCTAssertEqual(h.visible(now:t.addingTimeInterval(86460)).map(\.id),[old,fresh.id])
    }
    func testVisibleHidesExpiredAndFutureRowsAndCountsOnlyVisibleRows() throws {
        let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory()
        h.observe(.available,wall:t,monotonic:0);h.observe(.unavailable,wall:t.addingTimeInterval(1),monotonic:1)
        h.observe(.available,wall:t.addingTimeInterval(6),monotonic:6);h.observe(.unavailable,wall:t.addingTimeInterval(400),monotonic:400)
        let loaded=try ConnectionHistory.decode(h.encoded(),now:t.addingTimeInterval(40*86400))
        XCTAssertEqual(loaded.records.map(\.id),h.records.map(\.id),"load never drops expired rows")
        XCTAssertTrue(loaded.visible(now:t.addingTimeInterval(40*86400)).isEmpty)
        XCTAssertEqual(loaded.interruptionCount(now:t.addingTimeInterval(40*86400)),0)
        XCTAssertEqual(loaded.observedInterruptionSeconds(now:t.addingTimeInterval(40*86400)),0)
        XCTAssertEqual(loaded.visible(now:t.addingTimeInterval(86400)).count,4)
        XCTAssertEqual(loaded.interruptionCount(now:t.addingTimeInterval(86400)),2)
        // A row more than 5 minutes after `now` is hidden, never deleted.
        XCTAssertEqual(loaded.visible(now:t.addingTimeInterval(7)).map(\.id),Array(h.records.prefix(3)).map(\.id))
        XCTAssertEqual(loaded.interruptionCount(now:t.addingTimeInterval(7)),1)
    }
    func testPruneTicksBuildTrustAndDeleteOnlyAfterTenConsistentMinutes() throws {
        let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory()
        h.observe(.available,wall:t,monotonic:0);h.end(.stopped,wall:t.addingTimeInterval(1),monotonic:1)
        let ids=h.records.map(\.id)
        var loaded=try ConnectionHistory.decode(h.encoded(),now:t.addingTimeInterval(2));loaded.recoverInterrupted()
        loaded.prune(now:t.addingTimeInterval(40*86400),monotonic:5)
        XCTAssertEqual(loaded.records.map(\.id),ids,"launch tick only starts the trust run")
        loaded.observe(.available,wall:t.addingTimeInterval(40*86400),monotonic:5)
        XCTAssertEqual(Array(loaded.records.prefix(2)).map(\.id),ids,"first observation never prunes")
        loaded.prune(now:t.addingTimeInterval(40*86400+599),monotonic:604)
        XCTAssertEqual(Array(loaded.records.prefix(2)).map(\.id),ids,"599 consistent seconds are not trusted yet")
        loaded.prune(now:t.addingTimeInterval(80*86400),monotonic:605)
        XCTAssertEqual(Array(loaded.records.prefix(2)).map(\.id),ids,"jump: no deletion, the run restarts")
        loaded.prune(now:t.addingTimeInterval(40*86400+700),monotonic:700)
        XCTAssertEqual(Array(loaded.records.prefix(2)).map(\.id),ids,"jump back: still a fresh run")
        loaded.prune(now:t.addingTimeInterval(40*86400+1300),monotonic:1300)
        XCTAssertEqual(loaded.records.count,1,"ten consistent minutes prune the genuinely expired rows")
        XCTAssertEqual(loaded.records.first?.startWall,t.addingTimeInterval(40*86400))
    }
    func testSleepGapNeverCountsTowardTheTrustRun() throws {
        let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory()
        h.observe(.available,wall:t,monotonic:0);h.end(.stopped,wall:t.addingTimeInterval(1),monotonic:1)
        var loaded=try ConnectionHistory.decode(h.encoded(),now:t.addingTimeInterval(40*86400));loaded.recoverInterrupted()
        let start=t.addingTimeInterval(40*86400)
        loaded.prune(now:start,monotonic:1000);loaded.prune(now:start.addingTimeInterval(300),monotonic:1300)
        // Asleep for an hour: wall time moves, uptime does not. That gap is never trusted time.
        loaded.prune(now:start.addingTimeInterval(3900),monotonic:1300)
        loaded.prune(now:start.addingTimeInterval(4499),monotonic:1899)
        XCTAssertEqual(loaded.records.count,2,"599 s after waking is not a trusted run")
        loaded.prune(now:start.addingTimeInterval(4500),monotonic:1900)
        XCTAssertTrue(loaded.records.isEmpty,"prune ticks alone, without recording, delete expired rows")
    }
    func testFirstObservationAfterLoadingAFullHistoryKeepsTheCap() throws {
        let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory()
        for i in 0..<999 { h.observe(i % 2 == 0 ? .available : .unavailable,wall:t.addingTimeInterval(Double(i)),monotonic:Double(i)) }
        h.end(.stopped,wall:t.addingTimeInterval(999),monotonic:999);XCTAssertEqual(h.records.count,1000)
        var loaded=try ConnectionHistory.decode(h.encoded(),now:t.addingTimeInterval(2000));loaded.recoverInterrupted()
        loaded.observe(.available,wall:t.addingTimeInterval(2000),monotonic:5000)
        XCTAssertEqual(loaded.records.count,1000,"the cap holds after every append, trusted or not")
        XCTAssertEqual(loaded.records.first?.id,h.records[1].id);XCTAssertEqual(loaded.records.last?.startWall,t.addingTimeInterval(2000))
        XCTAssertTrue(loaded.truncated)
    }
    func testDetectedObserveAndEndClockJumpsNeverAppendJumpStampedRows() {
        for ending in [false,true] {
            let t=Date(timeIntervalSince1970:100);var h=ConnectionHistory();h.observe(.available,wall:t,monotonic:0)
            if ending { h.end(.sleep,wall:t.addingTimeInterval(40*86400),monotonic:1) }
            else { h.observe(.unavailable,wall:t.addingTimeInterval(40*86400),monotonic:1) }
            h.prune(now:t.addingTimeInterval(40*86400),monotonic:2);XCTAssertEqual(h.records.count,1)
            XCTAssertEqual(h.records.first?.endReason,.clockChanged);XCTAssertEqual(h.records.first?.startWall,t)
            // The corrected time is itself a jump from the new baseline: not stamped,
            // then the next consistent event records again.
            h.observe(.available,wall:t.addingTimeInterval(86400),monotonic:2);XCTAssertEqual(h.records.count,1)
            h.observe(.available,wall:t.addingTimeInterval(86401),monotonic:3);XCTAssertEqual(h.records.count,2)
        }
    }

    func testCleanStopReasonsSurviveRecoveryWithoutUnexpectedGap() throws {
        for reason in [ConnectionEndReason.recordingOff,.stopped,.sleep] {
            var h=ConnectionHistory();let time=Date(timeIntervalSince1970:100);h.observe(.available,wall:time,monotonic:0);h.end(reason,wall:time.addingTimeInterval(2),monotonic:2)
            h=try ConnectionHistory.decode(h.encoded(),now:time);h.recoverInterrupted()
            XCTAssertEqual(h.records.last?.endReason,reason);XCTAssertFalse(h.records.contains{$0.endReason == .unknown})
        }
    }

    func testWrongFutureClockThenCorrectClockPreservesStoredEntries() throws {
        let time=Date(timeIntervalSince1970:100);var history=ConnectionHistory();history.observe(.available,wall:time,monotonic:0)
        let future=try ConnectionHistory.decode(history.encoded(),now:time.addingTimeInterval(40*86400))
        let restored=try ConnectionHistory.decode(future.encoded(),now:time.addingTimeInterval(86400))
        XCTAssertEqual(restored.records.map(\.id),history.records.map(\.id))
    }

    func testClockJumpAtSleepDoesNotFinalizeConfidentDuration() {
        var h = ConnectionHistory(); let t = Date(timeIntervalSince1970: 100)
        h.observe(.unavailable, wall: t, monotonic: 0)
        h.end(.sleep, wall: t.addingTimeInterval(500), monotonic: 5)
        XCTAssertEqual(h.records.first?.endReason, .clockChanged)
        XCTAssertNil(h.records.first?.observedDurationSeconds)
    }
    func testTransitionsDeduplicateAndOnlyObservedLossCounts() {
        var history = ConnectionHistory(); let t = Date(timeIntervalSince1970: 100)
        history.observe(.available,wall:t,monotonic:0)
        history.observe(.available,wall:t.addingTimeInterval(1),monotonic:1)
        history.observe(.unavailable,wall:t.addingTimeInterval(2),monotonic:2)
        history.observe(.available,wall:t.addingTimeInterval(7),monotonic:7)
        XCTAssertEqual(history.records.count,3); XCTAssertEqual(history.interruptionCount(now:t.addingTimeInterval(7)),1)
        XCTAssertEqual(history.observedInterruptionSeconds(now:t.addingTimeInterval(7)),5)
        XCTAssertEqual(history.records.dropFirst().first?.endReason,.restored)
    }
    func testInitialDisconnectConnectionNeededAndSleepAreUnknownCoverage() {
        var h = ConnectionHistory(); let t=Date(timeIntervalSince1970:100)
        h.observe(.unavailable,wall:t,monotonic:0)
        h.end(.sleep,wall:t.addingTimeInterval(5),monotonic:5)
        h.observe(.connectionNeeded,wall:t.addingTimeInterval(100),monotonic:100)
        h.observe(.unavailable,wall:t.addingTimeInterval(101),monotonic:101)
        XCTAssertEqual(h.interruptionCount(now:t.addingTimeInterval(101)),0)
        XCTAssertTrue(h.records.contains { $0.state == .unknown && $0.observedDurationSeconds == nil })
        XCTAssertTrue(h.records.allSatisfy { $0.observedDurationSeconds == nil || $0.observedDurationSeconds! >= 0 })
    }
    func testClockJumpAndRestartNeverInventElapsedDowntime() throws {
        var h = ConnectionHistory(); let t=Date(timeIntervalSince1970:100)
        h.observe(.available,wall:t,monotonic:0); h.observe(.unavailable,wall:t.addingTimeInterval(1),monotonic:1)
        h.observe(.unavailable,wall:t.addingTimeInterval(-500),monotonic:2)
        XCTAssertTrue(h.records.contains { $0.endReason == .clockChanged && $0.observedDurationSeconds == nil })
        var loaded = try ConnectionHistory.decode(h.encoded(),now:t)
        loaded.recoverInterrupted()
        XCTAssertEqual(loaded.records.last?.endReason,.clockChanged)
        XCTAssertNil(loaded.records.last?.observedDurationSeconds)
    }
    func testAllRetentionCapsAndFutureVersionAreRejectedOrPruned() throws {
        var h=ConnectionHistory(); let t=Date(timeIntervalSince1970:100)
        for i in 0..<1100 { h.observe(i % 2 == 0 ? .available : .unavailable,wall:t.addingTimeInterval(Double(i)),monotonic:Double(i)) }
        XCTAssertLessThanOrEqual(h.records.count,1000); XCTAssertTrue(h.truncated)
        XCTAssertLessThanOrEqual(try h.encoded().count,ConnectionHistory.byteLimit)
        h.prune(now:t.addingTimeInterval(32*86400),monotonic:32*86400); XCTAssertTrue(h.records.isEmpty)
        XCTAssertThrowsError(try ConnectionHistory.decode(Data(repeating:32,count:ConnectionHistory.byteLimit+1),now:t))
        let future=Data(#"{"version":2,"records":[],"truncated":false}"#.utf8)
        XCTAssertThrowsError(try ConnectionHistory.decode(future,now:t))
    }
}

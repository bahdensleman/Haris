import XCTest
@testable import BatteryBarPlatform

/// 1.1.1 T4b (owner decision B): CPU % per process is the CPU time ps reports
/// used between two reads, divided by the time between them.
final class ProcessCPURatesTests: XCTestCase {
    func testPsCPUTimeIsReadInEveryShapePsPrints() throws {
        XCTAssertEqual(try XCTUnwrap(ProcessCPURates.seconds("0:02.17")), 2.17, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(ProcessCPURates.seconds("1924:01.94")), 1924 * 60 + 1.94, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(ProcessCPURates.seconds("1:02:03.50")), 3600 + 120 + 3.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(ProcessCPURates.seconds("2-01:00:00.00")), 2 * 86_400 + 3600, accuracy: 1e-9)
        for bad in ["", "abc", "1:2", ":02.17", "1:60.00", "1:02.1x", "-1:02.00", "1::02.00", "1:02.17.5", "nan", "1:02:03:04.00", "x-1:00:00.00", "1:60:00.00", "1-1:00.00", "1:02:3.00", "1-24:00:00.00", "1-1:00:00.00"] {
            XCTAssertNil(ProcessCPURates.seconds(bad), bad)
        }
    }

    func testTwoReadsGiveTheLiveRate() throws {
        var rates = ProcessCPURates(maximumGap: 30)
        XCTAssertEqual(rates.update(["1 A": 10, "2 B": 4], at: 100), [:], "The first read has no rate")
        let live = rates.update(["1 A": 12.5, "2 B": 4, "3 C": 1], at: 105)
        XCTAssertEqual(try XCTUnwrap(live["1 A"]), 50, accuracy: 1e-9, "2.5 s of CPU in 5 s is 50 %")
        XCTAssertEqual(try XCTUnwrap(live["2 B"]), 0, accuracy: 1e-9, "No CPU used is 0 %, a real value")
        XCTAssertNil(live["3 C"], "A new process has no rate yet")
        let multicore = rates.update(["1 A": 22.5], at: 110)
        XCTAssertEqual(try XCTUnwrap(multicore["1 A"]), 200, accuracy: 1e-9, "Two busy cores are 200 %, as in Activity Monitor")
    }

    func testNoRateIsInventedFromAnUnusableEarlierRead() throws {
        var rates = ProcessCPURates(maximumGap: 30)
        _ = rates.update(["1 A": 10, "2 B": 10], at: 100)
        let next = rates.update(["1 A": 9, "2 B": 11], at: 105)
        XCTAssertNil(next["1 A"], "CPU time that went backwards is another process")
        XCTAssertEqual(try XCTUnwrap(next["2 B"]), 20, accuracy: 1e-9)
        XCTAssertEqual(rates.update(["2 B": 50], at: 136), [:], "Longer than the gap: a stale average, not a live rate")
        XCTAssertEqual(rates.update(["2 B": 51], at: 136), [:], "No time between the reads")
        XCTAssertEqual(rates.update(["2 B": 52], at: 130), [:], "Time that went backwards")
        _ = rates.update(["2 B": 60], at: 200)
        let gone = rates.update(["3 C": 5], at: 205)
        XCTAssertEqual(gone, [:])
        XCTAssertNil(rates.update(["2 B": 61], at: 210)["2 B"], "A process missing from one read starts over")
    }
}

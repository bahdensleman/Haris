import XCTest
@testable import BatteryBarCore

final class DiskSpeedPolicyTests: XCTestCase {
    func testLeaseAvailabilityNeverReservesAndObserversCanReadAfterRelease() throws {
        let lease=DiagnosticLease();var changes=0
        let observer=lease.observe {changes += 1;_ = lease.isAvailable(.networkSpeed)}
        defer{lease.removeObserver(observer)}
        for _ in 0..<100 {XCTAssertTrue(lease.isAvailable(.diskSpeed,device:9));XCTAssertTrue(lease.isAvailable(.networkSpeed))}
        XCTAssertEqual(changes,0);let eject=try XCTUnwrap(lease.acquire(.eject,device:9))
        XCTAssertFalse(lease.isAvailable(.diskSpeed,device:9));XCTAssertTrue(lease.isAvailable(.networkSpeed));XCTAssertEqual(changes,1)
        lease.release(eject);XCTAssertEqual(changes,2);XCTAssertTrue(lease.isAvailable(.diskSpeed,device:9))
    }

    func testDecimalRateRejectsInvalidTimeAndCounts() {
        XCTAssertEqual(DiskSpeedPolicy.rate(bytes: 2_000_000, seconds: 0.5), 4)
        for time in [0, -1, .infinity, .nan] { XCTAssertNil(DiskSpeedPolicy.rate(bytes: 1, seconds: time)) }
        XCTAssertNil(DiskSpeedPolicy.rate(bytes: -1, seconds: 1))
    }
    func testCapacityKeepsReserveAndPayloadBound() {
        XCTAssertTrue(DiskSpeedPolicy.hasCapacity(DiskSpeedPolicy.reserve + 512 * 1024 * 1024, remaining: DiskSpeedPolicy.payload))
        XCTAssertFalse(DiskSpeedPolicy.hasCapacity(DiskSpeedPolicy.reserve, remaining: 1))
        XCTAssertFalse(DiskSpeedPolicy.hasCapacity(.max, remaining: -1))
        XCTAssertFalse(DiskSpeedPolicy.hasCapacity(.max, remaining: DiskSpeedPolicy.payload + 1))
    }
}

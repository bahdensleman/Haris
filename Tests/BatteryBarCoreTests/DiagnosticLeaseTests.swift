import XCTest
@testable import BatteryBarCore

final class DiagnosticLeaseTests: XCTestCase {
    func testBenchmarkExclusionAndStaleRelease() throws {
        let lease = DiagnosticLease()
        let old = try XCTUnwrap(lease.acquire(.diskSpeed, device: 7))
        XCTAssertNil(lease.acquire(.networkSpeed))
        XCTAssertNil(lease.acquire(.eject, device: 7))
        let other = try XCTUnwrap(lease.acquire(.eject, device: 8))
        lease.release(old)
        let newer = try XCTUnwrap(lease.acquire(.networkSpeed))
        lease.release(old)
        XCTAssertNil(lease.acquire(.diskSpeed, device: 7))
        lease.release(other); lease.release(newer)
        XCTAssertNotNil(lease.acquire(.diskSpeed, device: 7))
    }
    func testEjectFirstBlocksOnlyThatDevice() throws {
        let lease = DiagnosticLease()
        let eject = try XCTUnwrap(lease.acquire(.eject, device: 7))
        XCTAssertNil(lease.acquire(.diskSpeed, device: 7))
        XCTAssertNil(lease.acquire(.eject, device: 7))
        XCTAssertNotNil(lease.acquire(.diskSpeed, device: 8))
        lease.release(eject)
        XCTAssertNotNil(lease.acquire(.eject, device: 7))
    }
    func testDiskOperationsRequirePositiveIdentity() {
        let lease = DiagnosticLease()
        XCTAssertNil(lease.acquire(.eject))
        XCTAssertNil(lease.acquire(.diskSpeed, device: 0))
        XCTAssertNotNil(lease.acquire(.networkSpeed))
    }
}

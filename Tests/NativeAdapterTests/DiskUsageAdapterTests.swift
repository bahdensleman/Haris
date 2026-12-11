import XCTest
@testable import BatteryBarPlatform

final class DiskUsageAdapterTests: XCTestCase {
    func testPossibleUsersAreDeduplicatedAndNeverClaimExhaustiveVisibility() {
        let evidence = DiskUsageAdapter.parse(Data("p12\ncExample\np12\ncExample\np17\ncOther\n".utf8), resolveName: { $0 == 12 ? "Friendly" : nil })
        XCTAssertTrue(evidence.available); XCTAssertTrue(evidence.partial)
        XCTAssertEqual(evidence.users.map(\.processID), [12,17])
        XCTAssertEqual(evidence.users.map(\.name), ["Friendly","Other"])
    }
    func testUnavailableOversizedMalformedAndEmptyAreDistinguished() {
        for value in [nil, Data(repeating: 65, count: 262145), Data([255]), Data("pabc\ncBad\n".utf8)] as [Data?] {
            XCTAssertFalse(DiskUsageAdapter.parse(value).available)
        }
        let empty = DiskUsageAdapter.parse(Data()); XCTAssertTrue(empty.available); XCTAssertTrue(empty.users.isEmpty); XCTAssertTrue(empty.partial)
    }
    func testNoPathsOrArgumentsFromUnexpectedFieldsReachEvidence() {
        let evidence = DiskUsageAdapter.parse(Data("p15\ncDemo\nn/private/secret\nf3\n".utf8))
        XCTAssertEqual(evidence.users.map(\.name), ["Demo"])
        XCTAssertTrue(evidence.partial)
    }
    func testNamesAndNumberOfUsersAreBounded() {
        let raw = (1...60).map { "p\($0)\nc"+String(repeating:"x",count:500)+"\n" }.joined()
        let evidence = DiskUsageAdapter.parse(Data(raw.utf8))
        XCTAssertEqual(evidence.users.count, 50); XCTAssertTrue(evidence.users.allSatisfy { $0.name.count <= 128 })
    }
}

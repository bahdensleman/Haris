import XCTest
@testable import BatteryBarCore

final class ExternalDiskTests: XCTestCase {
    func testUnknownVolumeIsExcludedWithoutBlockingEligibleBatch() {
        let good = disk(), unknown = disk("disk10", identity: 10, complete: false)
        XCTAssertEqual(ExternalDiskSnapshot(disks: [good,unknown]).confirmation()?.disks, [good])
        XCTAssertNil(ExternalDiskSnapshot(disks: [unknown]).confirmation())
    }

    private func disk(_ id: String = "disk9", identity: UInt64 = 9, external: Bool? = true,
                      physical: Bool? = true, ejectable: Bool? = true, startup: Bool? = false,
                      complete: Bool = true, volumes: Int = 2) -> ExternalDisk {
        .init(id: id, identity: identity, name: "Fixture", volumes: (0..<volumes).map { .init(id: "\(id)s\($0)", name: "Part \($0)") },
              external: external, physical: physical, ejectable: ejectable, containsStartup: startup, volumesComplete: complete)
    }
    func testOnlyPositiveEvidencePermitsEject() {
        XCTAssertTrue(disk().canEject)
        for item in [disk(identity: 0), disk(external: nil), disk(external: false), disk(physical: nil),
                     disk(physical: false), disk(ejectable: false), disk(ejectable: nil), disk(startup: true),
                     disk(startup: nil), disk(complete: false)] { XCTAssertFalse(item.canEject) }
    }
    func testConfirmationIncludesEveryVolumeAndRejectsMissingOrDuplicateSelection() throws {
        let snapshot = ExternalDiskSnapshot(disks: [disk(), disk("disk10", identity: 10)])
        let confirmation = try XCTUnwrap(snapshot.confirmation())
        XCTAssertEqual(confirmation.disks.flatMap(\.volumes).count, 4)
        XCTAssertNil(snapshot.confirmation(for: ["absent"]))
        XCTAssertNil(snapshot.confirmation(for: ["disk9", "disk9"]))
        XCTAssertNil(snapshot.confirmation(for: []))
        XCTAssertEqual(snapshot.confirmation(for: ["disk10"])?.disks.map(\.id), ["disk10"])
    }
    func testIncompleteInventoryBlocksBatchButProvenIndividualSurvives() {
        let snapshot = ExternalDiskSnapshot(disks: [disk(complete: false), disk("disk10", identity: 10)], complete: false)
        XCTAssertNil(snapshot.confirmation())
        XCTAssertNil(snapshot.confirmation(for: ["disk9"]))
        XCTAssertNotNil(snapshot.confirmation(for: ["disk10"]))
    }
    func testCapsNeverTreatTruncatedDeviceAsComplete() {
        let many = ExternalDiskSnapshot(disks: (0..<65).map { disk("disk\($0)") })
        XCTAssertEqual(many.disks.count, 64); XCTAssertFalse(many.complete); XCTAssertNil(many.confirmation())
        let volumes = ExternalDiskSnapshot(disks: [disk(volumes: 257), disk("disk10")])
        XCTAssertLessThanOrEqual(volumes.disks.flatMap(\.volumes).count, 256)
        XCTAssertFalse(volumes.disks[0].canEject); XCTAssertNil(volumes.confirmation(for: ["disk9"]))
    }
    func testDuplicatePhysicalIdentityAndUnavailableSnapshotCannotAuthorize() {
        let duplicate = ExternalDiskSnapshot(disks: [disk(), disk("disk10")])
        // A different BSD name does not make the same underlying object a second device.
        XCTAssertNil(duplicate.confirmation())
        XCTAssertNil(duplicate.confirmation(for: ["disk9"]))
        XCTAssertNil(ExternalDiskSnapshot(disks: [disk()], available: false).confirmation(for: ["disk9"]))
    }
    func testBatchSkipsKnownIneligibleDisksButNotUnknownVolumeLists() {
        let good = disk(); let startup = disk("disk0", identity: 10, startup: true)
        XCTAssertEqual(ExternalDiskSnapshot(disks: [good, startup]).confirmation()?.disks, [good])
    }
}

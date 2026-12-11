import XCTest
@testable import DiskScanCore

/// Issue #216: a refresh nobody waits for scans at a lower priority than the
/// Disk page. Synthetic file system only.
final class ScanPriorityTests: XCTestCase {
    /// Notes the priority of each thread that reads a folder.
    private final class Watching: DiskListing {
        let inner = FakeListing()
        private let lock = NSLock()
        private var seen: [QualityOfService] = []
        var priorities: [QualityOfService] { lock.lock(); defer { lock.unlock() }; return seen }
        func canonicalPath(_ path: String) throws -> String { try inner.canonicalPath(path) }
        func entry(at path: String) throws -> DiskEntry { try inner.entry(at: path) }
        func children(of path: String, expecting identity: FileIdentity) throws -> [DiskEntry] {
            lock.lock(); seen.append(Thread.current.qualityOfService); lock.unlock()
            return try inner.children(of: path, expecting: identity)
        }
    }

    private func priorities(_ quality: QualityOfService?) -> [QualityOfService] {
        let listing = Watching()
        listing.inner.root("/S")
        listing.inner.folder("/S", [listing.inner.dir("a"), listing.inner.dir("b")])
        listing.inner.folder("/S/a", [listing.inner.file("x", 4096)])
        listing.inner.folder("/S/b", [listing.inner.file("y", 4096)])
        let scanner = quality.map { DiskScanner(listing: listing, workers: 2, qualityOfService: $0) }
            ?? DiskScanner(listing: listing, workers: 2)
        let scan = scanner.start(DiskScope(root: "/S", devices: [1]))
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertEqual(listing.priorities.count, 3, "Every folder was read")
        return listing.priorities
    }

    func testTheDiskPageScansAsTheOwnerWaitsForIt() {
        XCTAssertEqual(Set(priorities(nil)), [.userInitiated])
    }

    func testARefreshScansAtTheLowerPriorityItAskedFor() {
        XCTAssertEqual(Set(priorities(.utility)), [.utility])
    }
}

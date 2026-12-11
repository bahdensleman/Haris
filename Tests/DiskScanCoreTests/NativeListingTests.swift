import XCTest
import Darwin
@testable import DiskScanCore

/// The real listing on throwaway folders created inside the temporary
/// directory. Nothing outside those folders is read or changed.
final class NativeListingTests: XCTestCase {
    private var base: String = ""

    override func setUpWithError() throws {
        // The temporary directory sits behind /var -> /private/var; use its real path.
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let temp = realpath(NSTemporaryDirectory(), &buffer).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = temp + "/BatteryBarDiskTests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        // Restore permissions changed by a test so the folder can be removed.
        if let walker = FileManager.default.enumerator(atPath: base) {
            for case let item as String in walker { chmod(base + "/" + item, 0o755) }
        }
        try? FileManager.default.removeItem(atPath: base)
    }

    private func write(_ path: String, bytes: Int) {
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 7, count: bytes))
    }
    private func mkdir(_ path: String) throws { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    private func scan(_ path: String) throws -> DiskScan {
        let listing = PosixDiskListing()
        let scan = DiskScanner(listing: listing, workers: 3).start(try DiskScope.folder(path, listing: listing))
        XCTAssertTrue(scan.wait(timeout: 10))
        return scan
    }
    private func child(_ scan: DiskScan, _ name: String, in parent: DiskNodeID? = nil) -> DiskNodeSummary? {
        scan.children(of: parent ?? scan.root).first { $0.name == name }
    }

    func testIgnoringCaseIsWhatTheDiskDoes() throws {
        try mkdir(base + "/Case")
        let same = FileManager.default.fileExists(atPath: base + "/CASE")
        XCTAssertEqual(PosixDiskListing().ignoresCase(at: base), same)
        XCTAssertEqual(try DiskScope.folder(base, listing: PosixDiskListing()).ignoresCase, same)
    }

    func testSizesAndKindsComeFromTheFileSystem() throws {
        let scope = base + "/scope"
        try mkdir(scope + "/folder")
        write(scope + "/folder/data", bytes: 10_000)
        let scan = try scan(scope)
        let folder = try XCTUnwrap(child(scan, "folder"))
        XCTAssertEqual(folder.kind, .directory)
        let data = try XCTUnwrap(child(scan, "data", in: folder.id))
        XCTAssertEqual(data.kind, .file)
        XCTAssertEqual(data.logical, 10_000)
        XCTAssertGreaterThanOrEqual(data.allocated, 10_000)
        XCTAssertEqual(data.allocated % 512, 0)
        XCTAssertEqual(scan.progress.state, .finished)
    }

    func testASymlinkToAnotherFolderIsNotFollowed() throws {
        let scope = base + "/scope", outside = base + "/outside"
        try mkdir(scope); try mkdir(outside)
        write(outside + "/big", bytes: 1_000_000)
        try FileManager.default.createSymbolicLink(atPath: scope + "/link", withDestinationPath: outside)
        let scan = try scan(scope)
        XCTAssertEqual(child(scan, "link")?.kind, .symlink)
        XCTAssertLessThan(scan.summary(scan.root)?.logical ?? .max, 100_000, "The big file outside is not counted")
    }

    func testAHardLinkCountsOnce() throws {
        let scope = base + "/scope"
        try mkdir(scope + "/a"); try mkdir(scope + "/b")
        write(scope + "/a/original", bytes: 200_000)
        XCTAssertEqual(link(scope + "/a/original", scope + "/b/second"), 0)
        let scan = try scan(scope)
        let one = try XCTUnwrap(child(scan, "original", in: try XCTUnwrap(child(scan, "a")).id))
        let other = try XCTUnwrap(child(scan, "second", in: try XCTUnwrap(child(scan, "b")).id))
        XCTAssertEqual(Set([one.state, other.state]), [.complete, .counted])
        XCTAssertLessThan(scan.summary(scan.root)?.logical ?? .max, 400_000)
    }

    func testAnUnreadableFolderIsUnknown() throws {
        try XCTSkipIf(geteuid() == 0, "Root can read every folder")
        let scope = base + "/scope"
        try mkdir(scope + "/locked")
        write(scope + "/locked/secret", bytes: 4096)
        chmod(scope + "/locked", 0)
        let scan = try scan(scope)
        XCTAssertEqual(child(scan, "locked")?.state, .unreadable)
        XCTAssertEqual(scan.progress.unreadable, 1)
        XCTAssertEqual(scan.summary(scan.root)?.state, .incomplete)
    }

    func testUnusualNamesAreKept() throws {
        let scope = base + "/scope"
        try mkdir(scope)
        let names = ["Ünïcødé 📁 file", "with spaces and.dots.", String(repeating: "n", count: 255)]
        for name in names { write(scope + "/" + name, bytes: 10) }
        let scan = try scan(scope)
        XCTAssertEqual(Set(scan.children(of: scan.root).map(\.name)), Set(names))
    }

    func testAPathLongerThanTheSystemLimitIsStillRead() throws {
        let scope = base + "/scope"
        try mkdir(scope)
        // Build eight 200-character levels with relative calls; the full path exceeds PATH_MAX.
        var fd = open(scope, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let level = String(repeating: "d", count: 200)
        for _ in 0..<8 {
            XCTAssertEqual(mkdirat(fd, level, 0o755), 0)
            let next = openat(fd, level, O_RDONLY | O_DIRECTORY)
            close(fd); fd = next
        }
        let file = openat(fd, "deep", O_CREAT | O_WRONLY, 0o644)
        _ = Data(repeating: 1, count: 5000).withUnsafeBytes { Darwin.write(file, $0.baseAddress, 5000) }
        close(file); close(fd)
        XCTAssertGreaterThan(scope.utf8.count + 8 * 201, Int(PATH_MAX))
        defer { removeDeep(scope, level: level, depth: 8) }
        let scan = try scan(scope)
        XCTAssertEqual(scan.progress.unreadable, 0, "Deep folders are read, not given up on")
        XCTAssertEqual(scan.summary(scan.root)?.files, 1)
        XCTAssertEqual(scan.summary(scan.root)?.logical ?? 0 >= 5000, true)
        XCTAssertEqual(scan.largestFiles(under: scan.root, limit: 1).first?.name, "deep")

        // Choose the deepest folder itself, once directly and once through a symlink.
        try FileManager.default.createSymbolicLink(atPath: base + "/alias", withDestinationPath: scope)
        let deepest = (0..<8).reduce(scope) { path, _ in path + "/" + level }
        let viaAlias = (0..<8).reduce(base + "/alias") { path, _ in path + "/" + level }
        for chosen in [deepest, viaAlias] {
            let listing = PosixDiskListing()
            let deepScope = try DiskScope.folder(chosen, listing: listing)
            XCTAssertEqual(deepScope.root, deepest, "A long path gets its real path too")
            let deepScan = DiskScanner(listing: listing, workers: 2).start(deepScope)
            XCTAssertTrue(deepScan.wait(timeout: 10))
            XCTAssertEqual(deepScan.children(of: deepScan.root).map(\.name), ["deep"])
        }
    }

    /// FileManager cannot remove paths past PATH_MAX; walk down and back up with relative calls.
    private func removeDeep(_ scope: String, level: String, depth: Int) {
        var fds = [open(scope, O_RDONLY | O_DIRECTORY)]
        for _ in 0..<depth { fds.append(openat(fds.last!, level, O_RDONLY | O_DIRECTORY)) }
        unlinkat(fds.last!, "deep", 0)
        for index in stride(from: depth - 1, through: 0, by: -1) {
            close(fds[index + 1])
            unlinkat(fds[index], level, AT_REMOVEDIR)
        }
        close(fds[0])
    }

    func testAFolderSwappedForASymlinkIsNotFollowed() throws {
        let scope = base + "/scope", outside = base + "/outside"
        try mkdir(scope + "/a/b"); try mkdir(outside + "/b")
        write(outside + "/b/secret", bytes: 10)
        let listing = PosixDiskListing()
        let seen = try listing.entry(at: scope + "/a/b").identity
        try FileManager.default.moveItem(atPath: scope + "/a", toPath: scope + "/a-old")
        try FileManager.default.createSymbolicLink(atPath: scope + "/a", withDestinationPath: outside)
        XCTAssertThrowsError(try listing.children(of: scope + "/a/b", expecting: seen)) {
            XCTAssertEqual($0 as? DiskListingFailure, .changed, "The folder outside is not read")
        }
    }

    func testAFolderMovedOutsideBehindASymlinkIsNotFollowed() throws {
        let scope = base + "/scope", outside = base + "/outside"
        try mkdir(scope + "/a/b"); try mkdir(outside)
        write(scope + "/a/b/inside", bytes: 10)
        let listing = PosixDiskListing()
        let seen = try listing.entry(at: scope + "/a/b").identity
        // The very same folder b now lives outside, reached through a symlink.
        try FileManager.default.moveItem(atPath: scope + "/a", toPath: outside + "/a")
        try FileManager.default.createSymbolicLink(atPath: scope + "/a", withDestinationPath: outside + "/a")
        XCTAssertThrowsError(try listing.children(of: scope + "/a/b", expecting: seen)) {
            XCTAssertEqual($0 as? DiskListingFailure, .changed, "No symlink is followed below the scope")
        }
    }

    func testAScopeChosenThroughASymlinkUsesItsRealPath() throws {
        let real = base + "/real"
        try mkdir(real)
        write(real + "/file", bytes: 4096)
        try FileManager.default.createSymbolicLink(atPath: base + "/via", withDestinationPath: real)
        let listing = PosixDiskListing()
        let scope = try DiskScope.folder(base + "/via", listing: listing)
        XCTAssertEqual(scope.root, real)
        let scan = DiskScanner(listing: listing, workers: 2).start(scope)
        XCTAssertTrue(scan.wait(timeout: 10))
        XCTAssertEqual(scan.summary(scan.root)?.files, 1)
        XCTAssertEqual(scan.progress.unreadable, 0)
    }

    func testWithoutMaterializationProtectionNothingIsRead() throws {
        let scope = base + "/scope"
        try mkdir(scope)
        final class Recorder { var calls: [Int32] = [] }
        let refused = Recorder()
        let failing = PosixDiskListing(policy: MaterializationPolicy(current: { 0 }, set: { refused.calls.append($0); return -1 }))
        XCTAssertThrowsError(try failing.entry(at: scope))
        XCTAssertThrowsError(try failing.children(of: scope, expecting: FileIdentity(device: 0, inode: 0)))
        XCTAssertEqual(refused.calls, [MaterializationPolicy.off, MaterializationPolicy.off], "Both ways in ask for protection first")

        let restored = Recorder()
        let working = PosixDiskListing(policy: MaterializationPolicy(current: { 7 }, set: { restored.calls.append($0); return 0 }))
        let entry = try working.entry(at: scope)
        _ = try working.children(of: scope, expecting: entry.identity)
        XCTAssertEqual(restored.calls, [MaterializationPolicy.off, 7, MaterializationPolicy.off, 7], "The caller's policy is put back")
    }

    func testTheStartupDiskScopeCoversTheSystemAndDataVolumes() throws {
        // Reads only the metadata of "/" and "/System/Volumes/Data", never their contents.
        let listing = PosixDiskListing()
        let scope = try DiskScope.startupDisk(listing: listing)
        XCTAssertEqual(scope.root, "/")
        XCTAssertTrue(scope.devices.contains(try listing.entry(at: "/").identity.device))
        if let data = try? listing.entry(at: "/System/Volumes/Data") {
            XCTAssertTrue(scope.devices.contains(data.identity.device))
            XCTAssertEqual(scope.skipped, ["/System/Volumes/Data"])
        }
    }
}

import XCTest
import Darwin
@testable import DiskScanCore

/// Task 11: folders are read in bulk (getattrlistbulk) and must give exactly
/// what one fstatat per entry gives. Trees are built in the temporary folder;
/// the only other folder read is /usr/share, read-only system files.
final class BulkListingTests: XCTestCase {
    private var base = ""
    private var locked: [String] = []

    override func setUpWithError() throws {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let temp = realpath(NSTemporaryDirectory(), &buffer).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = temp + "/BulkListingTests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        for path in locked { chmod(path, 0o755) }
        try? FileManager.default.removeItem(atPath: base)
    }

    private func write(_ path: String, bytes: Int) {
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 7, count: bytes))
    }
    private func mkdir(_ path: String) throws { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }

    /// Every case the scanner meets, in one tree.
    private func buildTree() throws {
        try mkdir(base + "/nested/deeper/deepest")
        try mkdir(base + "/empty folder")
        try mkdir(base + "/locked")
        write(base + "/locked/hidden", bytes: 10)
        for (name, size) in [("empty", 0), ("one", 1), ("page", 4_097), ("mega", 1_048_576)] { write(base + "/" + name, bytes: size) }
        write(base + "/nested/deeper/deepest/leaf.bin", bytes: 12_345)
        write(base + "/ملف عربي.txt", bytes: 300)
        write(base + "/emoji 🔋 name", bytes: 30)
        write(base + "/" + String(repeating: "n", count: 250), bytes: 5)
        try FileManager.default.linkItem(atPath: base + "/page", toPath: base + "/page hard link")
        try FileManager.default.createSymbolicLink(atPath: base + "/link to file", withDestinationPath: base + "/one")
        try FileManager.default.createSymbolicLink(atPath: base + "/link to folder", withDestinationPath: base + "/nested")
        try FileManager.default.createSymbolicLink(atPath: base + "/broken link", withDestinationPath: base + "/nowhere")
        // A resource fork: its allocation is more than its length (compressed files are in /usr/bin).
        write(base + "/forked", bytes: 100)
        let fork = Data(repeating: 1, count: 20_000)
        XCTAssertEqual(fork.withUnsafeBytes { setxattr(base + "/forked", "com.apple.ResourceFork", $0.baseAddress, fork.count, 0, 0) }, 0)
        var info = stat()
        XCTAssertEqual(lstat(base + "/forked", &info), 0)
        XCTAssertGreaterThan(Int(info.st_blocks) * 512, 20_000, "The resource fork is really there")
        chmod(base + "/locked", 0o000)
        locked.append(base + "/locked")
    }

    private func outcome(_ listing: DiskListing, _ path: String, _ identity: FileIdentity) -> String {
        do { return "\(try listing.children(of: path, expecting: identity).sorted { $0.name < $1.name })" }
        catch { return "error \(error)" }
    }

    /// Compares both readers on every folder below `root`, at most `limit` folders.
    @discardableResult
    private func compare(_ root: String, limit: Int = .max, bulk: PosixDiskListing) throws -> Int {
        let reference = PosixDiskListing(reader: .perEntry)
        var folders = [root], compared = 0
        while let path = folders.popLast(), compared < limit {
            guard let entry = try? reference.entry(at: path) else { continue }
            XCTAssertEqual(try? bulk.entry(at: path), entry, path)
            XCTAssertEqual(outcome(bulk, path, entry.identity), outcome(reference, path, entry.identity), path)
            compared += 1
            let children = (try? reference.children(of: path, expecting: entry.identity)) ?? []
            folders += children.filter { $0.kind == .directory }.map { (path == "/" ? "" : path) + "/" + $0.name }
        }
        return compared
    }

    // MARK: - Criterion 1: exactly the same results

    func testTheBulkReaderGivesExactlyWhatThePerEntryReaderGives() throws {
        try buildTree()
        let bulk = PosixDiskListing()
        var calls = 0
        let real = bulk.bulkRead
        bulk.bulkRead = { calls += 1; return real($0, $1, $2, $3, $4) }
        XCTAssertGreaterThanOrEqual(try compare(base, bulk: bulk), 5)
        XCTAssertGreaterThan(calls, 0, "Folders are read in bulk")
    }

    func testAReadOnlySystemFolderReadsTheSameEitherWay() throws {
        XCTAssertGreaterThan(try compare("/usr/share", limit: 400, bulk: PosixDiskListing()), 50)
    }

    /// Most of /usr/bin is compressed: allocated less than length, as both readers must say.
    func testCompressedSystemFilesReadTheSameEitherWay() throws {
        let compressed = try FileManager.default.contentsOfDirectory(atPath: "/usr/bin").filter { name in
            var info = stat()
            return lstat("/usr/bin/" + name, &info) == 0 && info.st_flags & UInt32(UF_COMPRESSED) != 0
        }
        XCTAssertGreaterThan(compressed.count, 10, "The compressed case is really there")
        XCTAssertEqual(try compare("/usr/bin", limit: 1, bulk: PosixDiskListing()), 1)
    }

    /// The startup disk's top folders are firmlinks (Users, Applications…) and
    /// /System/Volumes holds mount points: both must look as fstatat sees them.
    func testFirmlinksAndMountPointsReadTheSameEitherWay() throws {
        let reference = PosixDiskListing(reader: .perEntry), bulk = PosixDiskListing()
        for path in ["/", "/System/Volumes"] {
            let entry = try reference.entry(at: path)
            XCTAssertEqual(outcome(bulk, path, entry.identity), outcome(reference, path, entry.identity), path)
        }
    }

    func testAFolderOfManyFilesTakesFewCalls() throws {
        for index in 0..<600 { write(base + "/file \(index)", bytes: index) }
        let bulk = PosixDiskListing()
        var calls = 0
        let real = bulk.bulkRead
        bulk.bulkRead = { calls += 1; return real($0, $1, $2, $3, $4) }
        let identity = try bulk.entry(at: base).identity
        XCTAssertEqual(try bulk.children(of: base, expecting: identity).count, 600)
        XCTAssertGreaterThan(calls, 0)
        XCTAssertLessThanOrEqual(calls, 20, "Many entries per call, not one call per entry")
    }

    // MARK: - Criterion 2: safety behavior unchanged

    func testTheLimitAndStopStillHold() throws {
        for index in 0..<50 { write(base + "/file \(index)", bytes: 1) }
        let bulk = PosixDiskListing()
        var calls = 0
        let real = bulk.bulkRead
        bulk.bulkRead = { calls += 1; return real($0, $1, $2, $3, $4) }
        let identity = try bulk.entry(at: base).identity
        let limited = try bulk.children(of: base, expecting: identity, limit: 10, shouldStop: { false })
        XCTAssertEqual(limited.entries.count, 10)
        XCTAssertFalse(limited.complete)
        var asked = 0
        let stopped = try bulk.children(of: base, expecting: identity, limit: .max, shouldStop: { asked += 1; return asked > 5 })
        XCTAssertEqual(stopped.entries.count, 5)
        XCTAssertFalse(stopped.complete)
        let whole = try bulk.children(of: base, expecting: identity, limit: .max, shouldStop: { false })
        XCTAssertEqual(whole.entries.count, 50)
        XCTAssertTrue(whole.complete)
        XCTAssertGreaterThan(calls, 0)
    }

    /// One getattrlistbulk record of a regular file, or of an entry whose
    /// details failed with `error`, laid out as the system gives it. The
    /// system may leave out a file attribute; `fileAttributes` says which come.
    private func record(_ name: String, error: UInt32 = 0, flags: UInt32 = 0, inode: UInt64 = 0,
                        fileAttributes: UInt32 = 0x1 | 0x4 | 0x200) -> [UInt8] {
        var body: [UInt8] = []
        func put<T>(_ value: T) { withUnsafeBytes(of: value) { body += $0 } }
        let common: UInt32 = 0x8000_0000 | 0x1 | (error != 0 ? 0x2000_0000 : 0x2 | 0x8 | 0x400 | 0x4_0000 | 0x200_0000)
        put(common); put(UInt32(0)); put(UInt32(0)); put(UInt32(error != 0 ? 0 : fileAttributes)); put(UInt32(0))
        if error != 0 { put(error) }
        let reference = body.count
        put(Int32(0)); put(UInt32(name.utf8.count + 1))
        if error == 0 {
            put(Int32(1)); put(UInt32(1))
            put(timespec(tv_sec: 1_700_000_000, tv_nsec: 500_000_000)); put(flags); put(inode)
            if fileAttributes & 0x1 != 0 { put(UInt32(1)) }
            if fileAttributes & 0x4 != 0 { put(Int64(8_192)) }
            if fileAttributes & 0x200 != 0 { put(Int64(5_000)) }
        }
        body.replaceSubrange(reference..<reference + 4, with: withUnsafeBytes(of: Int32(body.count - reference)) { Array($0) })
        body += Array(name.utf8) + [0]
        return withUnsafeBytes(of: UInt32(4 + body.count)) { Array($0) } + body
    }

    /// A reader that plays back these batches of records, then reports the end.
    private func playBack(_ batches: [[[UInt8]]], calls: @escaping (Int) -> Void = { _ in }) -> PosixDiskListing {
        let bulk = PosixDiskListing()
        var next = 0
        bulk.bulkRead = { _, _, buffer, _, _ in
            next += 1
            calls(next)
            guard next <= batches.count else { return 0 }
            let records = batches[next - 1]
            Array(records.joined()).withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            return Int32(records.count)
        }
        return bulk
    }

    /// No cloud-only file can be made here, so the system's answer is played back.
    func testCloudOnlyGoneAndUnreadableEntriesReadAsBefore() throws {
        let bulk = playBack([[record("cloud only", flags: 0x4000_0000, inode: 42),
                              record("gone", error: UInt32(ENOENT)), record("denied", error: UInt32(EACCES))]])
        XCTAssertEqual(try bulk.children(of: base, expecting: bulk.entry(at: base).identity), [
            DiskEntry(name: "cloud only", kind: .file, identity: FileIdentity(device: 1, inode: 42), logical: 5_000,
                      allocated: 8_192, dataless: true, modified: 1_700_000_000.5),
            DiskEntry(name: "denied", kind: .other, identity: FileIdentity(device: 0, inode: 0), logical: 0,
                      allocated: 0, readable: false),
        ])
    }

    /// The system may leave an attribute out: that entry is then read on its own.
    func testAnEntryMissingAnAttributeIsReadOnItsOwn() throws {
        write(base + "/real", bytes: 4_097)
        let real = try PosixDiskListing(reader: .perEntry).entry(at: base + "/real")
        for missing: UInt32 in [0x1, 0x4, 0x200] {
            let bulk = playBack([[record("real", fileAttributes: (0x1 | 0x4 | 0x200) & ~missing)]])
            XCTAssertEqual(try bulk.children(of: base, expecting: bulk.entry(at: base).identity), [real], "missing \(missing)")
        }
    }

    /// As before: the limit is reached at the next entry, even one that turns out gone.
    func testTheLimitIsCheckedBeforeEachEntryIsRead() throws {
        let bulk = playBack([[record("a", inode: 1), record("gone", error: UInt32(ENOENT))]])
        let read = try bulk.children(of: base, expecting: bulk.entry(at: base).identity, limit: 1, shouldStop: { false })
        XCTAssertEqual(read.entries.map(\.name), ["a"])
        XCTAssertFalse(read.complete)
    }

    func testAStopIsSeenBeforeTheNextBatchIsRead() throws {
        var batches = 0, asked = 0
        let bulk = playBack([[record("a", inode: 1)], [record("b", inode: 2)]], calls: { batches = $0 })
        let read = try bulk.children(of: base, expecting: bulk.entry(at: base).identity, limit: .max,
                                     shouldStop: { asked += 1; return asked > 1 })
        XCTAssertEqual(read.entries.map(\.name), ["a"])
        XCTAssertFalse(read.complete)
        XCTAssertEqual(batches, 1, "No new batch is read after a stop")
    }

    func testAFolderThatChangedIsStillRefused() throws {
        let bulk = PosixDiskListing()
        XCTAssertThrowsError(try bulk.children(of: base, expecting: FileIdentity(device: 1, inode: 1))) {
            XCTAssertEqual($0 as? DiskListingFailure, .changed)
        }
    }

    // MARK: - Criterion 3: automatic fallback

    func testAVolumeWithoutBulkReadsFallsBackToOneReadPerEntry() throws {
        try buildTree()
        let bulk = PosixDiskListing()
        var calls = 0
        bulk.bulkRead = { _, _, _, _, _ in calls += 1; errno = ENOTSUP; return -1 }
        try compare(base, bulk: bulk)
        XCTAssertGreaterThan(calls, 0, "Bulk reads were tried first")
    }
}

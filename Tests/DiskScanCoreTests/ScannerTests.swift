import XCTest
@testable import DiskScanCore

/// US5 step 1: the scanning engine on a synthetic file system.
final class ScannerTests: XCTestCase {
    private let root = "/S"

    private func scan(_ listing: FakeListing, _ scope: DiskScope? = nil, workers: Int = 3,
                      clock: ManualClock = ManualClock(), file: StaticString = #filePath, line: UInt = #line) -> DiskScan {
        let scan = DiskScanner(listing: listing, workers: workers, clock: { clock.now })
            .start(scope ?? DiskScope(root: root, devices: [1]))
        XCTAssertTrue(scan.wait(timeout: 5), "The scan finishes", file: file, line: line)
        return scan
    }
    private func child(_ scan: DiskScan, _ name: String, in parent: DiskNodeID? = nil) -> DiskNodeSummary? {
        scan.children(of: parent ?? scan.root).first { $0.name == name }
    }
    /// /S: a.txt (4 KB), sub/ { b.bin (8 KB), c (4 KB) }
    private func basicTree() -> FakeListing {
        let listing = FakeListing()
        listing.root(root)
        listing.folder(root, [listing.file("a.txt", 4096, logical: 100), listing.dir("sub")])
        listing.folder("/S/sub", [listing.file("b.bin", 8192, logical: 5000), listing.file("c", 4096, logical: 10)])
        return listing
    }

    // MARK: - Criterion 1: only the scope; unknown is not zero

    func testScansOnlyTheScopeAndAddsUpSizes() throws {
        let listing = basicTree()
        let scan = scan(listing)
        XCTAssertEqual(scan.progress.state, .finished)
        XCTAssertEqual(Set(listing.listed), ["/S", "/S/sub"], "Only folders inside the scope are read")
        let top = try XCTUnwrap(scan.summary(scan.root))
        XCTAssertEqual(top.allocated, 16_384)
        XCTAssertEqual(top.logical, 5_110)
        XCTAssertEqual(top.files, 3)
        XCTAssertEqual(top.folders, 1)
        XCTAssertEqual(top.state, .complete)
        XCTAssertEqual(scan.children(of: scan.root).map(\.name), ["sub", "a.txt"], "Largest first")
        let sub = try XCTUnwrap(child(scan, "sub"))
        XCTAssertEqual(sub.allocated, 12_288)
        XCTAssertEqual(sub.files, 2)
        XCTAssertEqual(scan.path(of: sub.id), "/S/sub")
        XCTAssertEqual(scan.progress.files, 3)
        XCTAssertEqual(scan.progress.folders, 1)
    }

    func testEqualSizesAreOrderedByName() {
        let listing = FakeListing()
        listing.root(root)
        listing.folder(root, [listing.file("b", 4096), listing.file("c", 4096), listing.file("a", 4096), listing.file("big", 8192)])
        let scan = scan(listing)
        XCTAssertEqual(scan.children(of: scan.root).map(\.name), ["big", "a", "b", "c"])
    }

    func testAnUnreadableFolderIsUnknownNotZero() throws {
        let listing = basicTree()
        listing.fail("/S/sub", .denied)
        let scan = scan(listing)
        XCTAssertEqual(child(scan, "sub")?.state, .unreadable)
        XCTAssertEqual(scan.summary(scan.root)?.state, .incomplete, "A total that misses something says so")
        XCTAssertEqual(scan.progress.unreadable, 1)
        XCTAssertEqual(scan.progress.state, .finished)
    }

    func testAnUnreadableScopeFails() {
        let listing = FakeListing()
        listing.root(root)
        listing.fail(root, .denied)
        let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertEqual(scan.progress.state, .failed(.denied))
    }

    /// Issue #216: whoever waits for the result hears of the failure once, and never of a result.
    func testAScopeFoundUnreadableAfterStartIsReportedOnce() {
        let listing = FakeListing()
        listing.root(root)
        listing.fail(root, .denied)
        let lock = NSLock()
        var failures = 0, reads = 0
        let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]),
            whenRead: { _, _ in lock.lock(); reads += 1; lock.unlock() },
            whenFailed: { _ in lock.lock(); failures += 1; lock.unlock() })
        XCTAssertTrue(scan.wait(timeout: 5))
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline { lock.lock(); let done = failures > 0; lock.unlock(); if done { break }; usleep(1_000) }
        usleep(50_000)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(reads, 0)
    }

    // MARK: - Criterion 3: correct sizes

    func testSymlinksAreNeverFollowed() throws {
        let listing = basicTree()
        listing.folder(root, [listing.file("a.txt", 4096), listing.dir("sub"), listing.symlink("shortcut")])
        listing.folder("/S/shortcut", [listing.file("huge", 1 << 30)])
        let scan = scan(listing)
        XCTAssertFalse(listing.listed.contains("/S/shortcut"))
        let link = try XCTUnwrap(child(scan, "shortcut"))
        XCTAssertEqual(link.kind, .symlink)
        XCTAssertEqual(link.logical, 20)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 16_384)
    }

    func testAHardLinkedFileCountsOnce() throws {
        let listing = FakeListing()
        listing.root(root)
        let shared = listing.nextIdentity(device: 1)
        listing.folder(root, [listing.file("x", 4096, identity: shared, links: 2), listing.dir("sub"),
                              listing.file("lonely", 4096, links: 2)])
        listing.folder("/S/sub", [listing.file("y", 4096, identity: shared, links: 2)])
        let scan = scan(listing)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 8_192, "x and y are one file; lonely's other name is outside")
        let x = try XCTUnwrap(child(scan, "x")), sub = try XCTUnwrap(child(scan, "sub"))
        let y = try XCTUnwrap(child(scan, "y", in: sub.id))
        XCTAssertEqual(Set([x.state, y.state]), [.complete, .counted], "One name owns it, the other says it is counted")
        XCTAssertEqual(x.allocated + y.allocated, 4096)
    }

    func testAFolderReachedTwiceIsEnteredOnce() throws {
        let listing = FakeListing()
        listing.root(root)
        let loop = listing.nextIdentity(device: 1)
        listing.folder(root, [listing.dir("a", identity: loop)])
        listing.folder("/S/a", [listing.file("f", 4096), listing.dir("again", identity: loop)])
        listing.folder("/S/a/again", [listing.file("f", 4096)])
        let scan = scan(listing)
        XCTAssertFalse(listing.listed.contains("/S/a/again"))
        let a = try XCTUnwrap(child(scan, "a"))
        XCTAssertEqual(child(scan, "again", in: a.id)?.state, .counted)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 4096)
    }

    func testAnotherDiskIsShownButNotEntered() throws {
        let listing = basicTree()
        listing.folder(root, [listing.file("a.txt", 4096), listing.dir("sub"), listing.dir("external", device: 2)])
        listing.folder("/S/external", [listing.file("movie", 1 << 30, device: 2)])
        let scan = scan(listing)
        XCTAssertFalse(listing.listed.contains("/S/external"))
        XCTAssertEqual(child(scan, "external")?.state, .otherVolume)
        XCTAssertEqual(scan.summary(scan.root)?.state, .complete, "Another disk is outside this scope, not missing from it")
    }

    func testCloudOnlyItemsAreNeverOpened() throws {
        let listing = basicTree()
        listing.folder(root, [listing.file("a.txt", 4096), listing.dir("sub"), listing.dir("iCloud", dataless: true),
                              listing.file("cloud.mov", 0, logical: 2_000_000, dataless: true), listing.dir("refused")])
        listing.folder("/S/iCloud", [listing.file("doc", 4096)])
        listing.fail("/S/refused", .cloudOnly)
        let scan = scan(listing)
        XCTAssertFalse(listing.listed.contains("/S/iCloud"), "A cloud-only folder is not read, so nothing downloads")
        XCTAssertEqual(child(scan, "iCloud")?.state, .cloudOnly)
        XCTAssertEqual(child(scan, "refused")?.state, .cloudOnly)
        let movie = try XCTUnwrap(child(scan, "cloud.mov"))
        XCTAssertEqual(movie.state, .cloudOnly)
        XCTAssertEqual(movie.allocated, 0, "Not on this Mac")
        XCTAssertEqual(movie.logical, 2_000_000)
        XCTAssertEqual(scan.summary(scan.root)?.state, .incomplete)
    }

    func testTheStartupDiskIsCountedOnceThroughItsFirmlinks() throws {
        let listing = FakeListing()
        listing.root("/", device: 1)
        listing.folder("/", [listing.dir("System"), listing.dir("Users", device: 2), listing.dir("Volumes")])
        listing.folder("/System", [listing.dir("Volumes")])
        listing.folder("/System/Volumes", [listing.dir("Data", device: 2), listing.dir("VM", device: 3)])
        listing.folder("/System/Volumes/Data", [listing.dir("Users", device: 2)])
        listing.folder("/Users", [listing.file("photo", 4096, device: 2)])
        listing.folder("/Volumes", [listing.dir("Backup", device: 4)])
        let scope = try DiskScope.startupDisk(listing: listing)
        XCTAssertEqual(scope.root, "/")
        XCTAssertEqual(scope.skipped, ["/System/Volumes/Data"])
        let scan = scan(listing, scope)
        XCTAssertTrue(listing.listed.contains("/Users"), "User data is read through its firmlink")
        XCTAssertFalse(listing.listed.contains("/System/Volumes/Data"), "and not a second time through the data volume")
        XCTAssertFalse(listing.listed.contains("/System/Volumes/VM"))
        XCTAssertFalse(listing.listed.contains("/Volumes/Backup"))
        let volumes = try XCTUnwrap(child(scan, "Volumes", in: try XCTUnwrap(child(scan, "System")).id))
        XCTAssertEqual(child(scan, "Data", in: volumes.id)?.state, .counted)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 4096)
    }

    func testTheDataVolumeIsSkippedEvenWhenItSharesTheSystemDeviceNumber() throws {
        let listing = FakeListing()
        listing.root("/", device: 1)
        let users = listing.nextIdentity(device: 1)
        listing.folder("/", [listing.dir("System"), listing.dir("Users", identity: users)])
        listing.folder("/System", [listing.dir("Volumes")])
        listing.folder("/System/Volumes", [listing.dir("Data", device: 1)])
        listing.folder("/System/Volumes/Data", [listing.dir("Users", identity: users)])
        listing.folder("/Users", [listing.file("photo", 4096)])
        let scope = try DiskScope.startupDisk(listing: listing)
        XCTAssertEqual(scope.skipped, ["/System/Volumes/Data"])
        let scan = scan(listing, scope)
        XCTAssertFalse(listing.listed.contains("/System/Volumes/Data"))
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 4096)
    }

    func testAFolderScopeStaysOnItsDisk() throws {
        let listing = basicTree()
        let scope = try DiskScope.folder(root, listing: listing)
        XCTAssertEqual(scope.root, root)
        XCTAssertEqual(scope.devices, [1])
        XCTAssertThrowsError(try DiskScope.folder("/missing", listing: listing))
    }

    // MARK: - Criterion 2: honest progress and Stop

    func testProgressCountsWhileScanningAndStopKeepsAPartialResult() throws {
        let listing = FakeListing(), clock = ManualClock()
        listing.root(root)
        listing.folder(root, [listing.file("a", 4096), listing.dir("fast"), listing.dir("slow")])
        listing.folder("/S/fast", [listing.file("b", 4096)])
        listing.folder("/S/slow", [listing.file("c", 4096)])
        listing.hold("/S/slow")
        let scan = DiskScanner(listing: listing, workers: 2, clock: { clock.now }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { scan.progress.files == 2 && listing.listed.contains("/S/slow") })
        clock.now = 2
        XCTAssertEqual(scan.progress.state, .scanning)
        XCTAssertEqual(scan.progress.folders, 2)
        XCTAssertEqual(scan.progress.elapsed, 2)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 8192, "Results appear while scanning")

        scan.stop()
        XCTAssertEqual(scan.progress.state, .stopped, "Stop takes effect at once")
        XCTAssertTrue(scan.wait(timeout: 1))
        clock.now = 9
        XCTAssertEqual(scan.progress.elapsed, 2, "Time stops with the scan")
        XCTAssertEqual(child(scan, "slow")?.state, .notScanned)
        XCTAssertEqual(scan.summary(scan.root)?.state, .incomplete)
        listing.release("/S/slow")
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 8192, "A read finishing after Stop changes nothing")
        XCTAssertEqual(child(scan, "slow")?.state, .notScanned)
    }

    // MARK: - Criterion 5: older work never changes a newer result

    func testANewScanStopsTheOldOneAndCannotBeChangedByIt() throws {
        let listing = basicTree()
        listing.hold("/S/sub")
        let scanner = DiskScanner(listing: listing, workers: 2, clock: { 0 })
        let old = scanner.start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { listing.listed.contains("/S/sub") })
        let new = scanner.start(DiskScope(root: root, devices: [1]))
        XCTAssertEqual(old.progress.state, .stopped)
        XCTAssertTrue(scanner.current === new)
        XCTAssertTrue(new.wait(timeout: 5), "The new scan reads sub on its own")
        listing.release("/S/sub")
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(new.summary(new.root)?.allocated, 16_384, "Exactly one copy of sub")
        XCTAssertEqual(new.progress.files, 3)
        XCTAssertEqual(child(old, "sub")?.state, .notScanned)
        XCTAssertNotEqual(old.generation, new.generation)
    }

    func testADisconnectedDiskMarksTheResult() {
        let listing = basicTree()
        listing.hold("/S/sub")
        let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { listing.listed.contains("/S/sub") })
        scan.disconnect()
        XCTAssertEqual(scan.progress.state, .disconnected)
        listing.release("/S/sub")
        XCTAssertTrue(scan.wait(timeout: 1))
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(scan.progress.state, .disconnected, "Nothing arriving later revives it")
        XCTAssertEqual(child(scan, "sub")?.state, .notScanned)
    }

    func testAFolderSwappedDuringTheScanIsNotRead() throws {
        let listing = basicTree()
        listing.hold("/S")
        let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { listing.listed.contains("/S") })
        listing.release("/S")
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertEqual(listing.expected["/S/sub"], try listing.entry(at: "/S/sub").identity, "Each folder is read only as the one seen")

        let swapped = basicTree()
        swapped.hold("/S")
        let second = DiskScanner(listing: swapped, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { swapped.listed.contains("/S") })
        swapped.replace("/S/sub")
        swapped.release("/S")
        XCTAssertTrue(second.wait(timeout: 5))
        XCTAssertEqual(child(second, "sub")?.state, .unreadable, "Something else at that path is not followed")
        XCTAssertEqual(second.summary(second.root)?.allocated, 4096)
    }

    func testStopBetweenStepsOfAHugeFolderStopsAtOnce() throws {
        let listing = FakeListing()
        listing.root(root)
        listing.folder(root, (0..<10_000).map { listing.file("f\($0)", 4096) })
        var stops = 0
        let big = DiskScan(generation: 99, scope: DiskScope(root: root, devices: [1]), listing: listing, workers: 1, clock: { 0 })
        big.afterMergeChunk = { stops += 1; if stops == 1 { big.stop() } }
        big.begin()
        XCTAssertTrue(big.wait(timeout: 5))
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(big.progress.state, .stopped)
        XCTAssertEqual(big.children(of: big.root).count, DiskScan.mergeChunk, "Nothing more is added after Stop")
        XCTAssertEqual(big.summary(big.root)?.state, .notScanned, "The folder is marked as not fully read")
    }

    // MARK: - Criterion 4: queries and rescanning one folder

    func testLargestFilesUnderAFolder() throws {
        let listing = FakeListing()
        listing.root(root)
        listing.folder(root, [listing.file("small", 4096), listing.dir("a"), listing.dir("b")])
        listing.folder("/S/a", [listing.file("big", 40_960), listing.dir("deep")])
        listing.folder("/S/a/deep", [listing.file("bigger", 81_920), listing.file("tiny", 512)])
        listing.folder("/S/b", [listing.file("mid", 20_480)])
        let scan = scan(listing)
        XCTAssertEqual(scan.largestFiles(under: scan.root, limit: 3).map(\.name), ["bigger", "big", "mid"])
        let a = try XCTUnwrap(child(scan, "a"))
        XCTAssertEqual(scan.largestFiles(under: a.id, limit: 10).map(\.name), ["bigger", "big", "tiny"], "Files only, inside a")
    }

    func testRescanningOneFolderUpdatesItAndItsParentsOnly() throws {
        let listing = basicTree()
        let scan = scan(listing)
        let sub = try XCTUnwrap(child(scan, "sub"))
        listing.folder("/S/sub", [listing.file("b.bin", 8192, logical: 5000), listing.file("c", 4096, logical: 10),
                                  listing.file("new", 40_960)])
        XCTAssertFalse(scan.rescan(try XCTUnwrap(child(scan, "a.txt")).id), "Only a folder can be rescanned")
        XCTAssertTrue(scan.rescan(sub.id))
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertEqual(scan.progress.state, .finished)
        let newSub = try XCTUnwrap(child(scan, "sub"))
        XCTAssertEqual(newSub.allocated, 53_248)
        XCTAssertEqual(newSub.files, 3)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 57_344)
        XCTAssertEqual(scan.summary(scan.root)?.files, 4)
        XCTAssertEqual(child(scan, "a.txt")?.allocated, 4096)
    }

    func testRescanKeepsHardLinkedFilesCountedOnce() throws {
        let listing = FakeListing()
        listing.root(root)
        let shared = listing.nextIdentity(device: 1)
        listing.folder(root, [listing.dir("sub"), listing.dir("other")])
        listing.folder("/S/sub", [listing.file("x", 4096, identity: shared, links: 2), listing.file("own", 4096)])
        listing.folder("/S/other", [listing.file("y", 4096, identity: shared, links: 2)])
        let scan = scan(listing)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 8192)
        XCTAssertTrue(scan.rescan(try XCTUnwrap(child(scan, "sub")).id))
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 8192, "Still one copy of the shared file after a rescan")
    }

    func testRescanAfterStopFinishesWhileAnOldReadIsStillHeld() throws {
        let listing = basicTree()
        listing.hold("/S/sub")
        let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { listing.listed.contains("/S/sub") })
        scan.stop()
        XCTAssertTrue(scan.rescan(scan.root))
        XCTAssertTrue(scan.wait(timeout: 5), "The rescan finishes without waiting for the old read")
        XCTAssertEqual(scan.progress.state, .finished)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 16_384)
        listing.release("/S/sub")
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 16_384, "The old read is refused when it arrives")
        XCTAssertEqual(scan.progress.files, 3)
    }

    func testRescanGivesASurvivingHardLinkTheSize() throws {
        let listing = FakeListing()
        listing.root(root)
        let shared = listing.nextIdentity(device: 1)
        listing.folder(root, [listing.dir("a"), listing.dir("b")])
        listing.folder("/S/a", [listing.file("x", 4096, identity: shared, links: 2)])
        listing.folder("/S/b", [listing.file("y", 4096, identity: shared, links: 2)])
        let scan = scan(listing, workers: 1)
        let a = try XCTUnwrap(child(scan, "a")), b = try XCTUnwrap(child(scan, "b"))
        XCTAssertEqual(child(scan, "x", in: a.id)?.state, .complete, "With one worker, a is read first")
        XCTAssertEqual(child(scan, "y", in: b.id)?.state, .counted)
        listing.folder("/S/a", [])
        XCTAssertTrue(scan.rescan(a.id))
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertEqual(child(scan, "y", in: b.id)?.state, .complete, "The remaining name now carries the file")
        XCTAssertEqual(child(scan, "b")?.allocated, 4096)
        XCTAssertEqual(scan.summary(scan.root)?.allocated, 4096)
    }

    func testRepeatedRescansReuseStorageAndOldIDsStopResolving() throws {
        let listing = basicTree()
        let scan = scan(listing)
        let sub = try XCTUnwrap(child(scan, "sub"))
        let oldFile = try XCTUnwrap(child(scan, "b.bin", in: sub.id))
        let stored = scan.storedNodes
        for _ in 0..<10 {
            XCTAssertTrue(scan.rescan(sub.id))
            XCTAssertTrue(scan.wait(timeout: 5))
        }
        XCTAssertEqual(scan.storedNodes, stored, "Rescanning the same folder does not grow storage")
        XCTAssertNil(scan.summary(oldFile.id), "An item from before the rescan is gone, not replaced by another")
        XCTAssertEqual(child(scan, "b.bin", in: sub.id)?.allocated, 8192)
    }

    func testQueriesLetGoOfTheLockBetweenSteps() throws {
        let listing = FakeListing()
        listing.root(root)
        listing.folder(root, (0..<2_000).map { listing.file("f\($0)", UInt64(4096 * ($0 + 1))) })
        let scan = scan(listing)
        scan.queryChunk = 100
        var steps = 0
        // Taking the lock inside the hook would hang if a query still held it.
        scan.afterQueryChunk = { steps += 1; _ = scan.progress }
        XCTAssertEqual(scan.children(of: scan.root).count, 2_000)
        XCTAssertGreaterThanOrEqual(steps, 19, "Twenty steps for one wide folder")
        steps = 0
        XCTAssertEqual(scan.largestFiles(under: scan.root, limit: 2).map(\.name), ["f1999", "f1998"])
        XCTAssertGreaterThanOrEqual(steps, 19)
    }

    func testLargestFilesStartsOverWhenARescanChangesTheTree() throws {
        let listing = FakeListing()
        listing.root(root)
        let shared = listing.nextIdentity(device: 1)
        listing.folder(root, [listing.dir("a"), listing.dir("b")])
        listing.folder("/S/a", [listing.file("x", 40_960, identity: shared, links: 2)])
        listing.folder("/S/b", [listing.file("y", 40_960, identity: shared, links: 2), listing.file("z", 4096)])
        let scan = scan(listing, workers: 1)
        let a = try XCTUnwrap(child(scan, "a"))
        listing.folder("/S/a", [])
        scan.queryChunk = 1
        var rescanned = false, steps = 0
        scan.afterQueryChunk = {
            steps += 1
            // Step 1 enters a, step 2 has just kept x as a candidate: rescan now.
            guard steps == 2, !rescanned else { return }
            rescanned = true
            XCTAssertTrue(scan.rescan(a.id))
            XCTAssertTrue(scan.wait(timeout: 5))
        }
        let names = scan.largestFiles(under: scan.root, limit: 10).map(\.name)
        XCTAssertTrue(rescanned)
        XCTAssertEqual(names, ["y", "z"], "One revision only: x is gone and y carries the shared file once")
    }

    func testNoRescanWhileScanningOrAfterADisconnect() throws {
        let listing = basicTree()
        listing.hold("/S/sub")
        let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(DiskScope(root: root, devices: [1]))
        XCTAssertTrue(eventually { listing.listed.contains("/S/sub") })
        XCTAssertFalse(scan.rescan(scan.root), "Not while the scan is running")
        scan.disconnect()
        listing.release("/S/sub")
        XCTAssertTrue(scan.wait(timeout: 1))
        XCTAssertFalse(scan.rescan(scan.root), "Not on a disk that went away")
    }
}

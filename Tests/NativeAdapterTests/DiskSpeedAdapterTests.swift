import XCTest
import Darwin
import BatteryBarCore
@testable import BatteryBarPlatform

final class DiskSpeedAdapterTests: XCTestCase {
    func testUncachedBufferAndRequestsArePageAligned() throws {
        let buffer = DiskSpeedBuffer()
        try buffer.access(count: DiskSpeedPolicy.chunk) { address,count in
            XCTAssertEqual(Int(bitPattern: address) % Int(getpagesize()), 0)
            XCTAssertEqual(count % Int(getpagesize()), 0)
        }
        XCTAssertThrowsError(try buffer.access(count: 7) { _,_ in })
    }

    func testExpensiveIdentityRunsOnlyBeforeAndAfterSixtyFourMiB() {
        let f = Fixture(); f.short = DiskSpeedPolicy.chunk; var identities = 0
        f.io.verifyIdentity = { identities += 1 }
        let result = DiskSpeedAdapter.run(io: f.io, payload: 64 * DiskSpeedPolicy.chunk, clock: { f.time }, cancelled: { false }, progress: { _ in })
        XCTAssertNotNil(result.result); XCTAssertEqual(identities, 2)
    }

    final class Fixture {
        var available = UInt64.max, time = 0.0, cancel = false, cleanup = true
        var events: [String] = [], stages: [DiskSpeedStage] = []
        var writeCount = 0, readCount = 0, short = 7, failFlush = false, changed = false
        lazy var io = DiskSpeedIO(validate: { [self] in
            events.append("validate"); if changed { throw DiskSpeedFailure.changed }; return available
        }, create: { [self] in events.append("create") }, write: { [self] count in
            events.append("write"); let n = min(count, short); writeCount += n; time += 0.1; return n
        }, flush: { [self] in events.append("flush"); time += 1; if failFlush { throw DiskSpeedFailure.io } },
        rewind: { [self] in events.append("rewind") }, read: { [self] count in
            events.append("read"); let n = min(count, short); readCount += n; time += 0.2; return n
        }, closeAndRemove: { [self] in events.append("close"); return cleanup })
        func run() -> DiskSpeedOutcome {
            DiskSpeedAdapter.run(io: io, payload: 20, clock: { self.time }, cancelled: { self.cancel },
                                 progress: { self.stages.append($0) })
        }
    }
    func testShortIOCompletesActualBytesAndFlushIsInWriteTime() throws {
        let f = Fixture(); let out = f.run(); let result = try XCTUnwrap(out.result)
        XCTAssertEqual(f.writeCount, 20); XCTAssertEqual(f.readCount, 20)
        XCTAssertEqual(result.writeMBps, 20 / 1.3 / 1_000_000, accuracy: 0.00000001)
        XCTAssertEqual(result.readMBps, 20 / 0.6 / 1_000_000, accuracy: 0.00000001)
        XCTAssertTrue(out.cleanupSucceeded); XCTAssertEqual(f.events.last, "close")
        XCTAssertEqual(f.stages, [.writing, .flushing, .reading, .cleanup])
    }
    func testCapacityAndIdentityFailureDoNotCreateScratch() {
        let f = Fixture(); f.available = DiskSpeedPolicy.reserve
        XCTAssertEqual(f.run().failure, .capacity); XCTAssertFalse(f.events.contains("create"))
        let g = Fixture(); g.changed = true
        XCTAssertEqual(g.run().failure, .changed); XCTAssertFalse(g.events.contains("create"))
        XCTAssertEqual(g.events.last, "close")
    }
    func testCancelDuringWriteClosesBeforeReturningAndNeverReads() {
        let f = Fixture(); f.io.write = { count in f.cancel = true; return count }
        let out = f.run()
        XCTAssertEqual(out.failure, .cancelled); XCTAssertNil(out.result)
        XCTAssertEqual(f.events.last, "close"); XCTAssertEqual(f.readCount, 0)
    }
    func testFlushFailureAndZeroProgressNeverProduceResult() {
        let f = Fixture(); f.failFlush = true
        XCTAssertEqual(f.run().failure, .io); XCTAssertEqual(f.readCount, 0)
        let g = Fixture(); g.short = 0
        XCTAssertEqual(g.run().failure, .io); XCTAssertEqual(g.events.last, "close")
    }
    func testDeadlineCapacityLossAndCleanupFailure() {
        let f = Fixture(); f.io.write = { count in f.time = 61; return count }
        XCTAssertEqual(f.run().failure, .timeout)
        let g = Fixture(); g.io.write = { count in g.available = 0; return min(1,count) }
        XCTAssertEqual(g.run().failure, .capacity)
        let h = Fixture(); h.cleanup = false
        let out = h.run(); XCTAssertNotNil(out.result); XCTAssertFalse(out.cleanupSucceeded)
    }
}

final class DiskSpeedScratchTests: XCTestCase {
    func testVolumeChangeAfterFirstChunkStopsAndRemovesOwnedFileAndDirectory() {
        let f=Files();f.changeAfterWrite=true;let scratch=f.scratch();var time=0.0
        let result=DiskSpeedAdapter.run(io:scratch.makeIO(),payload:64*DiskSpeedPolicy.chunk,clock:{time += 0.01;return time},cancelled:{false},progress:{_ in})
        XCTAssertEqual(result.failure,.changed);XCTAssertEqual(f.writeCalls,1);XCTAssertEqual(f.writes,DiskSpeedPolicy.chunk);XCTAssertEqual(f.reads,0)
        XCTAssertTrue(result.cleanupSucceeded);XCTAssertTrue(f.events.contains("remove:20:Haris Speed Test.tmp"))
        XCTAssertTrue(f.events.contains {$0.hasPrefix("remove:10:Haris Speed Test-")})
    }

    func testActualScratchSixtyFourMiBUsesTwoIdentityLookups() {
        let f=Files();var calls=0,time=0.0
        let scratch=DiskSpeedScratch(parent:10,identity:f.identity(10),diskID:"disk9",device:9,operations:f.ops,verifyIdentity:{calls += 1;return 9})
        let outcome=DiskSpeedAdapter.run(io:scratch.makeIO(),payload:64*DiskSpeedPolicy.chunk,clock:{time += 0.01;return time},cancelled:{false},progress:{_ in})
        XCTAssertNotNil(outcome.result);XCTAssertEqual(calls,2);XCTAssertEqual(f.writes,64*DiskSpeedPolicy.chunk);XCTAssertEqual(f.reads,64*DiskSpeedPolicy.chunk)
    }

    func testCleanupLocationContainsActualOwnedScratchName() throws {
        let f=Files();let scratch=DiskSpeedScratch(parent:10,identity:f.identity(10),diskID:"disk9",device:9,operations:f.ops,verifyIdentity:{9},volumeName:"Sample Disk",folderName:"Benchmarks")
        let io=scratch.makeIO();try io.create();defer{_ = io.closeAndRemove()}
        let name=try XCTUnwrap(f.events.first {$0.hasPrefix("mkdir:10:")}).dropFirst("mkdir:10:".count)
        XCTAssertTrue(io.cleanupLocation?.contains(String(name)) == true);XCTAssertTrue(io.cleanupLocation?.contains("Sample Disk") == true)
        XCTAssertTrue(io.cleanupLocation?.contains("Benchmarks") == true);XCTAssertTrue(io.cleanupLocation?.contains("Haris Speed Test.tmp") == true)
    }

    final class Files {
        var events: [String] = [], writes = 0, reads = 0, writeCalls = 0, changed = false, refuseOpen = false, failFlush = false, changeAfterWrite = false
        // msdos (FAT32 via FSKit) derives st_ino from the first cluster: a held descriptor and its name both report the new inode.
        var directoryInode: UInt64 = 20, fileInode: UInt64 = 30, fileLinks: nlink_t = 1, fileDevice: dev_t = 1, directoryDevice: dev_t = 1
        var renumberFileAfterWrite = false, renumberDirectoryAfterFileCreate = false, afterWrite: (Files) -> Void = { _ in }
        var swappedEntries: [Int32: UInt64] = [:] // holder fd -> inode of a different object now under the scratch name
        // Only cleanup calls entry(...), so the first call marks cleanup; listed held descriptors then report no attributes.
        var cleaning = false, hideAttributesDuringCleanup: Set<Int32> = []
        func identity(_ inode: UInt64) -> stat { var s = stat(); s.st_dev = 1; s.st_ino = inode; s.st_nlink = 1; return s }
        func held(_ fd: Int32) -> stat {
            var value = identity(fd == 20 ? directoryInode : fd == 30 ? fileInode : UInt64(fd))
            if fd == 10 && changed { value.st_dev = 2 }
            if fd == 20 { value.st_dev = directoryDevice }
            if fd == 30 { value.st_dev = fileDevice; value.st_nlink = fileLinks }
            return value
        }
        lazy var ops = DiskSpeedFileOperations(attributes: { [unowned self] fd in cleaning && hideAttributesDuringCleanup.contains(fd) ? nil : held(fd) }, filesystem: { _ in var fs = statfs(); fs.f_flags = UInt32(MNT_LOCAL); fs.f_bavail = 10000000; fs.f_bsize = 4096; return fs }, entry: { [unowned self] fd,_ in
            cleaning = true
            if let swapped = swappedEntries[fd] { return identity(swapped) }
            return held(fd == 10 ? 20 : 30)
        }, mkdir: { [unowned self] fd,name in events.append("mkdir:\(fd):\(name)"); return true }, open: { [unowned self] fd,name,flags,mode in
            events.append("open:\(fd):\(name)"); XCTAssertFalse(name.contains("/")); XCTAssertNotEqual(flags & O_NOFOLLOW, 0)
            if fd == 20 { XCTAssertNotEqual(flags & O_EXCL, 0); XCTAssertNotEqual(flags & O_CREAT, 0) }
            if fd == 20 && !refuseOpen && renumberDirectoryAfterFileCreate { directoryInode = 2020 }
            return refuseOpen ? -1 : (fd == 10 ? 20 : 30)
        }, noCache: { _ in true }, write: { [unowned self] fd,p,n in XCTAssertEqual(fd,30); XCTAssertEqual(Int(bitPattern:p) % Int(getpagesize()),0); writeCalls += 1; writes += n;if changeAfterWrite{changed=true};if renumberFileAfterWrite{fileInode=3030};afterWrite(self);return n }, read: { [unowned self] fd,_,n in XCTAssertEqual(fd,30); reads += n; return n }, flush: { [unowned self] _ in !failFlush }, rewind: { _ in true }, close: { [unowned self] fd in events.append("close:\(fd)"); return true }, remove: { [unowned self] fd,name,_ in events.append("remove:\(fd):\(name)"); return true })
        func scratch() -> DiskSpeedScratch { DiskSpeedScratch(parent:10,identity:identity(10),diskID:"disk9",device:9,operations:ops,verifyIdentity:{9}) }
    }
    private func runScratch(_ f: Files) -> DiskSpeedOutcome {
        var time = 0.0
        return DiskSpeedAdapter.run(io:f.scratch().makeIO(),payload:2*DiskSpeedPolicy.chunk,clock:{time += 0.01;return time},cancelled:{false},progress:{_ in})
    }
    func testFileInodeRenumberedAfterFirstWriteCompletesAndRemovesScratch() {
        let f=Files();f.renumberFileAfterWrite=true
        let outcome=runScratch(f)
        XCTAssertEqual(f.fileInode,3030,"Fixture renumbers the held file after its first write")
        XCTAssertNil(outcome.failure);XCTAssertNotNil(outcome.result)
        XCTAssertEqual(f.writes,2*DiskSpeedPolicy.chunk);XCTAssertEqual(f.reads,2*DiskSpeedPolicy.chunk)
        XCTAssertTrue(outcome.cleanupSucceeded)
        XCTAssertTrue(f.events.contains("remove:20:Haris Speed Test.tmp"))
        XCTAssertTrue(f.events.contains {$0.hasPrefix("remove:10:Haris Speed Test-")})
    }
    func testFolderInodeRenumberedAfterFileCreateStillRemovesFolder() {
        for renumberFile in [false,true] {
            let label="file renumbered too: \(renumberFile)"
            let f=Files();f.renumberDirectoryAfterFileCreate=true;f.renumberFileAfterWrite=renumberFile
            let outcome=runScratch(f)
            XCTAssertEqual(f.directoryInode,2020,"Fixture renumbers the held folder after the file is created in it")
            XCTAssertNil(outcome.failure,label);XCTAssertTrue(outcome.cleanupSucceeded,label)
            XCTAssertTrue(f.events.contains("remove:20:Haris Speed Test.tmp"),label)
            XCTAssertTrue(f.events.contains {$0.hasPrefix("remove:10:Haris Speed Test-")},label)
        }
    }
    func testCleanupLeavesASwappedNameAndReportsFailure() {
        for holder: Int32 in [20,10] { for renumber in [false,true] {
            let label="holder \(holder), renumbered: \(renumber)"
            let f=Files();f.renumberFileAfterWrite=renumber;f.renumberDirectoryAfterFileCreate=renumber;f.swappedEntries[holder]=99
            let outcome=runScratch(f)
            XCTAssertFalse(outcome.cleanupSucceeded,label)
            XCTAssertFalse(f.events.contains {$0.hasPrefix("remove:\(holder):")},label)
        } }
    }
    func testCleanupComparesNamesWithHeldDescriptorsNotCreationSnapshots() {
        // After a legitimate renumbering, an object under the name carrying the old creation-time inode is not the held object.
        for holder: Int32 in [20,10] {
            let f=Files();f.renumberFileAfterWrite=holder == 20;f.renumberDirectoryAfterFileCreate=holder == 10
            f.swappedEntries[holder]=holder == 20 ? 30 : 20
            let outcome=runScratch(f)
            XCTAssertFalse(outcome.cleanupSucceeded,"holder \(holder)")
            XCTAssertFalse(f.events.contains {$0.hasPrefix("remove:\(holder):")},"holder \(holder)")
        }
    }
    func testFolderIsRemovedBeforeItsHeldDescriptorCloses() {
        // While the folder descriptor stays open its inode cannot be reused, so a replacement cannot match the held identity.
        for renumber in [false,true] {
            let label="renumbered: \(renumber)"
            let f=Files();f.renumberFileAfterWrite=renumber;f.renumberDirectoryAfterFileCreate=renumber
            let outcome=runScratch(f)
            XCTAssertNil(outcome.failure,label);XCTAssertTrue(outcome.cleanupSucceeded,label)
            let removal=f.events.firstIndex {$0.hasPrefix("remove:10:Haris Speed Test-")},close=f.events.firstIndex(of:"close:20")
            XCTAssertNotNil(removal,label);XCTAssertNotNil(close,label)
            if let removal,let close { XCTAssertLessThan(removal,close,"Folder name removed while its descriptor is still open, \(label)") }
        }
    }
    func testCleanupWithUnreadableHeldDescriptorKeepsThatNameAndClosesEverything() {
        let cases: [(Int32, String)] = [(20,"remove:10:Haris Speed Test-"),(30,"remove:20:Haris Speed Test.tmp")]
        for (holder,removal) in cases { for renumber in [false,true] {
            let label="unreadable fd \(holder), renumbered: \(renumber)"
            let f=Files();f.renumberFileAfterWrite=renumber;f.renumberDirectoryAfterFileCreate=renumber;f.hideAttributesDuringCleanup=[holder]
            let outcome=runScratch(f)
            XCTAssertTrue(f.cleaning,"Fixture reaches cleanup, \(label)");XCTAssertNil(outcome.failure,label)
            XCTAssertFalse(outcome.cleanupSucceeded,label);XCTAssertFalse(f.events.contains {$0.hasPrefix(removal)},label)
            for close in ["close:30","close:20","close:10"] { XCTAssertTrue(f.events.contains(close),"\(close), \(label)") }
            XCTAssertEqual(f.events.last,"close:10",label)
        } }
    }
    func testRenumberedFileWithSecondLinkOrOtherDeviceStillStops() {
        let changes: [(String, (Files) -> Void)] = [("second link", { $0.fileLinks = 2 }), ("other device", { $0.fileDevice = 2 })]
        for (label, change) in changes {
            let f=Files();f.renumberFileAfterWrite=true;f.afterWrite=change
            let outcome=runScratch(f)
            XCTAssertEqual(outcome.failure,.changed,label);XCTAssertEqual(f.writeCalls,1,label);XCTAssertEqual(f.reads,0,label)
        }
    }
    func testCreateOnAnotherDeviceFailsAndCleanupNeverRemovesThatName() {
        // fd 20 / fd 30 attributes are read only once opened, so each knob takes effect right after that open.
        let cases: [(String, String, String, (Files) -> Void)] = [
            ("folder", "open:10:Haris Speed Test-", "remove:10:Haris Speed Test-", { $0.directoryDevice = 2 }),
            ("file", "open:20:Haris Speed Test.tmp", "remove:20:Haris Speed Test.tmp", { $0.fileDevice = 2 })]
        for (label, opened, removal, change) in cases {
            let f=Files();change(f)
            let outcome=runScratch(f)
            XCTAssertTrue(f.events.contains {$0.hasPrefix(opened)},"Fixture reaches the \(label) open")
            XCTAssertEqual(outcome.failure,.io,label);XCTAssertNil(outcome.result,label);XCTAssertEqual(f.writeCalls,0,label)
            XCTAssertFalse(f.events.contains {$0.hasPrefix(removal)},label)
            XCTAssertFalse(outcome.cleanupSucceeded,label);XCTAssertEqual(f.events.last,"close:10",label)
        }
    }
    func testScratchIsConfinedWritesPlannedBytesAndCleansOnSuccessAndFailure() {
        for failure in [false,true] {
            let f = Files(); f.failFlush = failure; let scratch = f.scratch(); var time = 0.0
            let outcome = DiskSpeedAdapter.run(io:scratch.makeIO(),payload:2 * DiskSpeedPolicy.chunk,clock:{time += 0.01;return time},cancelled:{false},progress:{_ in})
            XCTAssertEqual(f.writes,2 * DiskSpeedPolicy.chunk); XCTAssertEqual(f.reads,failure ? 0 : 2 * DiskSpeedPolicy.chunk)
            XCTAssertEqual(outcome.failure,failure ? .io : nil); XCTAssertTrue(outcome.cleanupSucceeded)
            XCTAssertTrue(f.events.contains("remove:20:Haris Speed Test.tmp")); XCTAssertTrue(f.events.contains {$0.hasPrefix("remove:10:Haris Speed Test-")}); XCTAssertEqual(f.events.last,"close:10")
            XCTAssertFalse(f.events.contains { $0.contains("/") })
        }
    }
    func testSymlinkStyleOpenRefusalAndChangedFolderNeverWrite() {
        let f = Files(); f.refuseOpen = true; let scratch = f.scratch(); let io = scratch.makeIO()
        XCTAssertThrowsError(try io.create()) { XCTAssertEqual($0 as? DiskSpeedFailure,.io) }; XCTAssertEqual(f.writeCalls,0); XCTAssertEqual(f.writes,0); _ = io.closeAndRemove()
        let g = Files(); let changed = g.scratch(); g.changed = true; let other = changed.makeIO()
        XCTAssertThrowsError(try other.validate()); XCTAssertEqual(g.writes,0); _ = other.closeAndRemove()
    }
}

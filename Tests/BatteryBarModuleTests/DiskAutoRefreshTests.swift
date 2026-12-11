import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Owner, 2026-10-20 (Issue #216): the Overview's Disk breakdown stays up to date
/// on its own, every six hours while the Mac charges, after a first Home or startup
/// disk scan. Since B8 step 6 (Issue #508, Q1-B) it rescans the whole startup disk.
/// Synthetic file systems, in-memory files and a fake scheduler only: nothing
/// reads the owner's disk, power state, preferences or the macOS scheduler.
final class DiskAutoRefreshTests: XCTestCase {
    typealias MemoryFile = DiskBreakdownTests.MemoryFile
    static let manualDate = Date(timeIntervalSince1970: 1_800_000_000)
    static let refreshDate = manualDate.addingTimeInterval(6 * 3_600)
    /// What the owner's own Home scan left: different from what the refresh finds.
    static let manual = DiskBreakdown(scope: "Home", date: manualDate, items: [.init(name: "Old", bytes: 7_000_000)])
    /// What a refresh of the fixture records: the startup disk, whose only item is Home, with Home's categories.
    static let refreshed = DiskBreakdown(scope: "Startup Disk", date: refreshDate, items: [.init(name: "Home", bytes: 11_000_000)],
        automatic: true, protected: [.init(path: "Documents", bytes: 3_000_000, date: refreshDate)],
        categories: [.init(kind: .appData, bytes: 5_000_000), .init(kind: .documents, bytes: 3_000_000),
                     .init(kind: .photosAndMedia, bytes: 3_000_000)])

    /// The startup disk "/": an empty Users and Home; /Home: Library 5 MB, Documents 3 MB, Movies 2 MB, Music 1 MB.
    final class Fixture {
        let listing = DiskFakeListing()
        let file = MemoryFile()
        let settings = MemoryFile()
        lazy var store = DiskBreakdownStore(persistence: file, settings: settings)
        var charging = true
        /// Full Disk Access, asked once per run.
        var access = true
        var accessChecks = 0
        var work: ((@escaping (DiskRefreshOutcome) -> Void) -> Void)?
        var schedules = 0
        var cancels = 0
        var drops = 0
        // Weak tracking preserves the tests that check when a scan is freed.
        private var workersStopped: [() -> Bool] = []
        func track(_ scan: DiskScan?) {
            workersStopped.append { [weak scan] in (scan?.runningWorkers ?? 0) == 0 }
        }
        /// When set, work for the main thread waits here instead of running soon.
        private let lock = NSLock()
        private var held: [() -> Void]?
        func holdMain() { lock.lock(); held = []; lock.unlock() }
        var heldCount: Int { lock.lock(); defer { lock.unlock() }; return held?.count ?? 0 }
        func flushMain() { lock.lock(); let work = held ?? []; held = nil; lock.unlock(); work.forEach { $0() } }
        lazy var environment = DiskRefreshEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" },
            onCharger: { [weak self] in self?.charging ?? false },
            schedule: { [weak self] work in
                guard let self else { return {} }
                self.schedules += 1
                self.work = work
                return { [weak self] in self?.cancels += 1 }
            },
            onMain: { [weak self] work in
                guard let self else { return }
                let guardedWork = { [weak self] in
                    guard let self else { return }
                    withExtendedLifetime(self) { work() }
                }
                self.lock.lock()
                if self.held != nil {
                    self.held!.append(guardedWork)
                    self.lock.unlock()
                } else {
                    self.lock.unlock()
                    DispatchQueue.main.async(execute: guardedWork)
                }
            },
            inBackground: { [weak self] in self?.drops += 1; $0() },
            now: { DiskAutoRefreshTests.refreshDate },
            fullDiskAccess: { [weak self] in
                guard let self else { return false }
                self.accessChecks += 1
                return self.access
            })
        lazy var refresh = DiskAutoRefresh(store: store, environment: environment)

        init(record: DiskBreakdown? = DiskAutoRefreshTests.manual, start: Bool = true) {
            listing.root("/")
            listing.folder("/", [listing.dir("Users"), listing.dir("Home")])
            listing.folder("/Users", [])
            let items: [(String, UInt64)] = [("Music", 1_000_000), ("Movies", 2_000_000), ("Documents", 3_000_000), ("Library", 5_000_000)]
            listing.folder("/Home", items.map { listing.dir($0.0) })
            for (name, bytes) in items { listing.folder("/Home/\(name)", [listing.file("f", bytes)]) }
            if let record { store.record(record) }
            if start { refresh.start() }
        }

        /// Runs the scheduled work; returns how it ended, waiting up to a few seconds.
        @discardableResult func fire(wait: Bool = true) -> (() -> DiskRefreshOutcome?) {
            var outcome: DiskRefreshOutcome?
            guard let work else { XCTFail("Nothing was scheduled"); return { nil } }
            work { outcome = $0 }
            track(refresh.running)
            if wait { settle { outcome != nil } }
            return { outcome }
        }
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(3)
            while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        /// A moment for anything that should not happen.
        func pause() { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        func cleanup() {
            refresh.shutdown()
            // Also unblock reads if a throwing assertion exited a test early.
            listing.release("/Home/Movies")
            listing.release("/Home/Library")
            // A stopped scan reports its outcome before its workers have exited.
            settle { workersStopped.allSatisfy { $0() } }
            XCTAssertTrue(workersStopped.allSatisfy { $0() }, "All scan workers ended before teardown")
            flushMain()
            // Workers can enqueue a final report just before exiting.
            var drained = false
            DispatchQueue.main.async { drained = true }
            settle { drained }
            XCTAssertTrue(drained, "Main-queue reports drained before teardown")
        }
    }

    // MARK: - 1. Only after a first Home or Startup Disk scan, every six hours

    func testTheScheduleIsSixHoursRepeatingAndStartsOnce() {
        let f = Fixture(); defer { f.cleanup() }
        f.refresh.start()
        XCTAssertEqual(f.schedules, 1, "Scheduled once")
        XCTAssertEqual(DiskAutoRefresh.interval, 6 * 3_600)
        let scheduler = DiskRefreshEnvironment.scheduler()
        XCTAssertEqual(scheduler.interval, 6 * 3_600)
        XCTAssertTrue(scheduler.repeats)
        XCTAssertEqual(scheduler.identifier, "com.bysamra.Haris.disk-breakdown")
    }

    func testARunRescansTheStartupDiskAndRecordsItAsAutomatic() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current, Self.refreshed)
        XCTAssertEqual(f.file.saves, 2, "Kept for the next launch")
        // B8 step 6 (Q1-B): the whole startup disk, so apps and macOS have their categories too.
        let g = Fixture(); defer { g.cleanup() }
        let l = g.listing
        l.folder("/", [l.dir("Applications"), l.dir("System"), l.dir("Users"), l.dir("Home")])
        l.folder("/Applications", [l.file("app", 6_000_000)])
        l.folder("/System", [l.file("kernel", 4_000_000)])
        XCTAssertEqual(g.fire()(), .finished)
        XCTAssertTrue(Set(l.reads).isSuperset(of: ["/", "/Applications", "/System", "/Home", "/Home/Library"]))
        XCTAssertEqual(g.store.current, DiskBreakdown(scope: "Startup Disk", date: Self.refreshDate, items: [
            .init(name: "Home", bytes: 11_000_000), .init(name: "Applications", bytes: 6_000_000), .init(name: "System", bytes: 4_000_000)],
            automatic: true, protected: [.init(path: "Documents", bytes: 3_000_000, date: Self.refreshDate)],
            categories: [.init(kind: .applications, bytes: 6_000_000), .init(kind: .appData, bytes: 5_000_000),
                         .init(kind: .system, bytes: 4_000_000), .init(kind: .documents, bytes: 3_000_000),
                         .init(kind: .photosAndMedia, bytes: 3_000_000)]))
    }

    func testNothingRunsBeforeAManualScan() {
        let f = Fixture(record: nil); defer { f.cleanup() }
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertNil(f.refresh.running, "No scan started")
        f.pause()
        XCTAssertNil(f.store.current)
    }

    func testABreakdownYoungerThanFiveHoursIsLeftAlone() {
        // The owner scanned an hour ago: a refresh deferred by that scan doesn't repeat it.
        let recent = DiskBreakdown(scope: "Home", date: Self.refreshDate.addingTimeInterval(-3_600), items: [.init(name: "Old", bytes: 7)])
        let f = Fixture(record: recent); defer { f.cleanup() }
        let outcome = f.fire(wait: false)
        XCTAssertEqual(outcome(), .finished)
        XCTAssertNil(f.refresh.running, "No scan started")
        f.pause()
        XCTAssertEqual(f.store.current, recent)
        // A clock set back leaves a breakdown "from the future": refreshed, not stuck.
        let ahead = DiskBreakdown(scope: "Home", date: Self.refreshDate.addingTimeInterval(86_400), items: [.init(name: "Old", bytes: 7)])
        let g = Fixture(record: ahead); defer { g.cleanup() }
        XCTAssertEqual(g.fire()(), .finished)
        XCTAssertEqual(g.store.current, Self.refreshed)
    }

    func testAStartupDiskBreakdownIsRefreshedToo() {
        let startup = DiskBreakdown(scope: "Startup Disk", date: Self.manualDate, items: [.init(name: "Users", bytes: 9)])
        let f = Fixture(record: startup); defer { f.cleanup() }
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current, Self.refreshed, "A scan of Home or of the startup disk starts the refresh")
    }

    func testAHomeFolderOnAnotherDiskIsNotEntered() {
        let f = Fixture(); defer { f.cleanup() }
        let l = f.listing
        l.folder("/", [l.dir("Applications"), l.dir("Users"), l.dir("Home", device: 2)])
        l.folder("/Applications", [l.file("app", 6_000_000)])
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertFalse(l.reads.contains("/Home"), "The Overview measures the startup disk only")
        XCTAssertEqual(f.store.current?.scope, "Startup Disk")
        XCTAssertEqual(f.store.current?.categories, [.init(kind: .applications, bytes: 6_000_000)])
    }

    // MARK: - 1.1.1 T1: never a folder prompt in the background

    static let protectedPaths = ["/Home/Desktop", "/Home/Documents", "/Home/Downloads", "/Home/Library/CloudStorage",
                                 "/Home/Library/Containers", "/Home/Library/Group Containers", "/Home/Library/Mobile Documents"]
    /// /Home: every protected place, Library 1 MB of its own with Caches 2 MB, Movies 2 MB, Music 1 MB.
    private func protectedHome(_ f: Fixture) {
        let l = f.listing
        l.folder("/Home", ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music"].map { l.dir($0) })
        l.folder("/Home/Library", ["CloudStorage", "Containers", "Group Containers", "Mobile Documents", "Caches"].map { l.dir($0) }
                 + [l.file("f", 1_000_000)])
        for (path, bytes) in [("Desktop", 1_000_000), ("Documents", 3_000_000), ("Downloads", 1_000_000), ("Movies", 2_000_000),
                              ("Music", 1_000_000), ("Library/CloudStorage", 1_000_000), ("Library/Containers", 4_000_000),
                              ("Library/Group Containers", 1_000_000), ("Library/Mobile Documents", 2_000_000),
                              ("Library/Caches", 2_000_000)] as [(String, UInt64)] {
            l.folder("/Home/\(path)", [l.file("f", bytes)])
        }
    }

    func testWithoutFullDiskAccessARefreshEntersNoProtectedPlace() {
        let f = Fixture(); defer { f.cleanup() }
        protectedHome(f)
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.accessChecks, 1, "Asked once, when the run starts")
        let reads = Set(f.listing.reads)
        for path in Self.protectedPaths { XCTAssertFalse(reads.contains(path), "\(path) is never entered") }
        XCTAssertTrue(reads.isSuperset(of: ["/Home", "/Home/Library", "/Home/Library/Caches", "/Home/Movies"]),
                      "Everything else is still read")
    }

    /// SC-006 on the startup disk: another user's Home refuses to list and counts nothing, and the run goes on.
    func testWithoutFullDiskAccessTheStartupDiskScanAsksForNothing() {
        let last = DiskBreakdown(scope: "Startup Disk", date: Self.manualDate, items: [.init(name: "Users", bytes: 9)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        protectedHome(f)
        let l = f.listing
        // As macOS sets them: another Home lists, but its own folders refuse; a guest's refuses outright.
        l.folder("/Users", [l.dir("other"), l.dir("guest"), l.dir("Shared")])
        l.folder("/Users/other", ["Desktop", "Documents", "Library"].map { l.dir($0) })
        for name in ["Desktop", "Documents", "Library"] { l.fail("/Users/other/\(name)", .denied) }
        l.fail("/Users/guest", .denied)
        l.folder("/Users/Shared", [l.file("f", 2_000_000)])
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        let reads = Set(l.reads)
        for path in Self.protectedPaths { XCTAssertFalse(reads.contains(path), "\(path) is never entered") }
        XCTAssertTrue(reads.isSuperset(of: ["/", "/Users", "/Users/Shared", "/Home", "/Home/Library/Caches"]), "Everything else is read")
        let record = f.store.current
        XCTAssertEqual(record?.scope, "Startup Disk")
        XCTAssertEqual(record?.categories, [.init(kind: .documents, bytes: 6_000_000, since: Self.manualDate),
                                            .init(kind: .appData, bytes: 3_000_000), .init(kind: .photosAndMedia, bytes: 3_000_000),
                                            .init(kind: .otherUsers, bytes: 2_000_000)],
                       "Documents at its last measured size; the refused folders count nothing")
        XCTAssertEqual(record?.protected, [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        XCTAssertEqual(record?.unmeasured, true, "Desktop, Downloads and the rest were never measured")
    }

    /// Without Home's real path its protected places can't be named, so nothing is scanned without access.
    func testAHomeWhoseRealPathIsUnknownIsNotScannedWithoutAccess() {
        let f = Fixture(); defer { f.cleanup() }
        protectedHome(f)
        f.listing.unresolvable = ["/Home"]
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertNil(f.refresh.running)
        f.pause()
        XCTAssertEqual(f.listing.reads, [], "Not even the startup disk is read")
        XCTAssertEqual(f.store.current, Self.manual)
        // With access nothing is skipped, so the path as given will do.
        f.access = true
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.scope, "Startup Disk")
    }

    /// Home's path as the scan sees it: a link to Home is followed before the protected places are named.
    func testProtectedPlacesAreFoundThroughALinkToHome() {
        let f = Fixture(start: false); defer { f.cleanup() }
        protectedHome(f)
        f.listing.links["/Users/me"] = "/Home"
        f.environment.homePath = { "/Users/me" }
        f.refresh.start()
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        let reads = Set(f.listing.reads)
        for path in Self.protectedPaths { XCTAssertFalse(reads.contains(path), "\(path) is never entered") }
        XCTAssertEqual(f.store.current?.categories, [.init(kind: .appData, bytes: 3_000_000), .init(kind: .photosAndMedia, bytes: 3_000_000)],
                       "Home's categories, found by its real path")
    }

    /// The data volume is reached through "/" once, never again by its own path.
    func testTheDataVolumeIsNotScannedTwice() {
        let f = Fixture(); defer { f.cleanup() }
        let l = f.listing
        l.folder("/", [l.dir("System"), l.dir("Users"), l.dir("Home")])
        l.folder("/System", [l.dir("Volumes"), l.file("kernel", 4_000_000)])
        l.folder("/System/Volumes", [l.dir("Data")])
        l.folder("/System/Volumes/Data", [l.dir("Home")])
        l.folder("/System/Volumes/Data/Home", [l.file("again", 50_000_000)])
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertFalse(l.reads.contains("/System/Volumes/Data"))
        XCTAssertEqual(f.store.current?.categories?.first(where: { $0.kind == .system }), .init(kind: .system, bytes: 4_000_000),
                       "Home is not counted again inside macOS")
    }

    func testWithFullDiskAccessARefreshReadsEverything() {
        let f = Fixture(); defer { f.cleanup() }
        protectedHome(f)
        f.access = true
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertTrue(Set(f.listing.reads).isSuperset(of: Self.protectedPaths))
        XCTAssertEqual(f.store.current?.categories, [.init(kind: .appData, bytes: 8_000_000), .init(kind: .documents, bytes: 5_000_000),
                                                     .init(kind: .cloudFiles, bytes: 3_000_000), .init(kind: .photosAndMedia, bytes: 3_000_000)],
                       "Nothing carried: no date")
        XCTAssertEqual(f.store.current?.protected, ProtectedPlaces.paths.map { path in
            let bytes: UInt64 = ["Documents": 3_000_000, "Library/Containers": 4_000_000, "Library/Mobile Documents": 2_000_000][path] ?? 1_000_000
            return DiskBreakdown.Protected(path: path, bytes: bytes, date: Self.refreshDate)
        }, "Every place measured now")
    }

    func testASkippedPlaceKeepsItsLastMeasuredSizeInItsItem() {
        let measured = Self.manualDate
        let older = measured.addingTimeInterval(-86_400)
        let last = DiskBreakdown(scope: "Home", date: measured, items: [.init(name: "Old", bytes: 7)], protected: [
            .init(path: "Documents", bytes: 6_000_000, date: measured),
            .init(path: "Library/Containers", bytes: 8_000_000, date: measured),
            .init(path: "Library/Mobile Documents", bytes: 1_000_000, date: older),
            .init(path: "Downloads", bytes: 9_000_000, date: measured),
            .init(path: "Library/Group Containers", bytes: 5_000_000, date: measured)])
        let f = Fixture(record: last); defer { f.cleanup() }
        let l = f.listing
        l.folder("/Home", ["Documents", "Library", "Movies", "Music"].map { l.dir($0) })
        l.folder("/Home/Library", [l.dir("Containers"), l.dir("Mobile Documents"), l.dir("Caches"), l.file("f", 1_000_000)])
        for (path, bytes) in [("Documents", 3_000_000), ("Movies", 2_000_000), ("Music", 1_000_000), ("Library/Containers", 4_000_000),
                              ("Library/Mobile Documents", 2_000_000), ("Library/Caches", 2_000_000)] as [(String, UInt64)] {
            l.folder("/Home/\(path)", [l.file("f", bytes)])
        }
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current, DiskBreakdown(scope: "Startup Disk", date: Self.refreshDate, items: [
            .init(name: "Home", bytes: 21_000_000, since: older)], automatic: true, protected: [
            .init(path: "Documents", bytes: 6_000_000, date: measured),
            .init(path: "Library/Containers", bytes: 8_000_000, date: measured),
            .init(path: "Library/Mobile Documents", bytes: 1_000_000, date: older)], categories: [
            .init(kind: .appData, bytes: 11_000_000, since: measured), .init(kind: .documents, bytes: 6_000_000, since: measured),
            .init(kind: .photosAndMedia, bytes: 3_000_000), .init(kind: .cloudFiles, bytes: 1_000_000, since: older)]),
            "App data is 3 MB read plus 9 MB carried, dated by its oldest part; Downloads and Group Containers are gone, so dropped")
    }

    func testAPlaceNeverMeasuredIsLeftOutWithoutAccess() {
        let f = Fixture(); defer { f.cleanup() }
        protectedHome(f)
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories, [.init(kind: .appData, bytes: 3_000_000), .init(kind: .photosAndMedia, bytes: 3_000_000)])
        XCTAssertEqual(f.store.current?.protected, [], "Nothing measured yet")
        XCTAssertEqual(f.store.current?.unmeasured, true)
    }

    func testAnUnreadablePlaceKeepsItsLastSizeEvenWithAccess() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        f.listing.fail("/Home/Documents", .denied)
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories?.first(where: { $0.kind == .documents }),
                       .init(kind: .documents, bytes: 6_000_000, since: Self.manualDate))
        XCTAssertEqual(f.store.current?.protected, [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
    }

    func testAPlaceReadExceptForSomethingInsideCountsAsMeasured() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        f.listing.folder("/Home/Documents", [f.listing.file("f", 3_000_000), f.listing.dir("Private")])
        f.listing.fail("/Home/Documents/Private", .denied)
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories?.first(where: { $0.kind == .documents }), .init(kind: .documents, bytes: 3_000_000),
                       "What could be read is today's size, not an old one")
        XCTAssertEqual(f.store.current?.protected, [.init(path: "Documents", bytes: 3_000_000, date: Self.refreshDate)])
    }

    func testAProtectedPlaceIsSkippedWhateverItsCase() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        let l = f.listing
        l.ignoresCase = true
        l.folder("/Home", [l.dir("documents"), l.dir("Library"), l.dir("Movies")])
        l.folder("/Home/Library", [l.dir("mobile documents"), l.file("f", 1_000_000)])
        l.folder("/Home/documents", [l.file("f", 3_000_000)])
        l.folder("/Home/Library/mobile documents", [l.file("f", 2_000_000)])
        l.folder("/Home/Movies", [l.file("f", 2_000_000)])
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertFalse(f.listing.reads.contains("/Home/documents"), "The disk ignores case, so this is Documents")
        XCTAssertFalse(f.listing.reads.contains("/Home/Library/mobile documents"))
        XCTAssertEqual(f.store.current?.categories, [.init(kind: .documents, bytes: 6_000_000, since: Self.manualDate),
                                                     .init(kind: .photosAndMedia, bytes: 2_000_000), .init(kind: .appData, bytes: 1_000_000)])
        XCTAssertEqual(f.store.current?.protected, [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
    }

    func testOnADiskThatMindsCaseOnlyTheExactPlaceIsProtected() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        func home(_ f: Fixture) {
            let l = f.listing
            l.folder("/Home", [l.dir("Documents"), l.dir("documents"), l.dir("Library"), l.dir("Movies")])
            for (name, bytes) in [("Documents", 6_000_000), ("documents", 9_000_000), ("Library", 1_000_000), ("Movies", 2_000_000)]
                as [(String, UInt64)] { l.folder("/Home/\(name)", [l.file("f", bytes)]) }
        }
        let f = Fixture(record: last); defer { f.cleanup() }
        home(f)
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertFalse(f.listing.reads.contains("/Home/Documents"))
        XCTAssertTrue(f.listing.reads.contains("/Home/documents"), "Another folder: read as usual")
        XCTAssertEqual(f.store.current?.categories, [.init(kind: .documents, bytes: 6_000_000, since: Self.manualDate),
                                                     .init(kind: .photosAndMedia, bytes: 2_000_000), .init(kind: .appData, bytes: 1_000_000)],
                       "The other folder is no category's")
        let g = Fixture(); defer { g.cleanup() }
        home(g)
        XCTAssertEqual(g.fire()(), .finished)
        XCTAssertEqual(g.store.current?.protected, [.init(path: "Documents", bytes: 6_000_000, date: Self.refreshDate)],
                       "Measured from Documents itself, not the larger documents")
    }

    func testANestedUnreadPlacesOwnSizeIsNotCountedTwice() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Library/Containers", bytes: 8_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        let l = f.listing
        let containers = DiskEntry(name: "Containers", kind: .directory, identity: l.sharedIdentity(), logical: 4_096, allocated: 4_096, links: 2)
        l.folder("/Home/Library", [containers, l.file("f", 1_000_000)])
        l.fail("/Home/Library/Containers", .denied)
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories?.first, .init(kind: .appData, bytes: 9_000_000, since: Self.manualDate),
                       "1 MB read plus 8 MB carried; the unread folder's own 4 KB is replaced")
    }

    func testAPlaceInsideAnUnreadableFolderKeepsItsLastSize() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Library/Containers", bytes: 8_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        f.listing.fail("/Home/Library", .denied)
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories?.first, .init(kind: .appData, bytes: 8_000_000, since: Self.manualDate),
                       "Unseen is not gone")
        XCTAssertEqual(f.store.current?.protected, [.init(path: "Documents", bytes: 3_000_000, date: Self.refreshDate),
                                                    .init(path: "Library/Containers", bytes: 8_000_000, date: Self.manualDate)])
    }

    func testAPlaceWhoseDetailsCantBeReadKeepsItsLastSize() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        let l = f.listing
        let unknown = DiskEntry(name: "Documents", kind: .other, identity: l.sharedIdentity(), logical: 0, allocated: 0, readable: false)
        l.folder("/Home", [l.dir("Library"), unknown, l.dir("Movies"), l.dir("Music")])
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories?.first(where: { $0.kind == .documents }),
                       .init(kind: .documents, bytes: 6_000_000, since: Self.manualDate))
        XCTAssertEqual(f.store.current?.protected, last.protected)
    }

    func testAnUnreadPlacesOwnSizeIsNotCountedTwice() {
        let last = DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)],
                                 protected: [.init(path: "Documents", bytes: 6_000_000, date: Self.manualDate)])
        let f = Fixture(record: last); defer { f.cleanup() }
        let l = f.listing
        let documents = DiskEntry(name: "Documents", kind: .directory, identity: l.sharedIdentity(), logical: 4_096, allocated: 4_096, links: 2)
        l.folder("/Home", [l.dir("Library"), documents, l.dir("Movies"), l.dir("Music")])
        l.fail("/Home/Documents", .denied)
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.store.current?.categories?.first(where: { $0.kind == .documents }),
                       .init(kind: .documents, bytes: 6_000_000, since: Self.manualDate),
                       "The old size replaces the folder's own 4 KB, it isn't added to it")
    }

    func testAccessIsAskedAgainOnEveryRun() {
        let f = Fixture(); defer { f.cleanup() }
        protectedHome(f)
        f.access = false
        XCTAssertEqual(f.fire()(), .finished)
        f.store.record(DiskBreakdown(scope: "Home", date: Self.manualDate, items: [.init(name: "Old", bytes: 7)]))
        f.access = true
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertEqual(f.accessChecks, 2)
        XCTAssertTrue(Set(f.listing.reads).isSuperset(of: Self.protectedPaths), "Granted later: read on the next run")
    }

    func testAFileFromBeforeProtectedSizesStillReads() throws {
        let old = #"{"scope":"Home","date":0,"automatic":true,"items":[{"name":"Library","bytes":5}]}"#
        let file = MemoryFile(); file.data = Data(old.utf8)
        let current = DiskBreakdownStore(persistence: file).current
        XCTAssertEqual(current?.items, [.init(name: "Library", bytes: 5)])
        XCTAssertNil(current?.protected)
        let saved = MemoryFile()
        let record = DiskBreakdown(scope: "Home", date: Self.refreshDate, items: [.init(name: "Library", bytes: 5, since: Self.manualDate)],
                                   automatic: true, protected: [.init(path: "Documents", bytes: 3, date: Self.manualDate)])
        DiskBreakdownStore(persistence: saved).record(record)
        XCTAssertEqual(DiskBreakdownStore(persistence: saved).current, record, "Read back unchanged")
    }

    func testTheLiveRefreshAsksTheRealProbe() {
        // Only checks the wiring: the live closure is never called here.
        XCTAssertNotNil(DiskRefreshEnvironment.live().fullDiskAccess)
    }

    // MARK: - 2. Charger only, low priority, never beside the Disk page

    func testOnBatteryItWaitsForTheCharger() {
        let f = Fixture(); defer { f.cleanup() }
        f.charging = false
        XCTAssertEqual(f.fire()(), .deferred, "Tried again later")
        XCTAssertNil(f.refresh.running)
        f.pause()
        XCTAssertEqual(f.store.current, Self.manual)
    }

    func testUnpluggingStopsARefreshAndNothingIsRecorded() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        XCTAssertNotNil(f.refresh.running, "Reading")
        f.refresh.powerChanged()
        XCTAssertNil(outcome(), "Still on the charger: it goes on")
        f.charging = false
        f.refresh.powerChanged()
        XCTAssertEqual(outcome(), .deferred)
        XCTAssertNil(f.refresh.running)
        f.listing.release("/Home/Movies")
        f.pause()
        XCTAssertEqual(f.store.current, Self.manual, "A stopped refresh records nothing")
    }

    func testItScansAtLowPriority() {
        XCTAssertEqual(DiskAutoRefresh.quality, .utility)
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        XCTAssertNotNil(f.refresh.running)
        XCTAssertEqual(f.refresh.scannerQuality, .utility, "Below the Disk page's .userInitiated")
        f.listing.release("/Home/Movies")
        f.settle { outcome() != nil }
        XCTAssertEqual(outcome(), .finished)
        XCTAssertNil(f.refresh.running)
    }

    func testItNeverStartsWhileTheDiskPageScans() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Library")
        let page = DiskScanner(listing: f.listing, workers: 1).start(try DiskScope.folder("/Home", listing: f.listing))
        f.track(page)
        f.store.pageStarted(page)
        f.settle { f.listing.isWaiting("/Home/Library") }
        XCTAssertEqual(f.fire()(), .deferred)
        XCTAssertNil(f.refresh.running)
        page.stop()
        f.listing.release("/Home/Library")
    }

    func testADiskPageScanStopsARefresh() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        // The Disk page itself: its Scan button tells the shared record.
        let environment = DiskEnvironment(listing: f.listing, workers: 1, clock: { 0 }, homePath: { "/Home" },
            externalVolumes: { [] }, chooseFolder: { nil }, volumeUsage: { _ in nil },
            startTicker: { _, _ in {} }, observeUnmount: { _ in {} })
        let disk = DiskController(environment: environment, breakdown: { f.store })
        defer { disk.shutdown() }
        disk.attach()
        let scan = try XCTUnwrap(all(disk.view).first { $0.accessibilityIdentifier() == "disk.scan" } as? NSButton)
        _ = (scan.target as? NSObject)?.perform(scan.action, with: scan)
        f.track(disk.scan)
        XCTAssertEqual(outcome(), .deferred, "The page's scan comes first")
        XCTAssertNil(f.refresh.running)
        f.listing.release("/Home/Movies")
        XCTAssertTrue(disk.scan?.wait(timeout: 5) ?? false)
    }

    // MARK: - 3. Light on memory

    func testTheScanIsLetGoRightAfterItsTopThreeAreKept() {
        let f = Fixture(); defer { f.cleanup() }
        weak var held: DiskScan?
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        held = f.refresh.running
        XCTAssertNotNil(held)
        f.listing.release("/Home/Movies")
        f.settle { outcome() != nil }
        XCTAssertEqual(outcome(), .finished)
        XCTAssertNil(f.refresh.running, "Not kept by the refresh")
        XCTAssertEqual(f.drops, 1, "Dropped off the main thread")
        f.settle { held == nil }
        XCTAssertNil(held, "The whole tree is freed")
        XCTAssertEqual(f.store.current?.scope, "Startup Disk", "Recorded")
    }

    func testALateReportDoesNotKeepTheScanAlive() {
        let f = Fixture(); defer { f.cleanup() }
        f.holdMain()
        let outcome = f.fire(wait: false)
        weak var held = f.refresh.running
        f.settle { f.heldCount == 1 }
        XCTAssertEqual(f.heldCount, 1, "The finished scan's report waits for the main thread")
        f.refresh.shutdown()
        XCTAssertEqual(outcome(), .finished)
        f.settle { held == nil }
        XCTAssertNil(held, "Freed where the refresh let it go, not by the waiting report")
        f.flushMain()
        XCTAssertEqual(f.store.current, Self.manual, "A report after shutdown records nothing")
    }

    func testAStartupDiskFoundUnreadableEndsTheRun() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.fail("/", .denied)
        XCTAssertEqual(f.fire()(), .finished, "The scheduler hears of it")
        XCTAssertNil(f.refresh.running)
        XCTAssertEqual(f.store.current, Self.manual, "Nothing recorded")
        f.listing.folder("/", [f.listing.dir("Users"), f.listing.dir("Home")])
        XCTAssertEqual(f.fire()(), .finished, "The next run reads again")
        XCTAssertEqual(f.store.current, Self.refreshed)
    }

    // MARK: - 5. Keep it up to date

    func testTheSwitchIsOnByDefaultAndKeptInItsOwnFile() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertTrue(f.store.keepUpToDate, "On by default")
        var told = 0
        let token = f.store.observe { told += 1 }
        XCTAssertTrue(f.store.setKeepUpToDate(false))
        XCTAssertFalse(f.store.keepUpToDate)
        XCTAssertEqual(told, 1, "Settings hears of it")
        XCTAssertEqual(f.settings.saves, 1)
        XCTAssertEqual(f.file.saves, 1, "The breakdown itself is untouched")
        f.store.removeObserver(token)
        let reopened = DiskBreakdownStore(persistence: f.file, settings: f.settings)
        XCTAssertFalse(reopened.keepUpToDate, "Kept for the next launch")
        XCTAssertEqual(reopened.current, Self.manual)
    }

    func testASwitchThatCannotBeSavedStaysAsItWas() {
        final class Refusing: DiskBreakdownPersistence {
            func load() throws -> Data? { nil }
            func save(_ data: Data) throws { throw CocoaError(.fileWriteNoPermission) }
        }
        let store = DiskBreakdownStore(persistence: MemoryFile(), settings: Refusing())
        XCTAssertFalse(store.setKeepUpToDate(false))
        XCTAssertTrue(store.keepUpToDate)
    }

    func testARecordTellsItsObservers() {
        let f = Fixture(); defer { f.cleanup() }
        var told = 0
        f.store.observe { told += 1 }
        f.store.record(Self.manual)
        XCTAssertEqual(told, 1)
    }

    func testTurningItOffStopsARefreshAndLaterRunsDoNothing() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        f.store.setKeepUpToDate(false)
        XCTAssertEqual(outcome(), .finished)
        XCTAssertNil(f.refresh.running)
        f.listing.release("/Home/Movies")
        f.pause()
        XCTAssertEqual(f.store.current, Self.manual)
        XCTAssertEqual(f.fire()(), .finished)
        XCTAssertNil(f.refresh.running)
        f.pause()
        XCTAssertEqual(f.store.current, Self.manual)
    }

    // MARK: - 6. Shutdown

    func testShutdownStopsTheScheduleAndARefresh() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        f.refresh.shutdown()
        XCTAssertEqual(f.cancels, 1)
        XCTAssertEqual(outcome(), .finished)
        f.listing.release("/Home/Movies")
        f.pause()
        XCTAssertEqual(f.store.current, Self.manual)
        f.refresh.start()
        XCTAssertEqual(f.schedules, 1, "Not again after shutdown")
    }

    // MARK: - 4. Words

    func testHowLongAgoAndWhen() {
        let now = Self.manualDate
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-20), now: now), "just now")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(5), now: now), "just now", "A clock set back")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-60), now: now), "1 minute ago")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-59 * 60), now: now), "59 minutes ago")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-3_600), now: now), "1 hour ago")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-2 * 3_600 - 59), now: now), "2 hours ago")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-86_400), now: now), "1 day ago")
        XCTAssertEqual(DiskBreakdown.ago(now.addingTimeInterval(-3 * 86_400), now: now), "3 days ago")
        let utc = TimeZone(identifier: "UTC")!
        // 2027-01-15 08:00 UTC.
        XCTAssertEqual(DiskBreakdown.when(now, now: now.addingTimeInterval(3_600), timeZone: utc), "today at 8:00 AM")
        XCTAssertEqual(DiskBreakdown.when(now, now: now.addingTimeInterval(86_400), timeZone: utc), "yesterday at 8:00 AM")
        XCTAssertEqual(DiskBreakdown.when(now, now: now.addingTimeInterval(3 * 86_400), timeZone: utc), "Jan 15 at 8:00 AM")
    }

    func testAnOlderFileWithoutTheFlagStillReads() throws {
        let old = #"{"scope":"Home","date":0,"items":[{"name":"Library","bytes":5}]}"#
        let file = MemoryFile(); file.data = Data(old.utf8)
        let store = DiskBreakdownStore(persistence: file)
        XCTAssertEqual(store.current?.items.first?.name, "Library")
        XCTAssertNotEqual(store.current?.automatic, true, "Counted as the owner's own scan")
        let saved = MemoryFile()
        DiskBreakdownStore(persistence: saved).record(Self.refreshed)
        XCTAssertEqual(DiskBreakdownStore(persistence: saved).current, Self.refreshed, "The flag is kept")
    }

    // MARK: - Wiring

    func testTheAppStartsItAndPassesOnChargerChanges() throws {
        let f = Fixture(start: false); defer { f.cleanup() }
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], diskBreakdown: f.store, diskRefresh: f.refresh)
        try app.startMonitoring()
        defer { (app.topbarCommands as? TopbarController)?.shutdown() }
        XCTAssertEqual(f.schedules, 1, "Scheduled at launch")
        f.listing.hold("/Home/Movies")
        let outcome = f.fire(wait: false)
        f.settle { f.listing.isWaiting("/Home/Movies") }
        f.charging = false
        app.powerSourceChanged()
        XCTAssertEqual(outcome(), .deferred, "The app tells it of the charger")
        f.listing.release("/Home/Movies")
    }

    func testQuittingStopsIt() throws {
        let f = Fixture(start: false); defer { f.cleanup() }
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], diskBreakdown: f.store, diskRefresh: f.refresh)
        try app.startMonitoring()
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        f.pause()
        XCTAssertEqual(f.cancels, 1)
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
}

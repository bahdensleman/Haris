import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Owner, 2026-10-20 (Issue #213): the Overview's Disk card shows what uses space,
/// from the last whole Home or Startup Disk scan on the Disk page. Synthetic file
/// systems and in-memory storage only: no real disk, files or preferences.
final class DiskBreakdownTests: XCTestCase {
    private static let scanDate = Date(timeIntervalSince1970: 1_800_000_000)
    private let wall = Date(timeIntervalSince1970: 1234)

    final class MemoryFile: DiskBreakdownPersistence {
        var data: Data?
        var saves = 0
        var unreadable = false
        func load() throws -> Data? {
            if unreadable { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
        func save(_ data: Data) throws { saves += 1; self.data = data }
    }

    /// /Home: Library 5 MB, Documents 3 MB, Movies 2 MB, Music 1 MB, notes 500 KB.
    /// /: Users 9 MB, System 7 MB, Applications 4 MB, Library 1 MB.
    /// /Volumes/Backup: Stuff 8 MB. /Pick: Big 9 MB.
    private final class Disk {
        let listing = DiskFakeListing()
        let file = MemoryFile()
        lazy var store = DiskBreakdownStore(persistence: file)
        var chosen: String? = "/Pick"
        var ticks: [() -> Void] = []
        /// When set, work for the main thread waits here instead of running at once.
        var queued: [() -> Void]?
        var unmount: ((String) -> Void)?
        lazy var environment = DiskEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" },
            externalVolumes: { [DiskVolume(name: "Backup", path: "/Volumes/Backup")] },
            chooseFolder: { [unowned self] in chosen }, volumeUsage: { _ in nil },
            startTicker: { [unowned self] _, tick in ticks.append(tick); return {} },
            observeUnmount: { [unowned self] in unmount = $0; return {} }, inBackground: { $0() },
            onMain: { [unowned self] work in if queued != nil { queued!.append(work) } else { work() } },
            now: { DiskBreakdownTests.scanDate })
        lazy var controller = DiskController(environment: environment, breakdown: { [unowned self] in store })

        init() {
            func tree(_ path: String, _ items: [(String, UInt64)]) {
                listing.root(path)
                listing.folder(path, items.map { listing.dir($0.0) })
                for (name, bytes) in items { listing.folder(DiskFakeListing.join(path, name), [listing.file("f", bytes)]) }
            }
            tree("/Home", [("Library", 5_000_000), ("Documents", 3_000_000), ("Movies", 2_000_000), ("Music", 1_000_000)])
            // Listed smallest first, so only sorting puts the largest first.
            listing.folder("/Home", [listing.file("notes", 500_000), listing.dir("Music"), listing.dir("Movies"),
                                     listing.dir("Documents"), listing.dir("Library")])
            tree("/", [("Users", 9_000_000), ("System", 7_000_000), ("Applications", 4_000_000), ("Library", 1_000_000)])
            tree("/Volumes/Backup", [("Stuff", 8_000_000)])
            tree("/Pick", [("Big", 9_000_000)])
            controller.attach()
        }
        func cleanup() { controller.shutdown() }
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    private func find<T: NSView>(_ root: NSView, _ id: String, as type: T.Type = T.self) -> T? {
        all(root).first { $0.accessibilityIdentifier() == id } as? T
    }
    private func fire(_ control: NSControl?) {
        guard let control, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("Control has no action")
        }
        _ = target.perform(action, with: control)
    }
    private func choose(_ d: Disk, _ title: String) {
        guard let popup = find(d.controller.view, "disk.scope", as: NSPopUpButton.self) else { return XCTFail("No scope menu") }
        XCTAssertNotNil(popup.item(withTitle: title), "Offers \(title)")
        popup.selectItem(withTitle: title)
        fire(popup)
    }
    /// Chooses a scope, presses Scan and lets the scan end.
    private func scan(_ d: Disk, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        choose(d, title)
        fire(find(d.controller.view, "disk.scan", as: NSButton.self))
        XCTAssertTrue(d.controller.scan?.wait(timeout: 5) ?? false, "\(title) scan ends", file: file, line: line)
        settle()
    }
    /// The finished-scan report runs on a scan worker right after the scan ends:
    /// waits up to a second for `done`, or a moment when nothing is expected.
    private func settle(until done: (() -> Bool)? = nil) {
        let deadline = Date().addingTimeInterval(done == nil ? 0.2 : 1)
        let done = done ?? { false }
        while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    private func items(_ names: [(String, UInt64)]) -> [DiskBreakdown.Item] { names.map { DiskBreakdown.Item(name: $0.0, bytes: $0.1) } }

    // MARK: - 1, 2. A finished Home or Startup Disk scan is recorded

    func testAFinishedHomeScanRecordsItsThreeLargestItems() {
        let d = Disk(); defer { d.cleanup() }
        XCTAssertNil(d.store.current, "Nothing before a scan")
        scan(d, "Home Folder")
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current, DiskBreakdown(scope: "Home", date: Self.scanDate,
            items: items([("Library", 5_000_000), ("Documents", 3_000_000), ("Movies", 2_000_000)]),
            protected: [.init(path: "Documents", bytes: 3_000_000, date: Self.scanDate)],
            categories: [.init(kind: .appData, bytes: 5_000_000), .init(kind: .documents, bytes: 3_000_000),
                         .init(kind: .photosAndMedia, bytes: 3_000_000)]))
        XCTAssertEqual(d.file.saves, 1, "Kept for the next launch")
    }

    /// 1.1.1 T1: the owner's own Home scan reads everything, skips nothing, and
    /// a protected place it couldn't read keeps its last measured size.
    func testAManualHomeScanReadsProtectedPlacesAndKeepsAnUnreadOnesLastSize() {
        let d = Disk(); defer { d.cleanup() }
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        d.listing.folder("/Home", [d.listing.dir("Library"), d.listing.dir("Documents"), d.listing.dir("Movies"),
                                   d.listing.dir("Music"), d.listing.dir("Desktop")])
        d.listing.folder("/Home/Library", [d.listing.dir("Containers"), d.listing.file("f", 1_000_000)])
        d.listing.folder("/Home/Library/Containers", [d.listing.file("c", 4_000_000)])
        d.listing.fail("/Home/Desktop", .denied)
        d.store.record(DiskBreakdown(scope: "Home", date: measured, items: items([("Desktop", 6_000_000)]),
            protected: [.init(path: "Desktop", bytes: 6_000_000, date: measured),
                        .init(path: "Downloads", bytes: 9_000_000, date: measured)]))
        scan(d, "Home Folder")
        settle { d.store.current?.date == Self.scanDate }
        XCTAssertTrue(d.listing.reads.contains("/Home/Library/Containers"), "A manual scan skips nothing")
        XCTAssertTrue(d.listing.reads.contains("/Home/Documents"))
        XCTAssertEqual(d.store.current?.items, [
            .init(name: "Desktop", bytes: 6_000_000, since: measured),
            .init(name: "Library", bytes: 5_000_000),
            .init(name: "Documents", bytes: 3_000_000)])
        XCTAssertEqual(d.store.current?.protected, [
            .init(path: "Desktop", bytes: 6_000_000, date: measured),
            .init(path: "Documents", bytes: 3_000_000, date: Self.scanDate),
            .init(path: "Library/Containers", bytes: 4_000_000, date: Self.scanDate)],
            "Measured places are new; Desktop keeps its size; Downloads is gone")
    }

    func testARecordIsNotBuiltFromAScanRescannedSinceItFinished() throws {
        let d = Disk(); defer { d.cleanup() }
        let scanner = DiskScanner(listing: d.listing, workers: 2, clock: { 0 })
        let scan = scanner.start(try DiskScope.folder("/Home", listing: d.listing))
        XCTAssertTrue(scan.wait(timeout: 5))
        let largest = scan.children(of: scan.root)
        XCTAssertTrue(scan.unchangedSinceRead())
        XCTAssertNotNil(DiskBreakdown.make(scan, largest: largest, scope: "Home", home: [], date: Self.scanDate, previous: nil))
        let library = try XCTUnwrap(largest.first { $0.name == "Library" })
        XCTAssertTrue(scan.rescan(library.id))
        XCTAssertTrue(scan.wait(timeout: 5))
        XCTAssertFalse(scan.unchangedSinceRead(), "Library was read again")
        XCTAssertNil(DiskBreakdown.make(scan, largest: largest, scope: "Home", home: [], date: Self.scanDate, previous: nil),
                     "The items and the tree no longer agree: nothing is recorded")
    }

    func testAStartupDiskScanWithoutHomeOnItCarriesNoProtectedSizes() {
        let d = Disk(); defer { d.cleanup() }
        scan(d, "Startup Disk")
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current?.protected, [], "Home at /Home isn't on this synthetic startup disk")
    }

    func testAFinishedStartupDiskScanRecordsItsScope() {
        let d = Disk(); defer { d.cleanup() }
        scan(d, "Startup Disk")
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current?.scope, "Startup Disk")
        XCTAssertEqual(d.store.current?.items, items([("Users", 9_000_000), ("System", 7_000_000), ("Applications", 4_000_000)]))
    }

    func testOtherFoldersAndDisksDoNotCount() {
        let d = Disk(); defer { d.cleanup() }
        scan(d, "Backup")
        scan(d, "Choose Folder…")
        XCTAssertEqual(d.controller.scan?.scope.root, "/Pick", "The chosen folder was scanned")
        settle()
        XCTAssertNil(d.store.current, "Only Home or the Startup Disk")
        XCTAssertEqual(d.file.saves, 0)
    }

    func testAStoppedScanDoesNotCount() {
        let d = Disk(); defer { d.cleanup() }
        d.listing.hold("/Home/Movies")
        choose(d, "Home Folder")
        fire(find(d.controller.view, "disk.scan", as: NSButton.self))
        settle { d.listing.isWaiting("/Home/Movies") }
        fire(find(d.controller.view, "disk.scan", as: NSButton.self))
        XCTAssertEqual(d.controller.scan?.progress.state, .stopped)
        d.listing.release("/Home/Movies")
        settle()
        XCTAssertNil(d.store.current, "A stopped scan is not the whole Home folder")
    }

    func testARescanOfOneFolderDoesNotChangeTheRecord() throws {
        let d = Disk(); defer { d.cleanup() }
        scan(d, "Home Folder")
        settle { d.store.current != nil }
        let first = d.store.current
        let scanNow = try XCTUnwrap(d.controller.scan)
        let music = try XCTUnwrap(scanNow.children(of: scanNow.root).first { $0.name == "Music" })
        d.listing.folder("/Home/Music", [d.listing.file("f", 50_000_000)])
        XCTAssertTrue(scanNow.rescan(music.id))
        XCTAssertTrue(scanNow.wait(timeout: 5))
        settle()
        XCTAssertEqual(d.store.current, first, "Only a whole scan's first finish counts")
        XCTAssertEqual(d.file.saves, 1)
    }

    func testAStoppedScanThatIsRescannedLaterDoesNotCount() throws {
        let d = Disk(); defer { d.cleanup() }
        d.listing.hold("/Home/Movies")
        choose(d, "Home Folder")
        fire(find(d.controller.view, "disk.scan", as: NSButton.self))
        settle { d.listing.isWaiting("/Home/Movies") }
        fire(find(d.controller.view, "disk.scan", as: NSButton.self))
        d.listing.release("/Home/Movies")
        let scanNow = try XCTUnwrap(d.controller.scan)
        settle()
        if let library = scanNow.children(of: scanNow.root).first(where: { $0.name == "Library" }) {
            _ = scanNow.rescan(library.id)
            _ = scanNow.wait(timeout: 5)
        }
        settle()
        XCTAssertNil(d.store.current)
    }

    func testAnOlderScanReportingLateDoesNotCount() {
        let d = Disk(); defer { d.cleanup() }
        d.queued = []
        scan(d, "Home Folder")
        d.listing.hold("/Users")
        choose(d, "Startup Disk")
        fire(find(d.controller.view, "disk.scan", as: NSButton.self))
        settle { d.listing.isWaiting("/Users") }
        let late = d.queued ?? []
        d.queued = nil
        late.forEach { $0() }
        XCTAssertNil(d.store.current, "The Home scan's report arrives after the Startup Disk scan started")
        d.listing.release("/Users")
        XCTAssertTrue(d.controller.scan?.wait(timeout: 5) ?? false)
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current?.scope, "Startup Disk", "The newer scan still counts")
    }

    func testADiskThatGoesAwayBeforeTheReportIsKeptDoesNotCount() {
        let d = Disk(); defer { d.cleanup() }
        d.queued = []
        scan(d, "Home Folder")
        d.unmount?("/Home")
        XCTAssertEqual(d.controller.scan?.progress.state, .disconnected)
        let late = d.queued ?? []
        d.queued = nil
        late.forEach { $0() }
        XCTAssertNil(d.store.current, "A disconnected scan is no longer trustworthy")
    }

    func testAHomeFolderOnAnotherDiskDoesNotCount() {
        let d = Disk(); defer { d.cleanup() }
        // The Overview measures the startup disk; a Home folder elsewhere would mix two disks.
        d.listing.folder("/", [d.listing.dir("Users"), d.listing.dir("Home", device: 2)])
        scan(d, "Home Folder")
        XCTAssertEqual(d.controller.scan?.progress.state, .finished)
        settle()
        XCTAssertNil(d.store.current)
    }

    func testTheReportIsTheScanAsItFinished() throws {
        let d = Disk(); defer { d.cleanup() }
        d.queued = []
        scan(d, "Home Folder")
        let scanNow = try XCTUnwrap(d.controller.scan)
        let music = try XCTUnwrap(scanNow.children(of: scanNow.root).first { $0.name == "Music" })
        d.listing.folder("/Home/Music", [d.listing.file("f", 50_000_000)])
        XCTAssertTrue(scanNow.rescan(music.id))
        XCTAssertTrue(scanNow.wait(timeout: 5))
        let late = d.queued ?? []
        d.queued = nil
        late.forEach { $0() }
        XCTAssertEqual(d.store.current?.items, items([("Library", 5_000_000), ("Documents", 3_000_000), ("Movies", 2_000_000)]),
                       "What the whole scan found, not a later rescan")
    }

    func testNothingIsRecordedAfterTheAppStops() {
        let d = Disk()
        d.queued = []
        scan(d, "Home Folder")
        d.controller.shutdown()
        let late = d.queued ?? []
        d.queued = nil
        late.forEach { $0() }
        XCTAssertNil(d.store.current)
        d.cleanup()
    }

    // MARK: - B8 step 3 (Issue #499). Finished scans record friendly categories

    private func category(_ kind: DiskCategoryKind, _ bytes: UInt64, since: Date? = nil) -> DiskCategory {
        DiskCategory(kind: kind, bytes: bytes, since: since)
    }
    /// Puts Home on the startup disk, where macOS keeps it, at /Home.
    private func homeOnStartupDisk(_ d: Disk) {
        d.listing.folder("/", [d.listing.dir("Users"), d.listing.dir("System"), d.listing.dir("Applications"),
                               d.listing.dir("Library"), d.listing.dir("Home")])
    }

    func testAFinishedHomeScanRecordsItsCategories() {
        let d = Disk(); defer { d.cleanup() }
        scan(d, "Home Folder")
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current?.categories, [
            category(.appData, 5_000_000), category(.documents, 3_000_000), category(.photosAndMedia, 3_000_000)],
            "Library, Documents, Movies and Music; the loose file is left out")
    }

    func testAFinishedStartupDiskScanRecordsItsCategoriesWithHomesOwn() {
        let d = Disk(); defer { d.cleanup() }
        homeOnStartupDisk(d)
        scan(d, "Startup Disk")
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current?.scope, "Startup Disk")
        XCTAssertEqual(d.store.current?.categories, [
            category(.system, 8_000_000), category(.appData, 5_000_000), category(.applications, 4_000_000),
            category(.documents, 3_000_000), category(.photosAndMedia, 3_000_000)],
            "System and Library, then Home's kinds; the file loose in Users is left out")
        XCTAssertEqual(d.store.current?.protected, [.init(path: "Documents", bytes: 3_000_000, date: Self.scanDate)],
                       "Kept for a Startup Disk record too, relative to Home")
    }

    func testAStartupDiskScanCarriesAnUnreadProtectedPlaceIntoItsCategory() {
        let d = Disk(); defer { d.cleanup() }
        homeOnStartupDisk(d)
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        d.listing.folder("/Home", [d.listing.dir("Library"), d.listing.dir("Documents"), d.listing.dir("Movies"),
                                   d.listing.dir("Music"), d.listing.dir("Desktop")])
        d.listing.fail("/Home/Desktop", .denied)
        d.store.record(DiskBreakdown(scope: "Startup Disk", date: measured, items: items([("Home", 6_000_000)]),
                                     protected: [.init(path: "Desktop", bytes: 6_000_000, date: measured)]))
        scan(d, "Startup Disk")
        settle { d.store.current?.date == Self.scanDate }
        let documents = d.store.current?.categories?.first { $0.kind == .documents }
        XCTAssertEqual(documents, category(.documents, 9_000_000, since: measured), "Documents 3 MB and Desktop's last 6 MB")
        XCTAssertEqual(d.store.current?.protected, [
            .init(path: "Desktop", bytes: 6_000_000, date: measured),
            .init(path: "Documents", bytes: 3_000_000, date: Self.scanDate)])
    }

    func testAHomeScanCarriesAnUnreadProtectedPlaceIntoItsCategory() {
        let d = Disk(); defer { d.cleanup() }
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        // Desktop's own 1 KB is counted by the scan; its last size replaces it.
        let desktop = DiskEntry(name: "Desktop", kind: .directory, identity: d.listing.sharedIdentity(), logical: 0,
                                allocated: 1_000, links: 2)
        d.listing.folder("/Home", [d.listing.dir("Library"), d.listing.dir("Documents"), d.listing.dir("Movies"),
                                   d.listing.dir("Music"), desktop])
        d.listing.folder("/Home/Library", [d.listing.dir("Containers"), d.listing.file("f", 1_000_000)])
        d.listing.folder("/Home/Library/Containers", [d.listing.file("c", 4_000_000)])
        d.listing.fail("/Home/Desktop", .denied)
        d.store.record(DiskBreakdown(scope: "Home", date: measured, items: items([("Desktop", 6_000_000)]),
                                     protected: [.init(path: "Desktop", bytes: 6_000_000, date: measured)]))
        scan(d, "Home Folder")
        settle { d.store.current?.date == Self.scanDate }
        XCTAssertEqual(d.store.current?.categories, [
            category(.documents, 9_000_000, since: measured), category(.appData, 5_000_000),
            category(.photosAndMedia, 3_000_000)])
        XCTAssertNil(d.store.current?.unmeasured, "Desktop is counted at its last size, so nothing is unmeasured")
    }

    /// Home and Startup Disk records share one list of protected sizes, relative to Home.
    func testAHomeRecordsSizesCarryIntoAStartupDiskScanAndBack() {
        let d = Disk(); defer { d.cleanup() }
        homeOnStartupDisk(d)
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        d.listing.folder("/Home", [d.listing.dir("Library"), d.listing.dir("Documents"), d.listing.dir("Movies"),
                                   d.listing.dir("Music"), d.listing.dir("Desktop"), d.listing.file("notes", 500_000)])
        d.listing.fail("/Home/Desktop", .denied)
        d.store.record(DiskBreakdown(scope: "Home", date: measured, items: items([("Desktop", 6_000_000)]),
                                     protected: [.init(path: "Desktop", bytes: 6_000_000, date: measured)]))
        scan(d, "Startup Disk")
        settle { d.store.current?.date == Self.scanDate }
        XCTAssertEqual(d.store.current?.items.first, .init(name: "Home", bytes: 11_500_000 + 6_000_000, since: measured),
                       "Home's read bytes and Desktop's last size")
        XCTAssertEqual(d.store.current?.categories?.first { $0.kind == .documents }, category(.documents, 9_000_000, since: measured))
        d.store.record(DiskBreakdown(scope: "Startup Disk", date: measured, items: items([("Home", 6_000_000)]),
                                     protected: [.init(path: "Desktop", bytes: 6_000_000, date: measured)]))
        scan(d, "Home Folder")
        settle { d.store.current?.date == Self.scanDate }
        XCTAssertEqual(d.store.current?.items.first, .init(name: "Desktop", bytes: 6_000_000, since: measured))
        XCTAssertEqual(d.store.current?.categories?.first, category(.documents, 9_000_000, since: measured))
    }

    /// The clock was set back since the last record: a carried size is never dated after the scan.
    func testAScanAfterTheClockWentBackIsStillRecorded() {
        let d = Disk(); defer { d.cleanup() }
        let ahead = Self.scanDate.addingTimeInterval(86_400)
        d.listing.folder("/Home", [d.listing.dir("Library"), d.listing.dir("Documents"), d.listing.dir("Movies"),
                                   d.listing.dir("Music"), d.listing.dir("Desktop")])
        d.listing.fail("/Home/Desktop", .denied)
        d.store.record(DiskBreakdown(scope: "Home", date: ahead, items: items([("Desktop", 6_000_000)]),
                                     protected: [.init(path: "Desktop", bytes: 6_000_000, date: ahead)]))
        scan(d, "Home Folder")
        settle { d.store.current?.date == Self.scanDate }
        XCTAssertEqual(d.store.current?.date, Self.scanDate, "Recorded, not refused")
        XCTAssertEqual(d.store.current?.categories?.first, category(.documents, 9_000_000, since: Self.scanDate))
    }

    /// A Startup Disk scan that doesn't find Home can't tell whether a place is
    /// gone: the saved sizes stay for the next scan.
    func testAStartupDiskScanThatDoesntFindHomeKeepsTheSavedSizes() {
        let d = Disk(); defer { d.cleanup() }
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        let saved: [DiskBreakdown.Protected] = [.init(path: "Desktop", bytes: 6_000_000, date: measured)]
        d.store.record(DiskBreakdown(scope: "Home", date: measured, items: items([("Desktop", 6_000_000)]), protected: saved))
        scan(d, "Startup Disk")
        settle { d.store.current?.date == Self.scanDate }
        XCTAssertEqual(d.store.current?.protected, saved)
        XCTAssertNil(d.store.current?.categories?.first { $0.kind == .documents }, "Not counted on a disk without Home")
    }

    /// B8 step 4 (Issue #502): a protected place neither read nor measured before is flagged,
    /// so the card's Other can say why it may be larger.
    func testARecordFlagsAProtectedPlaceNeverMeasured() {
        let d = Disk(); defer { d.cleanup() }
        scan(d, "Home Folder")
        settle { d.store.current != nil }
        XCTAssertNil(d.store.current?.unmeasured, "Everything there was read")
        d.listing.folder("/Home", [d.listing.dir("Library"), d.listing.dir("Documents"), d.listing.dir("Desktop")])
        d.listing.fail("/Home/Desktop", .denied)
        let later = Self.scanDate
        scan(d, "Home Folder")
        settle { d.store.current?.protected?.count == 1 && d.store.current?.date == later }
        XCTAssertEqual(d.store.current?.unmeasured, true, "Desktop unread, with no earlier size")
    }

    func testARecordFromBeforeCategoriesStillLoads() throws {
        let file = MemoryFile()
        // The 1.4.0 shape: items, automatic and protected, no categories.
        file.data = Data("""
        {"scope":"Home","date":815000000,"automatic":true,"items":[{"name":"Library","bytes":5}],
         "protected":[{"path":"Documents","bytes":3,"date":815000000}]}
        """.utf8)
        let loaded = try XCTUnwrap(DiskBreakdownStore(persistence: file).current)
        XCTAssertNil(loaded.categories)
        XCTAssertTrue(loaded.isSensible)
    }

    func testOnlySensibleCategoriesAreKept() {
        let store = DiskBreakdownStore(persistence: MemoryFile())
        let later = Self.scanDate.addingTimeInterval(60)
        for bad: [DiskCategory] in [[category(.documents, 0)],
                                    [category(.documents, 5), category(.documents, 3)],
                                    [category(.documents, 5, since: later)]] {
            store.record(DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("a", 1)]), categories: bad))
            XCTAssertNil(store.current, "\(bad)")
        }
        let good = DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("a", 1)]),
                                 categories: [category(.documents, 5, since: Self.scanDate), category(.trash, 1)])
        store.record(good)
        XCTAssertEqual(store.current, good)
    }

    // MARK: - 4. Kept between launches, only when it makes sense

    func testTheRecordIsKeptBetweenLaunches() {
        let file = MemoryFile()
        let saved = DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("Library", 5), ("Documents", 3)]))
        DiskBreakdownStore(persistence: file).record(saved)
        XCTAssertEqual(file.saves, 1)
        XCTAssertEqual(DiskBreakdownStore(persistence: file).current, saved, "A new launch reads it back")
    }

    func testOnlySensibleRecordsAreKeptOrRead() throws {
        let file = MemoryFile()
        let store = DiskBreakdownStore(persistence: file)
        for bad in [DiskBreakdown(scope: "Backup", date: Self.scanDate, items: items([("a", 1)])),
                    DiskBreakdown(scope: "Home", date: Self.scanDate, items: []),
                    DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("a", 4), ("b", 3), ("c", 2), ("d", 1)])),
                    DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("", 4)])),
                    DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("a", 0)]))] {
            store.record(bad)
            XCTAssertNil(store.current, "\(bad)")
        }
        XCTAssertEqual(file.saves, 0)
        file.data = try JSONEncoder().encode(DiskBreakdown(scope: "Elsewhere", date: Self.scanDate, items: items([("a", 1)])))
        XCTAssertNil(DiskBreakdownStore(persistence: file).current, "A saved record that makes no sense is ignored")
        file.data = Data("not json".utf8)
        XCTAssertNil(DiskBreakdownStore(persistence: file).current)
        file.unreadable = true
        XCTAssertNil(DiskBreakdownStore(persistence: file).current)
    }

    func testTheLiveFileIsHarisOwnFolder() {
        let path = DiskBreakdownFile.live.url.path
        XCTAssertTrue(path.hasSuffix("/Library/Application Support/Haris/disk-breakdown.json"), path)
    }

    // MARK: - 1, 3, 4. The Overview's Disk card

    private final class Runtime {
        var queued: [() -> Void] = []
        var now: Double = 10
        let sources = SourceID.allCases.map(FakeSource.init)
        lazy var service = MonitoringService(sources: sources, clock: { [unowned self] in now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in {} }, clock: { [unowned self] in now }, history: HistoryBuffer())
        func flush() { let work = queued; queued.removeAll(); work.forEach { $0() } }
    }
    private func capacity(used: UInt64, total: UInt64, free: UInt64) -> MonitoringDelivery {
        let detail = DetailSample(kind: .diskCapacity, state: .available(.diskCapacity(DiskCapacityDetail(used: used, total: total, free: free)!)),
                                  capturedAt: 10, displayTime: wall, completeness: .complete)!
        return MonitoringDelivery(source: .diskCapacity, acquisitionID: 1, generation: 0, samples: [], details: [detail])!
    }
    private func overview(_ breakdown: DiskBreakdown?, used: UInt64 = 20_000_000, total: UInt64 = 100_000_000,
                          free: UInt64 = 80_000_000) -> (OverviewController, Runtime) {
        let r = Runtime()
        let c = OverviewController(runtime: r.runtime, clock: { 10 }, deliverOnMain: { r.queued.append($0) },
                                   diskBreakdown: { breakdown })
        c.attach()
        c.receive(category: .disk, frames: [capacity(used: used, total: total, free: free)]); r.flush()
        return (c, r)
    }
    private func legend(_ c: OverviewController) -> [String] {
        (0..<6).compactMap { index -> String? in
            guard let name = find(c.view, "overview.disk.legend.\(index).name", as: NSTextField.self), !name.isHidden,
                  let value = find(c.view, "overview.disk.legend.\(index).value", as: NSTextField.self) else { return nil }
            return "\(name.stringValue) \(value.stringValue)"
        }
    }
    private func note(_ c: OverviewController) -> String? {
        guard let label = find(c.view, "overview.disk.note", as: NSTextField.self), !label.isHidden else { return nil }
        return label.stringValue
    }

    /// A record as a finished Home scan of /Home leaves it, with its categories.
    private func homeRecord(date: Date = DiskBreakdownTests.scanDate, automatic: Bool? = nil) -> DiskBreakdown {
        DiskBreakdown(scope: "Home", date: date, items: items([("Library", 5_000_000), ("Documents", 3_000_000), ("Movies", 2_000_000)]),
                      automatic: automatic, categories: [category(.appData, 5_000_000), category(.documents, 3_000_000),
                                                         category(.photosAndMedia, 2_000_000)])
    }

    func testTheCardShowsTheScanBreakdownWithItsSource() {
        let breakdown = homeRecord()
        let (c, _) = overview(breakdown); defer { c.detach() }
        XCTAssertEqual(c.display.disk, .capacity(used: 20_000_000, total: 100_000_000, free: 80_000_000, displayTime: wall, isStale: false,
            categories: [.init(name: "App data & caches", bytes: 5_000_000), .init(name: "Documents", bytes: 3_000_000),
                         .init(name: "Photos & Media", bytes: 2_000_000)],
            source: .init(scope: "Home", date: Self.scanDate)))
        XCTAssertEqual(legend(c), ["App data & caches 5 MB", "Documents 3 MB", "Photos & Media 2 MB", "Other 10 MB", "Available 80 MB"])
        let text = note(c) ?? ""
        XCTAssertTrue(text.hasPrefix("From your scan of Home, "), text)
        XCTAssertTrue(text.contains(" at "), text)
        let bar = find(c.view, "overview.disk.bar", as: OverviewBarView.self)
        XCTAssertEqual(bar?.segments.count, 4, "Three items and Other")
    }

    func testBeforeAnyScanTheCardInvitesOne() {
        let (c, _) = overview(nil); defer { c.detach() }
        XCTAssertEqual(legend(c), ["Used 20 MB", "Available 80 MB"])
        XCTAssertEqual(note(c), "Analyze Disk to see what uses space.")
    }

    /// B8: categories that add up to more than is used (files that share storage)
    /// are shown as measured, without Other, and the note says why.
    func testABreakdownThatNoLongerFitsShowsItsCategoriesAsMeasured() {
        let stale = DiskBreakdown(scope: "Startup Disk", date: Self.scanDate, items: items([("Users", 15_000_000)]),
                                  categories: [category(.system, 15_000_000), category(.documents, 7_000_000)])
        let (c, _) = overview(stale); defer { c.detach() }
        XCTAssertEqual(legend(c), ["macOS & system files 15 MB", "Documents 7 MB", "Available 80 MB"])
        XCTAssertTrue(note(c)?.hasSuffix(" · some files share storage") ?? false, note(c) ?? "no note")
    }

    /// B8 step 4 (Issue #502): the card shows the record's categories, never its raw item names.
    func testTheCardShowsTheRecordsCategoriesNotItsFolderNames() {
        let older = Self.scanDate.addingTimeInterval(-86_400)
        var record = DiskBreakdown(scope: "Startup Disk", date: Self.scanDate, items: items([("Users", 9_000_000), ("System", 7_000_000)]),
                                   categories: [.init(kind: .system, bytes: 8_000_000), .init(kind: .documents, bytes: 3_000_000, since: older)])
        record.unmeasured = true
        let (c, _) = overview(record); defer { c.detach() }
        guard case .capacity(_, _, _, _, _, let categories, let source) = c.display.disk else { return XCTFail("No disk numbers") }
        XCTAssertEqual(categories, [.init(name: "macOS & system files", bytes: 8_000_000), .init(name: "Documents", bytes: 3_000_000)])
        XCTAssertEqual(source?.asOf, ["Documents"], "Named by category")
        XCTAssertEqual(source?.asOfDate, older)
        XCTAssertEqual(source?.unmeasured, true)
        XCTAssertEqual(legend(c), ["macOS & system files 8 MB", "Documents 3 MB", "Other 9 MB", "Available 80 MB"])
        XCTAssertFalse(legend(c).joined().contains("Users"))
        XCTAssertTrue(note(c)?.hasSuffix(" · Documents as of Jan 14") ?? false, note(c) ?? "no note")
    }

    func testARecordFromBeforeCategoriesShowsNoFolderNames() {
        let legacy = DiskBreakdown(scope: "Home", date: Self.scanDate, items: items([("Library", 5_000_000), ("Movies", 2_000_000)]))
        let (c, _) = overview(legacy); defer { c.detach() }
        XCTAssertEqual(legend(c), ["Used 20 MB", "Available 80 MB"])
        XCTAssertEqual(note(c), "Scan your disk again to see what uses space.")
    }

    func testTheLongestCategoryNameNeverCoversItsSize() throws {
        let (c, _) = overview(DiskBreakdown(scope: "Startup Disk", date: Self.scanDate, items: items([("System", 5_000_000)]),
                                            categories: [category(.system, 5_000_000)]))
        defer { c.detach() }
        for size in [NSSize(width: 756, height: 620), NSSize(width: 856, height: 640)] {
            c.view.frame = NSRect(origin: .zero, size: size)
            c.view.layoutSubtreeIfNeeded()
            let name = try XCTUnwrap(find(c.view, "overview.disk.legend.0.name", as: NSTextField.self))
            let value = try XCTUnwrap(find(c.view, "overview.disk.legend.0.value", as: NSTextField.self))
            XCTAssertEqual(name.stringValue, "macOS & system files")
            XCTAssertLessThan(name.frame.maxX, value.frame.minX, "At \(size)")
            XCTAssertEqual(name.lineBreakMode, .byTruncatingTail)
        }
    }

    /// Issue #216: a breakdown Haris refreshed on its own says so, and how long ago.
    func testAnAutomaticBreakdownSaysWhenItWasUpdated() {
        let auto = homeRecord(date: wall.addingTimeInterval(-2 * 3_600 - 120), automatic: true)
        let (c, _) = overview(auto); defer { c.detach() }
        guard case .capacity(_, _, _, _, _, _, let source) = c.display.disk else { return XCTFail("No disk numbers") }
        XCTAssertEqual(source, .init(scope: "Home", date: auto.date, automatic: true))
        XCTAssertEqual(note(c), "Updated automatically, 2 hours ago", "Counted from the disk reading's time")
        let fresh = homeRecord(date: wall, automatic: true)
        let (now, _) = overview(fresh); defer { now.detach() }
        XCTAssertEqual(note(now), "Updated automatically, just now")
    }

    func testTheOwnersOwnScanKeepsItsNote() {
        let manual = homeRecord(date: wall.addingTimeInterval(-2 * 3_600))
        let (c, _) = overview(manual); defer { c.detach() }
        XCTAssertTrue(note(c)?.hasPrefix("From your scan of Home, ") ?? false, note(c) ?? "no note")
    }

    /// The owner's try of Issue #216: the card said 6:12 AM for a scan Settings
    /// called 9:12 AM. The Overview shows times in the Mac's own time zone.
    func testTheNoteUsesTheMacsTimeZone() {
        let breakdown = homeRecord()
        func shown(_ zone: TimeZone?) -> String? {
            let r = Runtime()
            let c = zone.map { OverviewController(runtime: r.runtime, clock: { 10 }, deliverOnMain: { r.queued.append($0) },
                                                  diskBreakdown: { breakdown }, timeZone: $0) }
                ?? OverviewController(runtime: r.runtime, clock: { 10 }, deliverOnMain: { r.queued.append($0) }, diskBreakdown: { breakdown })
            c.attach(); defer { c.detach() }
            c.receive(category: .disk, frames: [capacity(used: 20_000_000, total: 100_000_000, free: 80_000_000)]); r.flush()
            return note(c)
        }
        // 2027-01-15 08:00 UTC.
        XCTAssertEqual(shown(TimeZone(secondsFromGMT: 3 * 3_600)!), "From your scan of Home, Jan 15 at 11:00 AM")
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US"); local.timeZone = .current; local.dateFormat = "MMM d 'at' h:mm a"
        XCTAssertEqual(shown(nil), "From your scan of Home, \(local.string(from: Self.scanDate))", "The Mac's zone by default")
    }

    func testNoNoteWithoutDiskNumbers() {
        let r = Runtime()
        let c = OverviewController(runtime: r.runtime, clock: { 10 }, deliverOnMain: { r.queued.append($0) },
            diskBreakdown: { DiskBreakdown(scope: "Home", date: Self.scanDate, items: [.init(name: "Library", bytes: 5)]) })
        c.attach(); r.flush(); defer { c.detach() }
        XCTAssertNil(note(c), "Nothing to explain while the disk isn't measured")
    }

    // MARK: - The window wires the Disk page and the Overview to one record

    func testTheWindowConnectsTheDiskPageAndTheOverview() throws {
        let d = Disk(); defer { d.cleanup() }
        let r = Runtime()
        var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: r.runtime, clock: { 10 }, deliverOnMain: { $0() },
            diskEnvironment: { [unowned d] in d.environment })
        defer { window.shutdown() }
        window.bindDiskBreakdown(d.store)
        window.open()
        let views = try XCTUnwrap(root)
        func shown<T: NSView>(_ id: String, _ type: T.Type) -> T? {
            all(views).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor } as? T
        }
        func legendNames() -> [String] {
            all(views).compactMap { $0 as? NSTextField }
                .filter { $0.accessibilityIdentifier().hasSuffix(".name") && $0.accessibilityIdentifier().hasPrefix("overview.disk.legend.")
                          && !$0.isHiddenOrHasHiddenAncestor }
                .map(\.stringValue)
        }
        // The Overview gets the disk's numbers: the disk speeds read first, then the capacity.
        r.runtime.pulse()
        let speeds = try XCTUnwrap(r.sources.first { $0.source == .diskFast }?.terminals.last)
        let rates = ["disk.read-rate", "disk.write-rate"].map { name -> MetricSample in
            let id = MetricCatalog.standard.resolve(name)!
            return MetricSample(id: id, unit: FakeSource.unit(id), state: .available(FiniteNumber(0)!), capturedAt: r.now, displayTime: wall)!
        }
        // The disk.fast shape carries the activity detail too (1.2 disk popover, Issue #353).
        let activity = DetailSample(kind: .diskActivity, state: .available(.diskActivity(DiskActivityDetail(readOps: nil, writeOps: nil, readErrors: 0,
                                    writeErrors: 0, readRetries: 0, writeRetries: 0)!)), capturedAt: r.now, displayTime: wall, completeness: .complete)!
        XCTAssertTrue(speeds(MonitoringResult(samples: rates, details: [activity])!))
        r.runtime.pulse()
        let capacity = try XCTUnwrap(r.sources.first { $0.source == .diskCapacity }?.terminals.last, "The Overview asked for disk numbers")
        let usedID = MetricCatalog.standard.resolve("disk.used")!
        let used = MetricSample(id: usedID, unit: FakeSource.unit(usedID), state: .available(FiniteNumber(20_000_000)!),
                                capturedAt: r.now, displayTime: wall)!
        XCTAssertTrue(capacity(MonitoringResult(samples: [used], details: [DetailSample(kind: .diskCapacity,
            state: .available(.diskCapacity(DiskCapacityDetail(used: 20_000_000, total: 100_000_000, free: 80_000_000)!)),
            capturedAt: r.now, displayTime: wall, completeness: .complete)!])!))
        r.runtime.pulse()
        XCTAssertEqual(legendNames(), ["Used", "Available"], "Before a scan")

        window.select(.disk)
        let page = try XCTUnwrap(window.diskPage)
        let popup = try XCTUnwrap(shown("disk.scope", NSPopUpButton.self))
        popup.selectItem(withTitle: "Home Folder"); fire(popup)
        fire(shown("disk.scan", NSButton.self))
        XCTAssertTrue(page.scan?.wait(timeout: 5) ?? false)
        settle { d.store.current != nil }
        XCTAssertEqual(d.store.current?.scope, "Home", "The Disk page in the window records its scan")

        window.select(.overview)
        r.runtime.pulse()
        XCTAssertEqual(legendNames(), ["App data & caches", "Documents", "Photos & Media", "Other", "Available"])
    }

    func testTheAppGivesTheWindowItsRecordAtLaunch() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { _ in },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        let store = DiskBreakdownStore(persistence: MemoryFile())
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], mainWindow: window, diskBreakdown: store)
        try app.startMonitoring()
        defer { (app.topbarCommands as? TopbarController)?.shutdown() }
        XCTAssertTrue(window.diskBreakdown === store, "The Disk page and the Overview share the app's one record")
    }
}

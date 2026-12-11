import XCTest
@testable import DiskScanCore
@testable import BatteryBar

/// B8 step 2 (Issue #496): friendly disk categories from a finished scan's tree.
/// Synthetic file systems scanned by the real scanner; no real disk is read.
final class DiskCategoriesTests: XCTestCase {
    /// /: Applications 1000, System 2000, bin 10, sbin 20, cores 30, usr/{local 400, bin 50},
    /// opt/{homebrew 600, other 60}, Library (own 4)/{Developer 700, Caches 70, lib.plist 7},
    /// private/var 3000, Users (own 3)/{me, Shared 80, other 90, .localized 1}, Volumes/External
    /// (another disk), loose 5, etc (a link).
    /// /Users/me (own 6): Desktop 100, Documents 200, Downloads 300, Pictures 110, Movies 120,
    /// Music 130, Developer 140, Applications 150, Library (own 2)/{Developer 160,
    /// Mobile Documents 170, CloudStorage 180, Caches 190, prefs 9}, .Trash 210, .cargo 220,
    /// Public 230, notes 240.
    private final class Disk {
        let listing = DiskFakeListing()
        init(names: [String: String] = [:], deep: Int = 0) {
            func n(_ name: String) -> String { names[name] ?? name }
            func dir(_ name: String, own: UInt64 = 0, device: UInt64 = 1) -> DiskEntry {
                DiskEntry(name: n(name), kind: .directory, identity: listing.dir(name, device: device).identity,
                          logical: 0, allocated: own, links: 2)
            }
            func leaf(_ path: String, _ name: String, _ bytes: UInt64) {
                listing.folder(path + "/" + n(name), [listing.file("f", bytes)])
            }
            listing.root("/")
            listing.folder("/", [dir("Applications"), dir("System"), dir("bin"), dir("sbin"), dir("cores"), dir("usr"),
                                 dir("opt"), dir("Library", own: 4), dir("private"), dir("Users", own: 3), dir("Volumes"),
                                 listing.file("loose", 5), listing.link("etc")])
            for (name, bytes) in [("Applications", 1000), ("System", 2000), ("bin", 10), ("sbin", 20), ("cores", 30)] as [(String, UInt64)] {
                leaf("", name, bytes)
            }
            listing.folder("/usr", [dir("local"), dir("bin")])
            leaf("/usr", "local", 400); leaf("/usr", "bin", 50)
            listing.folder("/opt", [dir("homebrew"), dir("other")])
            leaf("/opt", "homebrew", 600); leaf("/opt", "other", 60)
            listing.folder("/Library", [dir("Developer"), dir("Caches"), listing.file("lib.plist", 7)])
            leaf("/Library", "Developer", 700); leaf("/Library", "Caches", 70)
            listing.folder("/private", [dir("var")])
            leaf("/private", "var", 3000)
            listing.folder("/Volumes", [dir("External", device: 2)])
            listing.folder("/Users", [dir("me", own: 6), dir("Shared"), dir("other"), listing.file(".localized", 1)])
            leaf("/Users", "Shared", 80); leaf("/Users", "other", 90)
            let home = "/Users/me"
            listing.folder(home, ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Developer",
                                  "Applications", ".Trash", ".cargo", "Public"].map { dir($0) }
                           + [dir("Library", own: 2), listing.file("notes", 240)])
            for (name, bytes) in [("Desktop", 100), ("Documents", 200), ("Downloads", 300), ("Pictures", 110), ("Movies", 120),
                                  ("Music", 130), ("Developer", 140), ("Applications", 150), (".Trash", 210),
                                  (".cargo", 220), ("Public", 230)] as [(String, UInt64)] {
                leaf(home, name, bytes)
            }
            let library = home + "/" + n("Library")
            listing.folder(library, [dir("Developer"), dir("Mobile Documents"), dir("CloudStorage"), dir("Caches"),
                                     listing.file("prefs", 9)])
            for (name, bytes) in [("Mobile Documents", 170), ("CloudStorage", 180), ("Caches", 190)] as [(String, UInt64)] {
                leaf(library, name, bytes)
            }
            // Library/Developer: 160 bytes, or a deep tree of many small files.
            let developer = library + "/" + n("Developer")
            if deep == 0 {
                listing.folder(developer, [listing.file("f", 160)])
            } else {
                listing.folder(developer, [dir("Deep")])
                var path = developer + "/Deep"
                for level in 0..<4 {
                    listing.folder(path, [dir("d\(level)")] + (0..<(deep / 4)).map { listing.file("x\($0)", 1) })
                    path += "/d\(level)"
                }
                listing.folder(path, [])
            }
        }

        /// The finished scan and the items `whenRead` handed over.
        func scan(_ scope: DiskScope) throws -> (DiskScan, [DiskNodeSummary]) {
            var top: [DiskNodeSummary]?
            let scan = DiskScanner(listing: listing, workers: 2, clock: { 0 }).start(scope, whenRead: { top = $1 })
            XCTAssertTrue(scan.wait(timeout: 10), "The scan finishes")
            return (scan, try XCTUnwrap(top, "whenRead ran"))
        }
        func startup() throws -> (DiskScan, [DiskNodeSummary]) { try scan(DiskScope(root: "/", devices: [1])) }
        func home() throws -> (DiskScan, [DiskNodeSummary]) { try scan(DiskScope.folder("/Users/me", listing: listing)) }
    }

    private static let me = DiskCategoryRoot.startupDisk(home: ["Users", "me"])

    private func bytes(_ categories: [DiskCategory]) -> [DiskCategoryKind: UInt64] {
        Dictionary(categories.map { ($0.kind, $0.bytes) }, uniquingKeysWith: +)
    }
    private func total(_ categories: [DiskCategory]) -> UInt64 { categories.reduce(0) { $0 + $1.bytes } }

    // MARK: - Startup disk

    func testAStartupDiskScanSplitsIntoTheNineKindsExactly() throws {
        let (scan, top) = try Disk().startup()
        let categories = DiskCategorizer.categories(of: scan, top: top, root: Self.me)
        let system: UInt64 = 2000 + 10 + 20 + 30 + 50 + 60 + 4 + 70 + 7 + 3000
        let developer: UInt64 = 400 + 600 + 700 + 140 + 160
        let expected: [DiskCategoryKind: UInt64] = [
            .applications: 1000 + 150, .system: system, .developer: developer, .otherUsers: 80 + 90,
            .documents: 100 + 200 + 300, .photosAndMedia: 110 + 120 + 130, .cloudFiles: 170 + 180,
            .appData: 2 + 190 + 9, .trash: 210,
        ]
        XCTAssertEqual(bytes(categories), expected)
        XCTAssertEqual(categories.count, Set(categories.map(\.kind)).count, "Each kind once")
        XCTAssertTrue(categories.allSatisfy { $0.since == nil }, "Nothing carried")
    }

    func testEveryByteBelongsToOneCategoryOrTheRemainder() throws {
        let (scan, top) = try Disk().startup()
        let categories = DiskCategorizer.categories(of: scan, top: top, root: Self.me)
        let scanned = try XCTUnwrap(scan.summary(scan.root)).allocated
        XCTAssertLessThanOrEqual(total(categories), scanned)
        // The remainder: loose 5, /Users own 3 and .localized 1, Home's own 6, .cargo, Public and notes.
        let remainder: UInt64 = 5 + 3 + 1 + 6 + 220 + 230 + 240
        XCTAssertEqual(scanned - total(categories), remainder)
    }

    func testCategoriesAreSortedLargestFirstAndNeverEmpty() throws {
        let (scan, top) = try Disk().startup()
        let categories = DiskCategorizer.categories(of: scan, top: top, root: Self.me)
        XCTAssertFalse(categories.isEmpty)
        XCTAssertTrue(categories.allSatisfy { $0.bytes > 0 })
        XCTAssertEqual(categories, categories.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.kind.name < $1.kind.name })
    }

    func testHomesPathPartsMayCarryEmptyPartsOrADifferentCase() throws {
        let (scan, top) = try Disk().startup()
        let expected = DiskCategorizer.categories(of: scan, top: top, root: Self.me)
        XCTAssertEqual(DiskCategorizer.categories(of: scan, top: top, root: .startupDisk(home: ["", "Users", ".", "me", ""])),
                       expected, "As split from \"/Users/./me/\"")
        XCTAssertEqual(DiskCategorizer.categories(top: top, root: .startupDisk(home: ["USERS", "ME"]), ignoresCase: true,
                                                  children: scan.children(of:)),
                       expected, "On a disk that ignores case, Home and Users match whatever their case")
    }

    /// A Home outside Users, below folders that count as macOS: what Home holds
    /// that no rule names stays the remainder.
    func testAHomeBelowASystemFolderKeepsItsUnnamedItemsOutOfMacOS() throws {
        let listing = DiskFakeListing()
        listing.root("/")
        listing.folder("/", [listing.dir("private")])
        listing.folder("/private", [listing.dir("var")])
        listing.folder("/private/var", [listing.dir("me"), listing.file("log", 50)])
        listing.folder("/private/var/me", [listing.dir("Documents"), listing.file(".cargo", 7)])
        listing.folder("/private/var/me/Documents", [listing.file("f", 100)])
        var top: [DiskNodeSummary] = []
        let scan = DiskScanner(listing: listing, workers: 1, clock: { 0 })
            .start(DiskScope(root: "/", devices: [1]), whenRead: { top = $1 })
        XCTAssertTrue(scan.wait(timeout: 10))
        let categories = bytes(DiskCategorizer.categories(of: scan, top: top, root: .startupDisk(home: ["private", "var", "me"])))
        XCTAssertEqual(categories, [.system: 50, .documents: 100])
    }

    // MARK: - Home

    func testAHomeScanShowsHomeKindsOnly() throws {
        let (scan, top) = try Disk().home()
        let categories = DiskCategorizer.categories(of: scan, top: top, root: .home)
        let expected: [DiskCategoryKind: UInt64] = [
            .applications: 150, .documents: 600, .photosAndMedia: 360, .developer: 300,
            .cloudFiles: 350, .appData: 201, .trash: 210,
        ]
        XCTAssertEqual(bytes(categories), expected)
        let scanned = try XCTUnwrap(scan.summary(scan.root)).allocated
        XCTAssertEqual(scanned - total(categories), 220 + 230 + 240, "Hidden folders, Public and loose files are the remainder")
    }

    func testNamesMatchWhateverTheirCaseOnADiskThatIgnoresCase() throws {
        let disk = Disk(names: ["Documents": "DOCUMENTS", "Library": "library", "Developer": "developer", ".Trash": ".TRASH"])
        disk.listing.ignoresCase = true
        let (scan, top) = try disk.home()
        let categories = bytes(DiskCategorizer.categories(of: scan, top: top, root: .home))
        XCTAssertEqual(categories[.documents], 600)
        XCTAssertEqual(categories[.developer], 140 + 160, "Developer and library/developer")
        XCTAssertEqual(categories[.appData], 2 + 190 + 9)
        XCTAssertEqual(categories[.trash], 210)
    }

    func testOnADiskThatKeepsCaseOnlyExactNamesMatch() throws {
        let disk = Disk(names: ["Documents": "DOCUMENTS"])
        let (scan, top) = try disk.home()
        let categories = bytes(DiskCategorizer.categories(of: scan, top: top, root: .home))
        XCTAssertEqual(categories[.documents], 100 + 300, "DOCUMENTS is not Documents here")
    }

    // MARK: - Cost

    func testTheWalkNeverGoesBelowTheFoldersTheRulesName() throws {
        let disk = Disk(deep: 2000)
        let (scan, top) = try disk.startup()
        let reads = disk.listing.reads.count
        var visited: [String] = []
        let categories = DiskCategorizer.categories(top: top, root: Self.me, ignoresCase: false) { id in
            visited.append(scan.path(of: id) ?? "?")
            return scan.children(of: id)
        }
        let developer: UInt64 = 400 + 600 + 700 + 140 + 2000
        XCTAssertEqual(bytes(categories)[.developer], developer, "The deep folder counts whole")
        XCTAssertEqual(Set(visited), ["/usr", "/opt", "/Library", "/Users", "/Users/me", "/Users/me/Library"])
        XCTAssertEqual(visited.count, 6, "Each folder looked into once")
        XCTAssertEqual(disk.listing.reads.count, reads, "Nothing read from the disk")
    }

    // MARK: - Protected places

    func testEachProtectedPlaceHasExactlyOneKind() {
        let expected: [String: DiskCategoryKind] = [
            "Desktop": .documents, "Documents": .documents, "Downloads": .documents,
            "Library/CloudStorage": .cloudFiles, "Library/Mobile Documents": .cloudFiles,
            "Library/Containers": .appData, "Library/Group Containers": .appData,
        ]
        XCTAssertEqual(Set(ProtectedPlaces.paths), Set(expected.keys))
        for path in ProtectedPlaces.paths {
            XCTAssertEqual(DiskCategoryRules.kind(forHomePath: path), expected[path], path)
        }
        XCTAssertNil(DiskCategoryRules.kind(forHomePath: ".cargo"), "Not a named place")
        XCTAssertEqual(DiskCategoryRules.kind(forHomePath: ".Trash"), .trash)
    }

    func testCarriedSizesLandInTheirKindWithTheEarliestDate() throws {
        let (scan, top) = try Disk().startup()
        let d1 = Date(timeIntervalSince1970: 1_700_000_000), d2 = d1.addingTimeInterval(86_400)
        let categories = DiskCategorizer.categories(of: scan, top: top, root: Self.me, carried: [
            .init(path: "Documents", delta: 5000, since: d2),
            .init(path: "Desktop", delta: 10, since: d1),
            .init(path: "Library/Containers", delta: 40, since: d2),
            .init(path: "Library/CloudStorage", delta: -180, since: d2),
        ])
        let byKind = Dictionary(uniqueKeysWithValues: categories.map { ($0.kind, $0) })
        XCTAssertEqual(byKind[.documents]?.bytes, 600 + 5000 + 10)
        XCTAssertEqual(byKind[.documents]?.since, d1, "The earliest carried date")
        XCTAssertEqual(byKind[.appData]?.bytes, 2 + 190 + 9 + 40)
        XCTAssertEqual(byKind[.appData]?.since, d2)
        XCTAssertEqual(byKind[.cloudFiles]?.bytes, 170)
        XCTAssertNil(byKind[.trash]?.since)
        XCTAssertEqual(categories.first?.kind, .documents, "Sorted after carrying")
    }

    func testACarriedSizeAloneMakesItsKind() throws {
        let listing = DiskFakeListing()
        listing.root("/H")
        listing.folder("/H", [listing.file("notes", 5)])
        var top: [DiskNodeSummary] = []
        let scan = DiskScanner(listing: listing, workers: 1, clock: { 0 })
            .start(try DiskScope.folder("/H", listing: listing), whenRead: { top = $1 })
        XCTAssertTrue(scan.wait(timeout: 10))
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let categories = DiskCategorizer.categories(of: scan, top: top, root: .home,
                                                    carried: [.init(path: "Library/Containers", delta: 500, since: day)])
        XCTAssertEqual(categories, [DiskCategory(kind: .appData, bytes: 500, since: day)], "Documents unread, no Library read")
    }

    func testACarriedSizeNeverTakesAKindBelowNothing() throws {
        let (scan, top) = try Disk().home()
        let categories = DiskCategorizer.categories(of: scan, top: top, root: .home,
                                                    carried: [.init(path: "Library/CloudStorage", delta: -10_000, since: Date())])
        XCTAssertNil(bytes(categories)[.cloudFiles], "Floored at nothing, so not stored")
    }

    // MARK: - Shown rows

    private func c(_ kind: DiskCategoryKind, _ bytes: UInt64) -> DiskCategory { DiskCategory(kind: kind, bytes: bytes) }

    func testShownRowsTakeTheLargestThenOther() {
        let categories = [c(.applications, 100), c(.documents, 300), c(.developer, 300), c(.trash, 50), c(.system, 200),
                          c(.appData, 10)]
        let rows = DiskCategoryList.rows(categories: categories, used: 1000, limit: 3)
        XCTAssertEqual(rows.named.map(\.kind), [.developer, .documents, .system], "Bytes, then name")
        XCTAssertEqual(rows.other, 1000 - 800)
        XCTAssertFalse(rows.overflow)
        XCTAssertEqual(DiskCategoryList.rows(categories: categories, used: 1000, limit: 10).named.count, 6)
        XCTAssertEqual(DiskCategoryList.rows(categories: categories, used: 1000, limit: 10).other, 1000 - 960)
    }

    func testOtherIsLeftOutWhenTheNamedRowsExceedTheUsedSpaceOrItIsUnknown() {
        let categories = [c(.documents, 300), c(.system, 200)]
        let over = DiskCategoryList.rows(categories: categories, used: 400, limit: 5)
        XCTAssertEqual(over.named.map(\.bytes), [300, 200], "Shown as measured")
        XCTAssertNil(over.other)
        XCTAssertTrue(over.overflow)
        let unknown = DiskCategoryList.rows(categories: categories, used: nil, limit: 5)
        XCTAssertEqual(unknown.named.count, 2)
        XCTAssertNil(unknown.other)
        XCTAssertFalse(unknown.overflow)
        let exact = DiskCategoryList.rows(categories: categories, used: 500, limit: 5)
        XCTAssertNil(exact.other, "Other would hold nothing, so it is left out in both places")
        XCTAssertFalse(exact.overflow)
    }

    func testShownRowsNeverIncludeAnEmptyKindAndSurviveHugeNumbers() {
        let rows = DiskCategoryList.rows(categories: [c(.documents, 0), c(.trash, 5)], used: 10, limit: 5)
        XCTAssertEqual(rows.named.map(\.kind), [.trash])
        XCTAssertEqual(rows.other, 5)
        let huge = DiskCategoryList.rows(categories: [c(.documents, .max), c(.trash, 1)], used: 10, limit: 5)
        XCTAssertEqual(huge, DiskCategoryList.Rows(named: [], other: nil, overflow: true))
    }

    func testBothPlacesShowFiveNamedCategories() {
        XCTAssertEqual(DiskCategories.shownCount, 5, "Owner's mockup choice, 2026-10-26")
    }
}

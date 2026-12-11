import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
@testable import BatteryBar

/// 1.1.1 T1c: the Disk page asks before a manual scan of protected folders,
/// says so while access is missing, and the Overview says which sizes are older.
/// Synthetic file systems and injected effects only.
final class DiskAccessPageTests: XCTestCase {
    typealias Recorder = FullDiskAccessTests.Recorder
    static let scanDate = Date(timeIntervalSince1970: 1_800_000_000)

    /// /Home with Documents and Library, /Pick outside it, and the Backup disk.
    private final class Page {
        let listing = DiskFakeListing()
        let access = Recorder()
        let store = DiskBreakdownStore(persistence: DiskBreakdownTests.MemoryFile())
        var chosen: String? = "/Pick"
        var home = "/Home"
        let window: NSWindow
        lazy var environment: DiskEnvironment = {
            var environment = DiskEnvironment(
                listing: listing, workers: 2, clock: { 0 }, homePath: { [unowned self] in home },
                externalVolumes: { [DiskVolume(name: "Backup", path: "/Volumes/Backup")] },
                chooseFolder: { [unowned self] in chosen }, volumeUsage: { _ in nil },
                startTicker: { _, _ in {} }, observeUnmount: { _ in {} }, inBackground: { $0() }, onMain: { $0() },
                now: { DiskAccessPageTests.scanDate })
            environment.fullDiskAccess = access.environment
            return environment
        }()
        lazy var controller = DiskController(environment: environment, breakdown: { [unowned self] in store })

        init(granted: Bool = false) {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
            access.granted = granted
            for (path, items) in [("/Home", [("Documents", 3_000_000), ("Library", 5_000_000)]), ("/Pick", [("Big", 9_000_000)]),
                                  ("/Volumes/Backup", [("Stuff", 8_000_000)])] as [(String, [(String, UInt64)])] {
                listing.root(path)
                listing.folder(path, items.map { listing.dir($0.0) })
                for (name, bytes) in items { listing.folder(DiskFakeListing.join(path, name), [listing.file("f", bytes)]) }
            }
            window.isReleasedWhenClosed = false
            window.contentView = controller.view
            controller.attach()
        }
        var sheet: NSWindow? { window.attachedSheet ?? NSApp.windows.first { $0.sheetParent === window } }
        func cleanup() {
            if let sheet { window.endSheet(sheet) }
            controller.shutdown()
        }
    }

    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func find<T: NSView>(_ root: NSView?, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        let found = all(root).first { $0.accessibilityIdentifier() == id } as? T
        if found == nil { XCTFail("No \(id)", file: file, line: line) }
        return found
    }
    private func press(_ control: NSControl?) {
        guard let control, let action = control.action else { return XCTFail("No action") }
        NSApp.sendAction(action, to: control.target, from: control)
    }
    private func choose(_ p: Page, _ title: String) {
        guard let popup = find(p.controller.view, "disk.scope", as: NSPopUpButton.self) else { return }
        popup.selectItem(withTitle: title)
        press(popup)
    }
    private func scan(_ p: Page) { press(find(p.controller.view, "disk.scan", as: NSButton.self)) }
    private func shown(_ view: NSView?) -> Bool { view.map { !$0.isHiddenOrHasHiddenAncestor } ?? false }
    private func text(_ root: NSView?, _ id: String) -> String? { find(root, id, as: NSTextField.self)?.stringValue }

    // MARK: - 1. A manual scan without access asks first

    func testScanningHomeWithoutAccessAsksFirst() {
        let p = Page(); defer { p.cleanup() }
        scan(p)
        XCTAssertNil(p.controller.scan, "Nothing scanned yet")
        let sheet = p.sheet
        XCTAssertEqual(text(sheet?.contentView, "access.title"), "Measure protected folders too?")
        XCTAssertEqual(text(sheet?.contentView, "access.body"),
                       "With Full Disk Access, Haris measures everything without asking. Scan anyway, and macOS may ask about each protected folder.")
        let cancel = find(sheet?.contentView, "access.notNow", as: NSButton.self)
        XCTAssertEqual(cancel?.title, "Cancel")
        XCTAssertEqual(cancel?.keyEquivalent, "\u{1b}")
        XCTAssertEqual(find(sheet?.contentView, "access.scanAnyway", as: NSButton.self)?.title, "Scan anyway")
        let open = find(sheet?.contentView, "access.open", as: NSButton.self)
        XCTAssertEqual(open?.title, "Open System Settings")
        XCTAssertTrue(sheet?.defaultButtonCell === open?.cell)
        XCTAssertFalse(shown(find(sheet?.contentView, "access.status", as: NSTextField.self)), "No waiting before Settings opens")
    }

    func testCancelScansNothing() {
        let p = Page(); defer { p.cleanup() }
        scan(p)
        press(find(p.sheet?.contentView, "access.notNow", as: NSButton.self))
        XCTAssertNil(p.sheet)
        XCTAssertNil(p.controller.scan)
        XCTAssertEqual(p.access.stoppedTickers, 1)
    }

    func testScanAnywayScansAndIsNotAskedAgainUntilHarisQuits() {
        let p = Page(); defer { p.cleanup() }
        scan(p)
        press(find(p.sheet?.contentView, "access.scanAnyway", as: NSButton.self))
        XCTAssertNil(p.sheet)
        XCTAssertEqual(p.controller.scan?.scope.root, "/Home", "Scanned at once")
        XCTAssertTrue(p.controller.scan?.wait(timeout: 5) ?? false)
        XCTAssertTrue(p.controller.scan?.scope.skipped.isEmpty ?? false, "Nothing skipped: macOS may ask per folder")
        choose(p, "Startup Disk")
        p.listing.root("/")
        p.listing.folder("/", [])
        scan(p)
        XCTAssertNil(p.sheet, "Asked once per launch")
        XCTAssertEqual(p.controller.scan?.scope.root, "/")
    }

    func testGrantingAccessFromTheSheetThenScans() {
        let p = Page(); defer { p.cleanup() }
        scan(p)
        let sheet = p.sheet
        press(find(sheet?.contentView, "access.open", as: NSButton.self))
        XCTAssertEqual(p.access.opened, 1)
        XCTAssertTrue(shown(find(sheet?.contentView, "access.status", as: NSTextField.self)))
        XCTAssertEqual(text(sheet?.contentView, "access.status"), "Waiting for access…")
        XCTAssertTrue(shown(find(sheet?.contentView, "access.reopen", as: NSButton.self)))
        p.access.granted = true
        p.access.tick()
        XCTAssertEqual(text(sheet?.contentView, "access.status"), "Full Disk Access is on.")
        XCTAssertFalse(shown(find(sheet?.contentView, "access.scanAnyway", as: NSButton.self)))
        XCTAssertNil(p.controller.scan, "The confirmation shows first")
        p.access.fireTimers()
        XCTAssertNil(p.sheet)
        XCTAssertEqual(p.controller.scan?.scope.root, "/Home", "Then the scan starts")
    }

    func testWithAccessScanStartsAtOnce() {
        let p = Page(granted: true); defer { p.cleanup() }
        scan(p)
        XCTAssertNil(p.sheet)
        XCTAssertEqual(p.controller.scan?.scope.root, "/Home")
    }

    func testOnlyScopesThatHoldProtectedFoldersAsk() {
        let p = Page(); defer { p.cleanup() }
        choose(p, "Backup")
        scan(p)
        XCTAssertNil(p.sheet, "An external disk")
        XCTAssertEqual(p.controller.scan?.scope.root, "/Volumes/Backup")
        _ = p.controller.scan?.wait(timeout: 5)
        p.chosen = "/Pick"
        choose(p, "Choose Folder…")
        scan(p)
        XCTAssertNil(p.sheet, "A folder outside Home")
        XCTAssertEqual(p.controller.scan?.scope.root, "/Pick")
        _ = p.controller.scan?.wait(timeout: 5)
        p.chosen = "/Home/Documents"
        p.listing.root("/Home/Documents")
        choose(p, "Choose Folder…")
        scan(p)
        XCTAssertNotNil(p.sheet, "A folder inside Home may be protected")
        XCTAssertEqual(p.controller.scan?.scope.root, "/Pick", "Still the last scan")
    }

    private func asks(_ p: Page, _ folder: String) -> Bool {
        p.chosen = folder
        choose(p, "Choose Folder…")
        scan(p)
        defer { if let sheet = p.sheet { p.window.endSheet(sheet) } }
        _ = p.controller.scan?.wait(timeout: 5)
        return p.sheet != nil
    }

    func testAFolderReachedThroughALinkOrAnotherCaseStillAsks() {
        let p = Page(); defer { p.cleanup() }
        p.listing.links["/Shortcut"] = "/Home/Documents"
        p.listing.root("/Home/Documents")
        XCTAssertTrue(asks(p, "/Shortcut"), "A link into Home")
        p.listing.ignoresCase = true
        XCTAssertTrue(asks(p, "/home/documents"), "Another case on a disk that ignores it")
        p.listing.ignoresCase = false
        p.listing.root("/home/documents")
        XCTAssertFalse(asks(p, "/home/documents"), "Another folder on a disk that minds case")
        p.listing.root("/HomeX")
        p.listing.folder("/HomeX", [])
        XCTAssertFalse(asks(p, "/HomeX"), "Only whole path parts count")
    }

    func testAHomeReachedThroughALinkStillAsks() {
        let p = Page(); defer { p.cleanup() }
        p.home = "/Users/me"
        p.listing.links["/Users/me"] = "/Home"
        p.listing.root("/Home/Documents")
        XCTAssertTrue(asks(p, "/Home/Documents"))
    }

    func testQuittingWhileTheGrantIsConfirmedStartsNoScan() {
        let p = Page(); defer { p.cleanup() }
        scan(p)
        press(find(p.sheet?.contentView, "access.open", as: NSButton.self))
        p.access.granted = true
        p.access.tick()
        XCTAssertEqual(p.access.timers.count, 1, "The confirmation waits to close")
        p.controller.shutdown()
        XCTAssertNil(p.controller.scan, "Nothing starts while Haris stops")
        XCTAssertEqual(p.access.cancelledTimers, 1)
        p.access.fireTimers()
        XCTAssertNil(p.controller.scan)
    }

    // MARK: - 2. The Disk page note

    func testTheNoteShowsOnlyWhileAccessIsMissing() {
        let p = Page(); defer { p.cleanup() }
        let note = find(p.controller.view, "disk.access.note")
        XCTAssertTrue(shown(note))
        XCTAssertEqual(text(p.controller.view, "disk.access.text"),
                       "Protected folders aren't measured without Full Disk Access. Automatic updates skip them without asking.")
        XCTAssertEqual(find(p.controller.view, "disk.access.allow", as: NSButton.self)?.title, "Allow access")
        p.access.granted = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertFalse(shown(note), "Read again when Haris becomes active")
        p.access.granted = false
        p.controller.windowOpened()
        XCTAssertTrue(shown(note), "Read again when the window opens")
        let with = Page(granted: true); defer { with.cleanup() }
        XCTAssertFalse(shown(find(with.controller.view, "disk.access.note")))
    }

    func testTheNoteCountsTheFoldersCarriedFromAnEarlierScan() {
        let earlier = Self.scanDate.addingTimeInterval(-86_400)
        func shownText(_ carried: Int) -> String? {
            let p = Page(); defer { p.cleanup() }
            let places = ProtectedPlaces.paths.prefix(3).enumerated().map { index, path in
                DiskBreakdown.Protected(path: path, bytes: 1_000, date: index < carried ? earlier : Self.scanDate)
            }
            p.store.record(DiskBreakdown(scope: "Home", date: Self.scanDate, items: [.init(name: "Library", bytes: 5)],
                                         automatic: true, protected: Array(places)))
            p.controller.windowOpened()
            return text(p.controller.view, "disk.access.text")
        }
        XCTAssertEqual(shownText(2), "2 protected folders weren't measured. Automatic updates skip them without asking.")
        XCTAssertEqual(shownText(1), "1 protected folder wasn't measured. Automatic updates skip them without asking.")
        XCTAssertEqual(shownText(0), "Protected folders aren't measured without Full Disk Access. Automatic updates skip them without asking.")
    }

    /// B8 step 3 (Issue #499): a Startup Disk record carries protected folders too.
    func testTheNoteCountsFoldersCarriedByAStartupDiskRecord() {
        let p = Page(); defer { p.cleanup() }
        let earlier = Self.scanDate.addingTimeInterval(-86_400)
        p.store.record(DiskBreakdown(scope: "Startup Disk", date: Self.scanDate, items: [.init(name: "Users", bytes: 5)],
                                     protected: [.init(path: "Desktop", bytes: 1_000, date: earlier),
                                                 .init(path: "Documents", bytes: 1_000, date: earlier),
                                                 .init(path: "Downloads", bytes: 1_000, date: Self.scanDate)]))
        p.controller.windowOpened()
        XCTAssertEqual(text(p.controller.view, "disk.access.text"),
                       "2 protected folders weren't measured. Automatic updates skip them without asking.")
    }

    func testAllowAccessShowsTheFirstRunSheetAndTheNoteFollows() {
        let p = Page(); defer { p.cleanup() }
        press(find(p.controller.view, "disk.access.allow", as: NSButton.self))
        XCTAssertEqual(text(p.sheet?.contentView, "access.title"), "Let Haris measure all your folders")
        p.access.granted = true
        p.access.tick()
        p.access.fireTimers()
        XCTAssertNil(p.sheet)
        XCTAssertFalse(shown(find(p.controller.view, "disk.access.note")), "Read again when the sheet closes")
    }

    func testAllowAccessIsInTheTabLoopWhileShown() {
        let p = Page(); defer { p.cleanup() }
        guard let allow = find(p.controller.view, "disk.access.allow", as: NSButton.self) else { return }
        XCTAssertTrue(all(p.controller.view).contains { $0.nextKeyView === allow }, "Reached with Tab")
        XCTAssertNotNil(allow.nextKeyView)
        XCTAssertEqual(allow.accessibilityLabel(), "Allow Full Disk Access")
    }

    // MARK: - 3. The Overview's as-of line

    func testTheOverviewSaysWhichSizesAreFromAnEarlierScan() {
        let zone = TimeZone(secondsFromGMT: 3 * 3_600)!
        let f = OverviewFormat(timeZone: zone)
        let now = Self.scanDate.addingTimeInterval(2 * 3_600 + 60)
        let oct20 = Date(timeIntervalSince1970: 1_792_486_800) // 2026-10-20 12:00 +0300
        var source = OverviewDiskSource(scope: "Home", date: Self.scanDate, automatic: true)
        XCTAssertEqual(f.scanNote(source, now: now), "Updated automatically, 2 hours ago")
        source.asOf = ["Documents"]; source.asOfDate = oct20
        XCTAssertEqual(f.scanNote(source, now: now), "Updated automatically, 2 hours ago · Documents as of Oct 20")
        source.asOf = ["Library", "Documents"]
        XCTAssertEqual(f.scanNote(source, now: now), "Updated automatically, 2 hours ago · Library and Documents as of Oct 20")
        source.asOf = ["Library", "Documents", "Desktop"]
        XCTAssertEqual(f.scanNote(source, now: now), "Updated automatically, 2 hours ago · Library, Documents and Desktop as of Oct 20")
    }

    func testTheOverviewTakesTheOldestDateFromTheRecord() {
        let older = Self.scanDate.addingTimeInterval(-3 * 86_400), old = Self.scanDate.addingTimeInterval(-86_400)
        let breakdown = DiskBreakdown(scope: "Home", date: Self.scanDate, items: [.init(name: "Library", bytes: 5_000_000)],
                                      automatic: true, categories: [
            .init(kind: .appData, bytes: 5_000_000, since: old), .init(kind: .photosAndMedia, bytes: 3_000_000),
            .init(kind: .documents, bytes: 2_000_000, since: older)])
        let source = OverviewController.diskSource(breakdown)
        XCTAssertEqual(source.asOf, ["App data & caches", "Documents"], "In the card's order, by category")
        XCTAssertEqual(source.asOfDate, older)
        let plain = OverviewController.diskSource(DiskBreakdown(scope: "Home", date: Self.scanDate, items: [.init(name: "Library", bytes: 5)]))
        XCTAssertEqual(plain.asOf, [])
        XCTAssertNil(plain.asOfDate)
    }
}

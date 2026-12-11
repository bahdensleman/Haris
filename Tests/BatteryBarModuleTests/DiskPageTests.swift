import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
@testable import BatteryBar

/// A synthetic file system for the Disk page. Never touches real files.
final class DiskFakeListing: DiskListing {
    private let lock = NSLock()
    private var entries: [String: DiskEntry] = [:]
    private var folders: [String: Result<[DiskEntry], DiskListingFailure>] = [:]
    private var gates: [String: DispatchSemaphore] = [:]
    private var waiting: [String: DispatchSemaphore] = [:]
    private var inode: UInt64 = 100
    private var readPaths: [String] = []
    /// Whether this disk treats names that differ only in case as one.
    var ignoresCase = false
    func ignoresCase(at path: String) -> Bool { ignoresCase }
    /// Every folder whose items were asked for, in order.
    var reads: [String] { lock.lock(); defer { lock.unlock() }; return readPaths }

    static func join(_ parent: String, _ name: String) -> String { parent == "/" ? "/\(name)" : "\(parent)/\(name)" }
    private func identity(_ device: UInt64) -> FileIdentity { inode += 1; return FileIdentity(device: device, inode: inode) }
    func file(_ name: String, _ allocated: UInt64, logical: UInt64? = nil, dataless: Bool = false,
              identity: FileIdentity? = nil, links: UInt32 = 1, modified: Double? = nil) -> DiskEntry {
        lock.lock(); defer { lock.unlock() }
        return DiskEntry(name: name, kind: .file, identity: identity ?? self.identity(1), logical: logical ?? allocated,
                         allocated: allocated, links: links, dataless: dataless, modified: modified)
    }
    func link(_ name: String) -> DiskEntry {
        lock.lock(); defer { lock.unlock() }
        return DiskEntry(name: name, kind: .symlink, identity: identity(1), logical: 20, allocated: 0)
    }
    func dir(_ name: String, device: UInt64 = 1, dataless: Bool = false, modified: Double? = nil) -> DiskEntry {
        lock.lock(); defer { lock.unlock() }
        return DiskEntry(name: name, kind: .directory, identity: identity(device), logical: 0, allocated: 0, links: 2,
                         dataless: dataless, modified: modified)
    }
    func sharedIdentity() -> FileIdentity { lock.lock(); defer { lock.unlock() }; return identity(1) }
    func root(_ path: String) {
        let entry = dir(path == "/" ? "/" : String(path.split(separator: "/").last ?? ""))
        lock.lock(); entries[path] = entry; lock.unlock()
    }
    func folder(_ path: String, _ children: [DiskEntry]) {
        lock.lock(); defer { lock.unlock() }
        folders[path] = .success(children)
        for child in children { entries[Self.join(path, child.name)] = child }
    }
    func fail(_ path: String, _ failure: DiskListingFailure) { lock.lock(); folders[path] = .failure(failure); lock.unlock() }
    /// The item at `path` is gone from its folder, as after a move to the Trash.
    /// The item stays listed in its folder but can no longer be read itself.
    func forget(_ path: String) { lock.lock(); entries.removeValue(forKey: path); lock.unlock() }
    func remove(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        if case .success(let children)? = folders[parent] { folders[parent] = .success(children.filter { $0.name != name }) }
        entries.removeValue(forKey: path)
    }
    /// Something else now sits at `path`, or the same item became cloud-only.
    func change(_ path: String, newItem: Bool = false, dataless: Bool? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard let old = entries[path] else { return }
        let identity = newItem ? self.identity(old.identity.device) : old.identity
        entries[path] = DiskEntry(name: old.name, kind: old.kind, identity: identity, logical: old.logical,
                                  allocated: old.allocated, links: old.links, dataless: dataless ?? old.dataless)
    }
    func hold(_ path: String) { lock.lock(); gates[path] = DispatchSemaphore(value: 0); lock.unlock() }
    /// A read of `path` reached its hold and is waiting there.
    func isWaiting(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return waiting[path] != nil }
    func release(_ path: String) {
        lock.lock(); let gate = waiting.removeValue(forKey: path) ?? gates.removeValue(forKey: path); lock.unlock()
        gate?.signal()
    }
    /// Symlinks: a path starting with a key resolves to the value instead.
    var links: [String: String] = [:]
    /// Paths whose real path can't be found.
    var unresolvable: Set<String> = []
    func canonicalPath(_ path: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        if unresolvable.contains(path) { throw DiskListingFailure.missing }
        for (link, target) in links where path == link || path.hasPrefix(link + "/") {
            return target + path.dropFirst(link.count)
        }
        return path
    }
    func entry(at path: String) throws -> DiskEntry {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[path] else { throw DiskListingFailure.missing }
        return entry
    }
    func children(of path: String, expecting identity: FileIdentity) throws -> [DiskEntry] {
        lock.lock()
        readPaths.append(path)
        let gate = gates.removeValue(forKey: path)
        if let gate { waiting[path] = gate }
        lock.unlock()
        gate?.wait()
        lock.lock(); defer { lock.unlock() }
        switch folders[path] {
        case .success(let children)?: return children
        case .failure(let failure)?: throw failure
        case nil: throw DiskListingFailure.missing
        }
    }
}

/// One-shot timers the Disk page sets; a test fires them as if their time had come.
final class DiskFakeTimers {
    private var pending: [(id: Int, seconds: Double, fire: () -> Void)] = []
    private var count = 0
    /// The seconds of every timer still set, oldest first.
    var waiting: [Double] { pending.map(\.seconds) }
    func start(_ seconds: Double, _ fire: @escaping () -> Void) -> (() -> Void) {
        count += 1
        let id = count
        pending.append((id, seconds, fire))
        return { [weak self] in self?.pending.removeAll { $0.id == id } }
    }
    /// Fires every timer still set; one set meanwhile waits for the next call.
    func fireAll() {
        let due = pending
        pending = []
        due.forEach { $0.fire() }
    }
}

/// US5 step 2: the Disk page driven through its real controls with a synthetic file system.
final class DiskPageTests: XCTestCase {
    private final class Fixture {
        let listing = DiskFakeListing()
        var now: Double = 0
        var chosen: String?
        var volumes = [DiskVolume(name: "Backup", path: "/Volumes/Backup")]
        var usage: [String: (total: UInt64, available: UInt64)] = [:]
        var ticks: [(seconds: Double, tick: () -> Void)] = []
        var tickerCancels = 0
        var unmount: ((String) -> Void)?
        var unmountStops = 0
        var chooseCalls = 0
        let timers = DiskFakeTimers()
        lazy var environment = DiskEnvironment(
            listing: listing, workers: 2, clock: { [unowned self] in now }, homePath: { "/Home" },
            externalVolumes: { [unowned self] in volumes },
            chooseFolder: { [unowned self] in chooseCalls += 1; return chosen },
            volumeUsage: { [unowned self] in usage[$0] },
            startTicker: { [unowned self] seconds, tick in
                ticks.append((seconds, tick))
                return { [unowned self] in tickerCancels += 1 }
            },
            observeUnmount: { [unowned self] handler in unmount = handler; return { [unowned self] in unmountStops += 1 } },
            inBackground: { [unowned self] work in
                if deferred != nil { deferred!.append(work) } else { work(); afterBackgroundWork?() }
            },
            onMain: { $0() },
            startTimer: { [unowned self] in timers.start($0, $1) })
        /// When set, page preparation waits here instead of running at once.
        var deferred: [() -> Void]?
        /// Runs right after each piece of background work that ran at once.
        var afterBackgroundWork: (() -> Void)?
        lazy var controller = DiskController(environment: environment)
        var window: MainWindowController?
        var root: NSView?

        /// /Home: big/ { a 1 MB, b 1 MB }, notes 500 KB, slow/ { c 300 KB }
        init(withWindow: Bool = false) {
            listing.root("/Home")
            listing.folder("/Home", [listing.dir("big"), listing.file("notes", 500_000), listing.dir("slow")])
            listing.folder("/Home/big", [listing.file("a", 1_000_000, logical: 1_200_000), listing.file("b", 1_000_000)])
            listing.folder("/Home/slow", [listing.file("c", 300_000)])
            if withWindow {
                let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
                window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { self.root = $0 },
                    showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                    diskEnvironment: { [unowned self] in environment })
            } else {
                controller.attach()
            }
        }
        var pageView: NSView { root ?? controller.view }
        /// Lets the scan finish, then one display tick.
        func finish() {
            XCTAssertTrue(controller.scan?.wait(timeout: 5) ?? false)
            tick()
        }
        func tick() { ticks.last?.tick() }
        func cleanup() { controller.shutdown(); window?.shutdown() }
    }

    // MARK: - Driving the real controls

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func view<T: NSView>(_ f: Fixture, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        let found = descendants(f.pageView).first { $0.accessibilityIdentifier() == id } as? T
        if found == nil { XCTFail("Missing \(T.self) \(id)", file: file, line: line) }
        return found
    }
    private func has(_ f: Fixture, _ id: String) -> Bool { descendants(f.pageView).contains { $0.accessibilityIdentifier() == id } }
    private func fire(_ control: NSControl?, file: StaticString = #filePath, line: UInt = #line) {
        guard let control, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("Control has no action", file: file, line: line)
        }
        _ = target.perform(action, with: control)
    }
    private func press(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        fire(view(f, id, as: NSButton.self, file: file, line: line), file: file, line: line)
    }
    private func choose(_ f: Fixture, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let popup = view(f, "disk.scope", as: NSPopUpButton.self, file: file, line: line) else { return }
        XCTAssertNotNil(popup.item(withTitle: title), "Offers \(title)", file: file, line: line)
        popup.selectItem(withTitle: title)
        fire(popup, file: file, line: line)
    }
    private func text(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        view(f, id, as: NSTextField.self, file: file, line: line)?.stringValue ?? ""
    }
    private func shown(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard let found = view(f, id, file: file, line: line) else { return false }
        return !found.isHiddenOrHasHiddenAncestor
    }
    private func table(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSTableView? {
        view(f, id, as: NSTableView.self, file: file, line: line)
    }
    /// What VoiceOver reads for each row of a column or list.
    private func rows(_ f: Fixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        guard let table = table(f, id, file: file, line: line) else { return [] }
        return (0..<table.numberOfRows).map {
            table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() ?? ""
        }
    }
    private func select(_ f: Fixture, _ id: String, row name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let table = table(f, id, file: file, line: line) else { return }
        guard let index = rows(f, id).firstIndex(where: { $0.hasPrefix(name + ",") }) else {
            return XCTFail("No row \(name) in \(id)", file: file, line: line)
        }
        table.selectRowIndexes([index], byExtendingSelection: false)
    }
    private func selectedRow(_ f: Fixture, _ id: String) -> String? {
        guard let table = table(f, id), table.selectedRow >= 0 else { return nil }
        let shown = rows(f, id)
        return table.selectedRow < shown.count ? shown[table.selectedRow] : nil
    }
    private func key(_ f: Fixture, _ id: String, _ code: UInt16, _ character: Int) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                     context: nil, characters: String(UnicodeScalar(character)!),
                                     charactersIgnoringModifiers: String(UnicodeScalar(character)!), isARepeat: false, keyCode: code)!
        table(f, id)?.keyDown(with: event)
    }
    private func scanHome(_ f: Fixture) {
        choose(f, "Home Folder")
        press(f, "disk.scan")
    }

    // MARK: - Criterion 1: choosing what to scan

    func testScopesOfferHomeTheStartupDiskExternalDisksAndAFolder() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(view(f, "disk.scope", as: NSPopUpButton.self)?.itemTitles.filter { !$0.isEmpty },
                       ["Home Folder", "Startup Disk", "Backup", "Choose Folder…"])
        XCTAssertEqual(text(f, "disk.status"), "Choose what to scan, then press Scan.")
        XCTAssertEqual(view(f, "disk.scan", as: NSButton.self)?.title, "Scan")
    }

    func testChoosingAFolderUsesItAndCancellingChangesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        choose(f, "Home Folder")
        f.chosen = nil
        choose(f, "Choose Folder…")
        XCTAssertEqual(view(f, "disk.scope", as: NSPopUpButton.self)?.titleOfSelectedItem, "Home Folder", "Cancel keeps the last choice")
        f.listing.root("/Projects")
        f.listing.folder("/Projects", [f.listing.file("app", 2_000_000)])
        f.chosen = "/Projects"
        choose(f, "Choose Folder…")
        XCTAssertEqual(view(f, "disk.scope", as: NSPopUpButton.self)?.titleOfSelectedItem, "Projects")
        press(f, "disk.scan")
        f.finish()
        XCTAssertEqual(rows(f, "disk.column.0"), ["app, 2 MB (100%)"])
    }

    func testAnUnreadableScopeExplains() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.fail("/Home", .denied)
        scanHome(f)
        f.finish()
        XCTAssertEqual(text(f, "disk.status"),
                       "Can't read this location. Allow access in System Settings › Privacy & Security, or choose another folder.")
    }

    // MARK: - Criterion 2: honest progress and Stop

    func testScanningShowsCountsAndTimeThenTheResult() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        XCTAssertEqual(view(f, "disk.scan", as: NSButton.self)?.title, "Stop")
        XCTAssertEqual(f.ticks.first?.seconds, 0.5, "The page refreshes twice a second while scanning")
        XCTAssertTrue(waitFor { f.controller.scan?.progress.files == 3 })
        f.now = 3
        f.tick()
        XCTAssertEqual(text(f, "disk.status"), "Scanning… 3 files · 2 folders · 3.0 s")
        XCTAssertEqual(rows(f, "disk.column.0").first, "big, 2 MB (80%), 2 items", "Results appear while scanning")
        f.now = 5
        f.listing.release("/Home/slow")
        f.finish()
        XCTAssertEqual(text(f, "disk.status"), "Done in 5.0 s · 4 files · 2 folders")
        XCTAssertEqual(view(f, "disk.scan", as: NSButton.self)?.title, "Scan")
        XCTAssertEqual(rows(f, "disk.column.0"), ["big, 2 MB (71%), 2 items", "notes, 500 KB (18%)", "slow, 300 KB (11%), 1 item"])
    }

    func testStopKeepsAPartialResultMarkedIncomplete() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        XCTAssertTrue(waitFor { f.controller.scan?.progress.files == 3 })
        f.now = 2
        press(f, "disk.scan")
        XCTAssertEqual(text(f, "disk.status"), "Stopped after 2.0 s · incomplete result · 3 files · 2 folders")
        XCTAssertTrue(rows(f, "disk.column.0").contains("slow, not scanned"))
        f.listing.release("/Home/slow")
    }

    // MARK: - Criterion 3: sizes and unknowns as they are

    func testRowsShowSizesSharesAndEveryUnknownState() {
        let f = Fixture(); defer { f.cleanup() }
        let shared = f.listing.sharedIdentity()
        f.listing.folder("/Home", [f.listing.file("movie", 3_000_000), f.listing.dir("locked"), f.listing.dir("iCloud Drive", dataless: true),
                                   f.listing.file("cloud.pdf", 0, logical: 4_000_000, dataless: true),
                                   f.listing.dir("Backup", device: 2), f.listing.file("first", 1_000_000, identity: shared, links: 2),
                                   f.listing.file("second", 1_000_000, identity: shared, links: 2)])
        f.listing.fail("/Home/locked", .denied)
        scanHome(f)
        f.finish()
        let shown = Set(rows(f, "disk.column.0"))
        XCTAssertTrue(shown.contains("movie, 3 MB (75%)"))
        XCTAssertTrue(shown.contains("locked, unknown size, can't be read"))
        XCTAssertTrue(shown.contains("iCloud Drive, unknown size, in iCloud and not downloaded"))
        XCTAssertTrue(shown.contains("cloud.pdf, 4 MB in iCloud, not downloaded"))
        XCTAssertTrue(shown.contains("Backup, on another disk, not scanned"))
        XCTAssertTrue(shown.contains("first, 1 MB (25%)") != shown.contains("second, 1 MB (25%)"), "One name carries the shared file")
        XCTAssertTrue(shown.contains("first, counted elsewhere") || shown.contains("second, counted elsewhere"))
        XCTAssertTrue(text(f, "disk.status").hasSuffix("· 1 unreadable"), text(f, "disk.status"))
    }

    func testAFolderWithUnknownPartsSaysSoOnceTheScanEnds() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home", [f.listing.dir("outer")])
        f.listing.folder("/Home/outer", [f.listing.file("known", 1_000_000), f.listing.dir("locked"), f.listing.dir("inner")])
        f.listing.fail("/Home/outer/locked", .denied)
        f.listing.folder("/Home/outer/inner", [])
        f.listing.hold("/Home/outer/inner")
        scanHome(f)
        XCTAssertTrue(waitFor { f.controller.scan?.progress.folders == 3 })
        f.tick()
        XCTAssertEqual(rows(f, "disk.column.0"), ["outer, at least 1 MB (100%), 3 items so far"], "Still being read")
        f.listing.release("/Home/outer/inner")
        f.finish()
        XCTAssertEqual(rows(f, "disk.column.0"), ["outer, at least 1 MB (100%), 3 items, part unknown"],
                       "Done, but something inside couldn't be read")
        select(f, "disk.column.0", row: "outer")
        XCTAssertEqual(text(f, "disk.selection"), "/Home/outer — 1 MB on disk, 1 MB in size, 3 items, part unknown")
    }

    func testSelectionShowsBothSizesCountsAndPath() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        select(f, "disk.column.0", row: "big")
        XCTAssertEqual(text(f, "disk.selection"), "/Home/big — 2 MB on disk, 2.2 MB in size, 2 items")
    }

    // MARK: - Criterion 4: columns, keyboard, largest files, rescan

    func testSelectingAFolderOpensItsColumnAndKeepsTheSelectionWhileScanning() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        XCTAssertTrue(waitFor { f.controller.scan?.progress.files == 3 })
        f.tick()
        select(f, "disk.column.0", row: "big")
        XCTAssertEqual(rows(f, "disk.column.1"), ["a, 1 MB (50%)", "b, 1 MB (50%)"])
        f.listing.release("/Home/slow")
        f.finish()
        XCTAssertEqual(selectedRow(f, "disk.column.0"), "big, 2 MB (71%), 2 items", "The same item stays selected")
        XCTAssertEqual(rows(f, "disk.column.1").count, 2)
        select(f, "disk.column.0", row: "notes")
        XCTAssertFalse(has(f, "disk.column.1"), "A file opens no column")
    }

    func testArrowKeysMoveBetweenColumns() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        select(f, "disk.column.0", row: "big")
        key(f, "disk.column.0", 124, NSRightArrowFunctionKey)
        XCTAssertEqual(selectedRow(f, "disk.column.1"), "a, 1 MB (50%)", "Right goes into the folder")
        key(f, "disk.column.1", 123, NSLeftArrowFunctionKey)
        XCTAssertNil(selectedRow(f, "disk.column.1"))
        XCTAssertEqual(selectedRow(f, "disk.column.0"), "big, 2 MB (71%), 2 items", "Left goes back to the folder")
    }

    func testLargestFilesListsFilesInsideTheSelectedFolder() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        guard let mode = view(f, "disk.mode", as: NSSegmentedControl.self) else { return }
        mode.selectedSegment = 1
        fire(mode)
        XCTAssertTrue(shown(f, "disk.largest"))
        XCTAssertEqual(rows(f, "disk.largest").prefix(3), ["a, 1 MB, /Home/big", "b, 1 MB, /Home/big", "notes, 500 KB, /Home"])
        mode.selectedSegment = 0
        fire(mode)
        select(f, "disk.column.0", row: "slow")
        mode.selectedSegment = 1
        fire(mode)
        XCTAssertEqual(rows(f, "disk.largest"), ["c, 300 KB, /Home/slow"], "Only inside the selected folder")
    }

    func testRescanFolderReadsTheSelectedFolderAgain() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        XCTAssertEqual(view(f, "disk.rescan", as: NSButton.self)?.isEnabled, false, "Nothing selected yet")
        select(f, "disk.column.0", row: "big")
        XCTAssertEqual(view(f, "disk.rescan", as: NSButton.self)?.isEnabled, true)
        f.listing.folder("/Home/big", [f.listing.file("a", 1_000_000), f.listing.file("b", 1_000_000), f.listing.file("new", 2_000_000)])
        press(f, "disk.rescan")
        f.finish()
        XCTAssertEqual(selectedRow(f, "disk.column.0"), "big, 4 MB (83%), 3 items")
        XCTAssertEqual(rows(f, "disk.column.1").first, "new, 2 MB (50%)")
    }

    // MARK: - Criterion 5: a disconnected disk and a new scan

    func testAnUnmountedDiskMarksTheResult() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.root("/Volumes/Backup")
        f.listing.folder("/Volumes/Backup", [f.listing.dir("photos")])
        f.listing.folder("/Volumes/Backup/photos", [f.listing.file("p", 1_000_000)])
        f.listing.hold("/Volumes/Backup/photos")
        choose(f, "Backup")
        press(f, "disk.scan")
        XCTAssertTrue(waitFor { f.controller.scan?.progress.folders == 1 })
        f.unmount?("/Volumes/Other")
        XCTAssertEqual(f.controller.scan?.progress.state, .scanning, "Another disk going away changes nothing")
        f.unmount?("/Volumes/Backup")
        f.tick()
        XCTAssertEqual(text(f, "disk.status"), "The disk was disconnected · this result is out of date")
        XCTAssertEqual(view(f, "disk.scan", as: NSButton.self)?.title, "Scan")
        f.listing.release("/Volumes/Backup/photos")
    }

    func testANewScanReplacesTheOldResult() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        select(f, "disk.column.0", row: "big")
        f.listing.folder("/Home", [f.listing.file("only", 1_000_000)])
        press(f, "disk.scan")
        f.finish()
        XCTAssertEqual(rows(f, "disk.column.0"), ["only, 1 MB (100%)"])
        XCTAssertFalse(has(f, "disk.column.1"))
    }

    // MARK: - Codex round 1

    func testLargestFilesKeepUnknownAndCloudWords() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home", [f.listing.file("movie", 3_000_000), f.listing.file("cloud.pdf", 0, logical: 4_000_000, dataless: true),
                                   DiskEntry(name: "odd", kind: .other, identity: FileIdentity(device: 0, inode: 0),
                                             logical: 0, allocated: 0, readable: false)])
        scanHome(f)
        f.finish()
        guard let mode = view(f, "disk.mode", as: NSSegmentedControl.self) else { return }
        mode.selectedSegment = 1
        fire(mode)
        let shown = Set(rows(f, "disk.largest"))
        XCTAssertTrue(shown.contains("movie, 3 MB, /Home"))
        XCTAssertTrue(shown.contains("cloud.pdf, 4 MB in iCloud, not downloaded, /Home"), "\(shown)")
        XCTAssertTrue(shown.contains("odd, unknown size, can't be read, /Home"), "\(shown)")
    }

    func testTheLargestFilesSelectionIsKeptAndDescribed() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        XCTAssertTrue(waitFor { f.controller.scan?.progress.files == 3 })
        guard let mode = view(f, "disk.mode", as: NSSegmentedControl.self) else { return }
        mode.selectedSegment = 1
        fire(mode)
        select(f, "disk.largest", row: "notes")
        XCTAssertEqual(text(f, "disk.selection"), "/Home/notes — 500 KB on disk, 500 KB in size")
        f.listing.release("/Home/slow")
        f.finish()
        XCTAssertEqual(selectedRow(f, "disk.largest"), "notes, 500 KB, /Home", "The same file stays selected as the list grows")
        XCTAssertEqual(text(f, "disk.selection"), "/Home/notes — 500 KB on disk, 500 KB in size")
    }

    /// Runs queued page preparations in order until none are left.
    private func drain(_ f: Fixture) {
        while let next = f.deferred?.first { f.deferred?.removeFirst(); next() }
    }

    func testRefreshIsPreparedAwayFromTheMainThreadOneAtATime() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        XCTAssertTrue(waitFor { f.controller.scan?.progress.files == 3 })
        f.deferred = []
        f.now = 3; f.tick()
        f.now = 4; f.tick()
        XCTAssertEqual(f.deferred?.count, 1, "A tick while one is being prepared waits instead of piling up")
        XCTAssertFalse(text(f, "disk.status").contains("3.0 s") || text(f, "disk.status").contains("4.0 s"), "Nothing is drawn until it is ready")
        f.deferred?.first?()
        XCTAssertEqual(text(f, "disk.status"), "Scanning… 3 files · 2 folders · 4.0 s", "A tick doesn't throw away a finished preparation")
        XCTAssertEqual(f.deferred?.count, 2, "The waiting tick is prepared next")
        f.deferred = nil
        f.listing.release("/Home/slow")
    }

    func testAChangeDuringPreparationDropsTheOlderResult() {
        let f = Fixture(); defer { f.cleanup() }
        // Keep the scan running past its first draw, so the display ticker exists
        // even when the tiny scan would otherwise end first on a busy machine.
        f.listing.hold("/Home/slow")
        scanHome(f)
        XCTAssertFalse(f.ticks.isEmpty, "setup: the display ticker runs while scanning")
        f.listing.release("/Home/slow")
        f.finish()
        f.deferred = []
        f.tick()
        select(f, "disk.column.0", row: "big")
        XCTAssertEqual(f.deferred?.count, 1)
        f.deferred?.first?()
        XCTAssertFalse(has(f, "disk.column.1"), "A page prepared before the click is not drawn")
        // Checked before indexing, so a failure is reported instead of crashing the bundle.
        guard let waiting = f.deferred, waiting.count == 2 else {
            return XCTFail("The click's own preparation waits after the older one; waiting: \(f.deferred?.count ?? 0)")
        }
        waiting[1]()
        XCTAssertEqual(rows(f, "disk.column.1").count, 2)
        f.deferred = nil
    }

    func testRightArrowMovesOnlyIntoAPreparedColumn() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        f.deferred = []
        select(f, "disk.column.0", row: "big")
        key(f, "disk.column.0", 124, NSRightArrowFunctionKey)
        drain(f)
        XCTAssertEqual(selectedRow(f, "disk.column.0"), "big, 2 MB (71%), 2 items")
        XCTAssertNil(selectedRow(f, "disk.column.1"), "The folder's column wasn't shown yet, so Right did nothing")
        key(f, "disk.column.0", 124, NSRightArrowFunctionKey)
        drain(f)
        XCTAssertEqual(selectedRow(f, "disk.column.1"), "a, 1 MB (50%)", "Right uses the column already shown")
        f.deferred = nil
    }

    func testTheLargestFilesSelectionFollowsTheShownList() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        guard let mode = view(f, "disk.mode", as: NSSegmentedControl.self) else { return }
        mode.selectedSegment = 1; fire(mode)
        select(f, "disk.largest", row: "a")
        XCTAssertEqual(text(f, "disk.selection"), "/Home/big/a — 1 MB on disk, 1.2 MB in size")
        mode.selectedSegment = 0; fire(mode)
        select(f, "disk.column.0", row: "slow")
        mode.selectedSegment = 1; fire(mode)
        XCTAssertEqual(rows(f, "disk.largest"), ["c, 300 KB, /Home/slow"])
        XCTAssertNil(selectedRow(f, "disk.largest"))
        XCTAssertEqual(text(f, "disk.selection"), "", "Nothing outside the list is described")
    }

    func testOldRowsCannotSelectAnythingInANewScan() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        f.listing.folder("/Home", [f.listing.file("only", 1_000_000), f.listing.file("other", 500_000)])
        f.deferred = []
        press(f, "disk.scan")
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        select(f, "disk.column.0", row: "big")
        drain(f)
        f.deferred = nil
        f.tick()
        XCTAssertEqual(rows(f, "disk.column.0"), ["only, 1 MB (67%)", "other, 500 KB (33%)"])
        XCTAssertNil(selectedRow(f, "disk.column.0"), "A row from the old scan selects nothing in the new one")
        XCTAssertEqual(text(f, "disk.selection"), "")
    }

    func testSharesAreTakenFromTheRowsShown() {
        func item(_ name: String, _ size: UInt64) -> DiskNodeSummary {
            DiskNodeSummary(id: DiskNodeID(index: 1), name: name, kind: .file, state: .complete,
                            allocated: size, logical: size, files: 0, folders: 0)
        }
        // A folder total read before a large child arrived must not give 9900%.
        let rows = DiskText.column([item("new", 99_000_000), item("old", 1_000_000)])
        XCTAssertEqual(rows.map(\.label), ["new, 99 MB (99%)", "old, 1 MB (1%)"])
        XCTAssertTrue(rows.allSatisfy { $0.fraction <= 1 })
        XCTAssertEqual(DiskText.column([item("empty", 0)]).first?.label, "empty, 0 bytes (0%)")
    }

    func testAnotherChoiceSaysWhichScanIsShown() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        XCTAssertFalse(shown(f, "disk.result"))
        choose(f, "Startup Disk")
        XCTAssertTrue(shown(f, "disk.result"))
        XCTAssertEqual(text(f, "disk.result"), "Showing the last scan of Home Folder. Press Scan to scan Startup Disk.")
        choose(f, "Home Folder")
        XCTAssertFalse(shown(f, "disk.result"))
    }

    func testUnmountWhileHiddenDisconnectsButDrawsOnlyOnReturn() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.root("/Volumes/Backup")
        f.listing.folder("/Volumes/Backup", [f.listing.dir("photos")])
        f.listing.folder("/Volumes/Backup/photos", [f.listing.file("p", 1_000_000)])
        f.listing.hold("/Volumes/Backup/photos")
        choose(f, "Backup")
        press(f, "disk.scan")
        XCTAssertTrue(waitFor { f.controller.scan?.progress.folders == 1 })
        f.tick()
        let before = text(f, "disk.status")
        f.controller.detach()
        f.unmount?("/Volumes/Backup")
        XCTAssertEqual(f.controller.scan?.progress.state, .disconnected, "The scan stops at once")
        XCTAssertEqual(text(f, "disk.status"), before, "A hidden page isn't redrawn")
        f.controller.attach()
        XCTAssertEqual(text(f, "disk.status"), "The disk was disconnected · this result is out of date")
        f.listing.release("/Volumes/Backup/photos")
    }

    // MARK: - Reported disk use, only where it compares

    func testWholeDisksCompareWithWhatMacOSReports() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.root("/")
        f.listing.folder("/", [f.listing.file("system", 30_000_000_000)])
        f.usage["/"] = (total: 100_000_000_000, available: 60_000_000_000)
        choose(f, "Startup Disk")
        press(f, "disk.scan")
        f.finish()
        XCTAssertTrue(shown(f, "disk.volume"))
        XCTAssertEqual(text(f, "disk.volume"),
                       "macOS reports 40 GB used on this disk. This scan counted 30 GB; the other 10 GB isn't counted here (system files, snapshots, other users, hidden or unreadable items) and isn't something you can delete.")
        f.usage["/Home"] = (total: 100_000_000_000, available: 60_000_000_000)
        choose(f, "Home Folder")
        press(f, "disk.scan")
        f.finish()
        XCTAssertFalse(shown(f, "disk.volume"), "A folder is not a whole disk, so nothing is compared")
    }

    // MARK: - Page lifecycle and the window

    func testLeavingThePageStopsRefreshingButNotTheScan() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        f.controller.detach()
        XCTAssertEqual(f.tickerCancels, 1)
        XCTAssertEqual(f.controller.scan?.progress.state, .scanning)
        f.listing.release("/Home/slow")
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        f.controller.attach()
        XCTAssertTrue(text(f, "disk.status").hasPrefix("Done in"), "Showing the page again shows where it got to")
    }

    func testShutdownStopsTheScanAndUnmountWatching() {
        let f = Fixture()
        f.listing.hold("/Home/slow")
        scanHome(f)
        let scan = f.controller.scan
        f.controller.shutdown()
        XCTAssertEqual(scan?.progress.state, .stopped)
        XCTAssertEqual(f.unmountStops, 1)
        f.listing.release("/Home/slow")
    }

    func testTheWindowShowsTheDiskPageInItsTabLoop() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.disk)
        XCTAssertEqual(view(f, "disk.scope", as: NSPopUpButton.self)?.titleOfSelectedItem, "Home Folder")
        let all = descendants(f.pageView)
        let pageControls = Set(all.filter {
            $0.accessibilityIdentifier().hasPrefix("disk.") && $0 is NSControl && !($0 is NSTextField) && !$0.isHiddenOrHasHiddenAncestor
        }.map(ObjectIdentifier.init))
        guard let start = all.first(where: { $0 is SidebarNavButton }) else { return XCTFail("No sidebar") }
        var visited: [NSView] = []
        var next: NSView? = start
        while let current = next, visited.count < 500 {
            visited.append(current); next = current.nextKeyView
            if next === start { break }
        }
        XCTAssertTrue(next === start)
        let reached = visited.filter { pageControls.contains(ObjectIdentifier($0)) }
        XCTAssertEqual(reached.count, pageControls.count, "Tab reaches every page control")
        XCTAssertGreaterThanOrEqual(reached.count, 4)
    }

    // MARK: - Sales task 3: memory after the window closes

    func testAFinishedScanIsLetGoFiveMinutesAfterTheWindowCloses() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        weak var held = f.controller.scan
        XCTAssertNotNil(held, "setup: a finished scan")
        f.controller.detach()
        f.controller.windowClosed()
        XCTAssertEqual(f.timers.waiting, [300], "Closing the window starts a five-minute wait")
        f.deferred = []
        f.timers.fireAll()
        XCTAssertNil(f.controller.scan, "The page lets the scan go")
        XCTAssertNotNil(held, "The last reference is dropped in the background, not on the main thread")
        // Like the real queue, each piece of background work is dropped once it has run.
        var background = f.deferred ?? []
        f.deferred = nil
        while !background.isEmpty { background.removeFirst()() }
        // Its finished workers let go of it on their own as their threads end.
        XCTAssertTrue(waitFor { held == nil }, "Nothing holds the scan any more, the scanner included")
        f.controller.windowOpened()
        f.controller.attach()
        XCTAssertEqual(text(f, "disk.status"), "Choose what to scan, then press Scan.", "The page is back to no scan")
        XCTAssertEqual(view(f, "disk.scan", as: NSButton.self)?.title, "Scan")
        scanHome(f)
        f.finish()
        XCTAssertTrue(text(f, "disk.status").hasPrefix("Done in"), "A new scan works as before")
    }

    func testTheBackgroundWorkItselfFreesTheScan() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        weak var held = f.controller.scan
        XCTAssertTrue(waitFor { (held?.runningWorkers ?? 0) == 0 }, "setup: the scan's workers have ended")
        f.controller.detach()
        f.controller.windowClosed()
        var freedByTheWork = false
        f.afterBackgroundWork = { freedByTheWork = freedByTheWork || self.waitFor { held == nil } }
        f.timers.fireAll()
        f.afterBackgroundWork = nil
        XCTAssertTrue(freedByTheWork, "The background work frees the scan; the main thread never keeps it to the end")
    }

    func testReopeningWithinFiveMinutesKeepsTheScan() {
        let f = Fixture(); defer { f.cleanup() }
        scanHome(f)
        f.finish()
        let scan = f.controller.scan
        f.controller.detach()
        f.controller.windowClosed()
        f.controller.windowOpened()
        XCTAssertEqual(f.timers.waiting, [], "Opening the window again calls the wait off")
        f.timers.fireAll()
        f.controller.attach()
        XCTAssertTrue(f.controller.scan === scan, "The same result is kept")
        XCTAssertTrue(text(f, "disk.status").hasPrefix("Done in"))
    }

    func testOnlyClosingTheWindowStartsTheWaitNotSwitchingPages() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.disk)
        scanHome(f)
        guard let disk = f.window?.diskPage else { return XCTFail("No Disk page") }
        XCTAssertTrue(disk.scan?.wait(timeout: 5) ?? false)
        f.window?.select(.battery)
        f.window?.select(.disk)
        XCTAssertEqual(f.timers.waiting, [], "Moving between pages keeps the scan")
        f.window?.close()
        XCTAssertEqual(f.timers.waiting, [300], "Closing the window starts the wait")
        f.window?.open()
        XCTAssertEqual(f.timers.waiting, [], "Opening it again calls the wait off")
        f.window?.close()
        f.timers.fireAll()
        XCTAssertNil(disk.scan, "Five minutes after closing, the scan is let go")
        f.window?.open()
        XCTAssertEqual(text(f, "disk.status"), "Choose what to scan, then press Scan.")
    }

    func testARunningScanIsNotLetGoAndIsTriedAgainLater() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/slow")
        scanHome(f)
        f.controller.detach()
        f.controller.windowClosed()
        f.timers.fireAll()
        XCTAssertEqual(f.controller.scan?.progress.state, .scanning, "A running scan goes on")
        XCTAssertEqual(f.timers.waiting, [300], "The release is tried again five minutes later")
        f.listing.release("/Home/slow")
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        f.timers.fireAll()
        XCTAssertNil(f.controller.scan, "Once it has ended, the scan is let go")
    }

    private func waitFor(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline { if condition() { return true }; Thread.sleep(forTimeInterval: 0.002) }
        return condition()
    }

    func testEveryControlHasAVoiceOverNameAndTabReachesIt() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.disk)
        assertLabelledAndReachableWithTab(f.pageView, page: "disk", minimum: 9)
    }
}

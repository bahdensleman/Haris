import XCTest
import AppKit
import QuickLookUI
@testable import DiskScanCore
@testable import BatteryBar

/// US5 step 3: Reveal, Copy Path, Open and Quick Look on a synthetic file
/// system. Nothing reaches Finder, the pasteboard or Quick Look.
final class DiskActionsTests: XCTestCase {
    private final class Fixture {
        let listing = DiskFakeListing()
        var calls: [String] = []
        var confirm = false
        var asked: [String] = []
        var ticks: [() -> Void] = []
        /// When set, background work waits here.
        var deferred: [() -> Void]?
        /// Runs while the download question is open.
        var duringQuestion: (() -> Void)?
        lazy var controller = DiskController(environment: DiskEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
            chooseFolder: { nil }, volumeUsage: { _ in nil },
            startTicker: { [unowned self] _, tick in ticks.append(tick); return {} },
            observeUnmount: { _ in {} },
            actions: DiskActions(reveal: { [unowned self] in calls.append("reveal \($0)") },
                                 copyPath: { [unowned self] in calls.append("copy \($0)") },
                                 open: { [unowned self] in calls.append("open \($0)") },
                                 quickLook: { [unowned self] in calls.append("look \($0)") },
                                 confirmDownload: { [unowned self] in asked.append($0); duringQuestion?(); return confirm }),
            inBackground: { [unowned self] work in if deferred != nil { deferred!.append(work) } else { work() } },
            onMain: { $0() }))
        func drain() { while let next = deferred?.first { deferred?.removeFirst(); next() } }

        /// /Home: notes (500 KB), cloud.pdf (in iCloud), locked/ (unreadable), docs/ { a }
        init() {
            listing.root("/Home")
            listing.folder("/Home", [listing.file("notes", 500_000), listing.file("cloud.pdf", 0, logical: 4_000_000, dataless: true),
                                     listing.dir("locked"), listing.dir("docs"),
                                     DiskEntry(name: "link", kind: .symlink, identity: listing.sharedIdentity(), logical: 20, allocated: 0)])
            listing.folder("/Home/docs", [listing.file("a", 100_000)])
            listing.fail("/Home/locked", .denied)
            controller.attach()
            press("disk.scan")
            XCTAssertTrue(controller.scan?.wait(timeout: 5) ?? false)
            ticks.last?()
        }
        func cleanup() { controller.shutdown() }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func find<T: NSView>(_ id: String, as type: T.Type = T.self) -> T? {
            descendants(controller.view).first { $0.accessibilityIdentifier() == id } as? T
        }
        func press(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            guard let button = find(id, as: NSButton.self), let action = button.action, let target = button.target as? NSObject else {
                return XCTFail("Missing button \(id)", file: file, line: line)
            }
            _ = target.perform(action, with: button)
        }
        func enabled(_ id: String) -> Bool? { find(id, as: NSButton.self)?.isEnabled }
        func select(_ name: String, in id: String = "disk.column.0", file: StaticString = #filePath, line: UInt = #line) {
            guard let table = find(id, as: NSTableView.self) else { return XCTFail("Missing \(id)", file: file, line: line) }
            let labels = (0..<table.numberOfRows).map { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() ?? "" }
            guard let row = labels.firstIndex(where: { $0.hasPrefix(name + ",") }) else { return XCTFail("No row \(name)", file: file, line: line) }
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
        var message: String { find("disk.message", as: NSTextField.self).map { $0.isHiddenOrHasHiddenAncestor ? "" : $0.stringValue } ?? "missing" }
    }

    private static let buttons = ["disk.reveal", "disk.copy", "disk.open", "disk.quicklook"]

    func testActionsNeedASelectedItem() {
        let f = Fixture(); defer { f.cleanup() }
        for id in Self.buttons { XCTAssertEqual(f.enabled(id), false, id) }
        f.select("notes")
        for id in Self.buttons { XCTAssertEqual(f.enabled(id), true, id) }
    }

    func testRevealCopyOpenAndQuickLookAPlainFile() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("notes")
        for id in Self.buttons { f.press(id) }
        XCTAssertEqual(f.calls, ["reveal /Home/notes", "copy /Home/notes", "open /Home/notes", "look /Home/notes"])
        XCTAssertEqual(f.asked, [], "Nothing to download, nothing to ask")
        XCTAssertEqual(f.message, "")
    }

    func testOpeningACloudItemAsksFirst() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("cloud.pdf")
        f.press("disk.open")
        XCTAssertEqual(f.asked, ["cloud.pdf"])
        XCTAssertEqual(f.calls, [], "Declined: nothing opens")
        f.confirm = true
        f.press("disk.open")
        XCTAssertEqual(f.calls, ["open /Home/cloud.pdf"])
        f.press("disk.reveal")
        XCTAssertEqual(f.calls.last, "reveal /Home/cloud.pdf", "Showing it in Finder downloads nothing")
    }

    func testQuickLookNeverPreviewsWhatIsNotHere() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("cloud.pdf")
        f.press("disk.quicklook")
        XCTAssertEqual(f.calls, [])
        XCTAssertEqual(f.message, "Quick Look isn't available for items in iCloud that aren't downloaded, so nothing is downloaded.")
        f.select("locked")
        f.press("disk.quicklook")
        f.press("disk.open")
        XCTAssertEqual(f.calls, [])
        XCTAssertEqual(f.message, "This item can't be read.")
        f.select("notes")
        f.press("disk.quicklook")
        XCTAssertEqual(f.calls, ["look /Home/notes"])
        XCTAssertEqual(f.message, "", "A working action clears the message")
    }

    func testAnItemThatChangedSinceTheScanIsLeftAlone() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.change("/Home/notes", newItem: true)
        f.select("notes")
        for id in ["disk.reveal", "disk.open", "disk.quicklook"] { f.press(id) }
        XCTAssertEqual(f.calls, [])
        XCTAssertEqual(f.message, "This item changed since the scan. Rescan its folder first.")
        f.press("disk.copy")
        XCTAssertEqual(f.calls, ["copy /Home/notes"], "Copying a path touches nothing")
    }

    func testAFileThatWentToTheCloudSinceTheScanIsTreatedAsCloud() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.change("/Home/notes", dataless: true)
        f.select("notes")
        f.press("disk.quicklook")
        XCTAssertEqual(f.calls, [])
        f.press("disk.open")
        XCTAssertEqual(f.asked, ["notes"], "It may download now, so ask")
    }

    func testSpaceAndTheRowMenuWorkOnTheSelection() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("notes")
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                     characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        f.find("disk.column.0", as: NSTableView.self)?.keyDown(with: space)
        XCTAssertEqual(f.calls, ["look /Home/notes"], "Space is Quick Look, as in Finder")
        let menu = f.find("disk.column.0", as: NSTableView.self)?.menu
        XCTAssertEqual(menu?.items.filter { !$0.isSeparatorItem }.map(\.title), ["Show in Finder", "Copy Path", "Open", "Quick Look", "Move to Trash"])
        if let item = menu?.items.first(where: { $0.title == "Copy Path" }), let action = item.action, let target = item.target as? NSObject {
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(f.calls.last, "copy /Home/notes")
    }

    // MARK: - Codex round 1 and the owner's report

    func testANewColumnScrollsIntoView() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home/docs", [f.listing.dir("b")])
        f.listing.folder("/Home/docs/b", [f.listing.dir("c")])
        f.listing.folder("/Home/docs/b/c", [f.listing.file("deep", 1_000)])
        f.press("disk.scan")
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        f.ticks.last?()
        f.controller.view.frame = NSRect(x: 0, y: 0, width: 700, height: 560)
        f.controller.view.layoutSubtreeIfNeeded()
        f.select("docs")
        f.select("b", in: "disk.column.1")
        f.select("c", in: "disk.column.2")
        f.controller.view.layoutSubtreeIfNeeded()
        guard let scroll = f.find("disk.columns", as: NSScrollView.self),
              let last = f.find("disk.column.3", as: NSTableView.self)?.enclosingScrollView else { return XCTFail("Missing columns") }
        let shown = scroll.documentVisibleRect, column = last.convert(last.bounds, to: scroll.documentView)
        XCTAssertTrue(shown.contains(column), "The newest column is scrolled into view: \(shown) vs \(column)")
    }

    func testASymlinkIsNeverOpenedOrPreviewed() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("link")
        f.press("disk.open")
        f.press("disk.quicklook")
        XCTAssertEqual(f.calls, [])
        XCTAssertEqual(f.message, "This is a symlink. Show it in Finder to see where it points.")
        f.press("disk.reveal")
        XCTAssertEqual(f.calls, ["reveal /Home/link"])
    }

    func testQuickLookControlsThePanelOnlyWhileAsked() throws {
        let view = DiskView()
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        XCTAssertFalse(view.acceptsPreviewPanelControl(panel), "Nothing to preview yet")
        view.preview(path: "/Home/notes", show: false)
        XCTAssertTrue(view.acceptsPreviewPanelControl(panel))
        view.beginPreviewPanelControl(panel)
        XCTAssertTrue(panel.dataSource === view)
        XCTAssertEqual((panel.dataSource as? QLPreviewPanelDataSource)?.numberOfPreviewItems(in: panel), 1)
        XCTAssertEqual(((panel.dataSource as? QLPreviewPanelDataSource)?.previewPanel(panel, previewItemAt: 0) as? URL)?.path,
                       "/Home/notes")
        view.endPreviewPanelControl(panel)
        XCTAssertNil(panel.dataSource, "Control is handed back")
    }

    func testTheRowMenuActsOnTheRowItWasOpenedOn() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("docs")
        f.select("a", in: "disk.column.1")
        guard let table = f.find("disk.column.0", as: NSTableView.self) as? DiskTable else { return XCTFail("No column") }
        let labels = (0..<table.numberOfRows).map { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() ?? "" }
        table.menuRow = labels.firstIndex { $0.hasPrefix("docs,") }
        if let menu = table.menu { table.menuNeedsUpdate(menu) }
        if let item = table.menu?.items.first(where: { $0.title == "Copy Path" }), let action = item.action, let target = item.target as? NSObject {
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(f.calls, ["copy /Home/docs"], "The folder that was right-clicked, not the file selected inside it")
    }

    func testTheRowMenuFollowsTheClickedItemWhenRowsReorder() {
        let f = Fixture(); defer { f.cleanup() }
        guard let table = f.find("disk.column.0", as: NSTableView.self) as? DiskTable, let menu = table.menu else { return XCTFail("No column") }
        let notes = table.rows.firstIndex { $0.name == "notes" }
        XCTAssertNotNil(notes)
        table.menuRow = notes
        table.menuNeedsUpdate(menu)
        // The list refreshes while the menu is open and the rows move.
        table.rows.reverse()
        table.reloadData()
        if let item = menu.items.first(where: { $0.title == "Copy Path" }), let action = item.action, let target = item.target as? NSObject {
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(f.calls, ["copy /Home/notes"], "The item that was right-clicked, wherever it moved")
        table.menuRow = 0
        table.menuNeedsUpdate(menu)
        table.rows = table.rows.filter { $0.id != table.rows[0].id }
        if let item = menu.items.first(where: { $0.title == "Copy Path" }), let action = item.action, let target = item.target as? NSObject {
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(f.calls.count, 1, "An item that left the list is not replaced by another")
    }

    func testTheItemIsCheckedAwayFromTheMainThreadAndOnlyTheLatestActionRuns() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("notes")
        f.deferred = []
        f.press("disk.open")
        XCTAssertEqual(f.calls, [], "The check runs in the background first")
        f.press("disk.reveal")
        f.drain()
        f.deferred = nil
        XCTAssertEqual(f.calls, ["reveal /Home/notes"], "A newer action replaces one still being checked")
    }

    func testTheItemIsCheckedAgainAfterTheDownloadQuestion() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("cloud.pdf")
        f.confirm = true
        f.duringQuestion = { f.listing.change("/Home/cloud.pdf", newItem: true) }
        f.press("disk.open")
        XCTAssertEqual(f.asked, ["cloud.pdf"])
        XCTAssertEqual(f.calls, [], "Something else is there now, so nothing opens")
        XCTAssertEqual(f.message, "This item changed since the scan. Rescan its folder first.")
    }

    func testActionsWorkOnTheLargestFilesSelection() {
        let f = Fixture(); defer { f.cleanup() }
        guard let mode = f.find("disk.mode", as: NSSegmentedControl.self), let action = mode.action, let target = mode.target as? NSObject else {
            return XCTFail("No mode switch")
        }
        mode.selectedSegment = 1
        _ = target.perform(action, with: mode)
        f.select("a", in: "disk.largest")
        f.press("disk.reveal")
        XCTAssertEqual(f.calls, ["reveal /Home/docs/a"])
    }
}

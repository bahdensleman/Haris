import XCTest
import AppKit
@testable import DiskScanCore
@testable import BatteryBar

/// US6 (simplified by the owner): one item to the macOS Trash. A fake mover
/// stands in for the Trash; nothing here touches real files or the real Trash.
final class DiskTrashTests: XCTestCase {
    private final class Fixture {
        let listing = DiskFakeListing()
        var moved: [String] = []
        var failMove = false
        var answer = true
        var asked: [TrashQuestion] = []
        var duringQuestion: (() -> Void)?
        var ticks: [() -> Void] = []
        var chosen: String?
        var logged: [String] = []
        var allowed = true
        var recorded: [(name: String, path: String, size: UInt64?, moved: Bool, reason: String?)] = []
        /// When set, background work and its main-thread follow-ups wait here.
        var background: [() -> Void]?
        var main: [() -> Void]?
        let timers = DiskFakeTimers()
        lazy var controller = DiskController(environment: DiskEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
            chooseFolder: { [unowned self] in chosen }, volumeUsage: { _ in nil },
            startTicker: { [unowned self] _, tick in ticks.append(tick); return {} },
            observeUnmount: { _ in {} },
            actions: DiskActions(reveal: { _ in }, copyPath: { _ in }, open: { _ in }, quickLook: { _ in },
                                 confirmDownload: { _ in false },
                                 moveToTrash: { [unowned self] path in
                                     if failMove { throw CocoaError(.fileWriteNoPermission) }
                                     moved.append(path)
                                     listing.remove(path)
                                 },
                                 confirmTrash: { [unowned self] question in
                                     asked.append(question); duringQuestion?(); return answer
                                 }),
            inBackground: { [unowned self] work in if background != nil { background!.append(work) } else { work() } },
            onMain: { [unowned self] work in if main != nil { main!.append(work) } else { work() } },
            log: { [unowned self] in logged.append($0) },
            trashAllowed: { [unowned self] in allowed },
            recordTrash: { [unowned self] in recorded.append(($0, $1, $2, $3, $4)) },
            startTimer: { [unowned self] in timers.start($0, $1) }))
        func runBackground() { while let next = background?.first { background?.removeFirst(); next() } }
        func runMain() { while let next = main?.first { main?.removeFirst(); next() } }
        func runBackgroundOnce() { if let next = background?.first { background?.removeFirst(); next() } }
        func runMainOnce() { if let next = main?.first { main?.removeFirst(); next() } }

        /// /Home: old.zip (2 MB), notes (500 KB), Library/ { cache (1 MB) }, Desktop/ { draft }
        init() {
            listing.root("/Home")
            listing.folder("/Home", [listing.file("old.zip", 2_000_000), listing.file("notes", 500_000),
                                     listing.dir("Library"), listing.dir("Desktop")])
            listing.folder("/Home/Library", [listing.file("cache", 1_000_000)])
            listing.folder("/Home/Desktop", [listing.file("draft", 1_000)])
            controller.attach()
            scan()
        }
        func scan() {
            press("disk.scan")
            XCTAssertTrue(controller.scan?.wait(timeout: 5) ?? false)
            ticks.last?()
        }
        func cleanup() { controller.shutdown() }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func find<T: NSView>(_ id: String, as type: T.Type = T.self) -> T? {
            descendants(controller.view).first { $0.accessibilityIdentifier() == id } as? T
        }
        func fire(_ control: NSControl?, file: StaticString = #filePath, line: UInt = #line) {
            guard let control, let action = control.action, let target = control.target as? NSObject else {
                return XCTFail("Missing control", file: file, line: line)
            }
            _ = target.perform(action, with: control)
        }
        func press(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            fire(find(id, as: NSButton.self), file: file, line: line)
        }
        func labels(_ id: String) -> [String] {
            guard let table = find(id, as: NSTableView.self) else { return [] }
            return (0..<table.numberOfRows).map { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() ?? "" }
        }
        func select(_ name: String, in id: String = "disk.column.0", file: StaticString = #filePath, line: UInt = #line) {
            guard let table = find(id, as: NSTableView.self), let row = labels(id).firstIndex(where: { $0.hasPrefix(name + ",") }) else {
                return XCTFail("No row \(name) in \(id)", file: file, line: line)
            }
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
        var message: String { find("disk.message", as: NSTextField.self).map { $0.isHiddenOrHasHiddenAncestor ? "" : $0.stringValue } ?? "missing" }
    }

    // MARK: - Criteria 1 and 4: one item, only after confirmation, never a permanent delete

    func testMovesOneItemAfterTheOwnerConfirms() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(f.find("disk.trash", as: NSButton.self)?.isEnabled, false, "Nothing selected")
        f.select("old.zip")
        XCTAssertEqual(f.find("disk.trash", as: NSButton.self)?.isEnabled, true)
        f.press("disk.trash")
        XCTAssertEqual(f.asked, [TrashQuestion(name: "old.zip", path: "/Home/old.zip", size: "2 MB on disk")])
        XCTAssertEqual(f.moved, ["/Home/old.zip"])
        XCTAssertEqual(f.message, "Moved “old.zip” to the Trash. To restore it, open the Trash in Finder and use Put Back.")
    }

    func testNothingMovesWhileTheSwitchIsOff() {
        let f = Fixture(); defer { f.cleanup() }
        f.allowed = false
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.asked, [], "Not even asked")
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(f.message, "Turn on “Allow Move to Trash” in Settings to move items to the Trash.")
    }

    func testTurningTheSwitchOffBeforeTheMoveStartsMovesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.background = []
        f.press("disk.trash")
        f.runBackgroundOnce()
        XCTAssertEqual(f.asked.count, 1, "setup: confirmed; the move hasn't started")
        f.allowed = false
        f.runBackground()
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(f.message, "Move to Trash was turned off in Settings; nothing was moved.")
        XCTAssertEqual(f.recorded.last?.moved, false)
    }

    func testALibrarysOwnFoldersAreRefused() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home/Library", [f.listing.file("cache", 1_000_000), f.listing.dir("Caches")])
        f.listing.folder("/Home/Library/Caches", [f.listing.file("data", 1_000)])
        f.scan()
        f.select("Library")
        f.select("Caches", in: "disk.column.1")
        f.press("disk.trash")
        XCTAssertEqual(f.message, "“Caches” is one of your Library's own folders and can't be moved to the Trash here.")
        XCTAssertEqual(f.asked, [])
        XCTAssertEqual(f.moved, [])
    }

    func testEachOutcomeGoesToTheAppsTrashLog() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.recorded.map(\.name), ["old.zip"])
        XCTAssertEqual(f.recorded.first?.path, "/Home/old.zip")
        XCTAssertEqual(f.recorded.first?.size, 2_000_000)
        XCTAssertEqual(f.recorded.first?.moved, true)
        // The folder is read again in the background after a move: wait for it
        // before choosing the next row.
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        f.ticks.last?()
        f.failMove = true
        f.select("notes")
        f.press("disk.trash")
        XCTAssertEqual(f.recorded.last?.moved, false)
        XCTAssertNotNil(f.recorded.last?.reason)
    }

    func testCancelMovesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        f.answer = false
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.asked.count, 1)
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(f.message, "")
    }

    // MARK: - Criterion 5: the folder updates

    func testTheFolderIsReadAgainAfterTheMove() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        f.ticks.last?()
        XCTAssertFalse(f.labels("disk.column.0").contains { $0.hasPrefix("old.zip,") }, "It left the folder")
        XCTAssertEqual(f.controller.scan.flatMap { $0.summary($0.root) }?.allocated, 1_501_000, "Totals drop")
    }

    // MARK: - Criterion 2: only inside the home folder, never its main folders

    func testTheHomeFoldersMainFoldersAreRefusedButWhatIsInsideIsAllowed() {
        let f = Fixture(); defer { f.cleanup() }
        for folder in ["Library", "Desktop"] {
            f.select(folder)
            f.press("disk.trash")
            XCTAssertEqual(f.message, "“\(folder)” is one of your main folders and can't be moved to the Trash here.")
        }
        XCTAssertEqual(f.asked, [], "Refused before any question")
        f.select("Library")
        f.select("cache", in: "disk.column.1")
        f.press("disk.trash")
        XCTAssertEqual(f.moved, ["/Home/Library/cache"])
    }

    func testMainFoldersAreRefusedWhateverTheirLetterCase() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home", [f.listing.file("old.zip", 2_000_000), f.listing.dir("library"), f.listing.dir("DOWNLOADS"),
                                   f.listing.dir(".trash")])
        f.scan()
        for folder in ["library", "DOWNLOADS"] {
            f.select(folder)
            f.press("disk.trash")
            XCTAssertEqual(f.message, "“\(folder)” is one of your main folders and can't be moved to the Trash here.")
        }
        XCTAssertEqual(f.asked, [])
        XCTAssertEqual(f.moved, [])
    }

    func testAnythingOutsideTheHomeFolderIsRefused() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.root("/Projects")
        f.listing.folder("/Projects", [f.listing.file("build.log", 3_000_000)])
        f.chosen = "/Projects"
        guard let popup = f.find("disk.scope", as: NSPopUpButton.self) else { return XCTFail("No scope menu") }
        popup.selectItem(withTitle: "Choose Folder…")
        f.fire(popup)
        f.scan()
        f.select("build.log")
        f.press("disk.trash")
        XCTAssertEqual(f.asked, [])
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(f.message, "Only items inside your home folder can be moved to the Trash.")
    }

    // MARK: - Criterion 3: the same item, before and after the question

    func testAnItemThatChangedIsNotMoved() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.change("/Home/old.zip", newItem: true)
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.asked, [], "Checked before asking")
        XCTAssertEqual(f.message, "This item changed since the scan. Rescan its folder first.")
    }

    func testAnItemReplacedWhileTheQuestionIsOpenIsNotMoved() {
        let f = Fixture(); defer { f.cleanup() }
        f.duringQuestion = { f.listing.change("/Home/old.zip", newItem: true) }
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.asked.count, 1)
        XCTAssertEqual(f.moved, [], "Checked again after the answer")
        XCTAssertEqual(f.message, "This item changed since the scan. Rescan its folder first.")
    }

    func testTheLastCheckAndTheMoveHappenTogether() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.background = []; f.main = []
        f.press("disk.trash")
        f.runBackground(); f.runMain()        // first check, then the question
        XCTAssertEqual(f.asked.count, 1)
        f.runBackground()                     // the last check and the move
        XCTAssertEqual(f.moved, ["/Home/old.zip"], "Moved right after the last check, not after a hop to the main thread")
        f.background = nil; f.main = nil
        f.runMain()
    }

    func testAMoveQueuedAfterTheQuestionIsDroppedByANewScanOrShutdown() {
        for stop in ["scan", "shutdown"] {
            let f = Fixture(); defer { f.cleanup() }
            f.select("old.zip")
            f.background = []; f.main = []
            f.press("disk.trash")
            f.runBackground(); f.runMain()
            XCTAssertEqual(f.asked.count, 1, stop)
            XCTAssertEqual(f.background?.count, 1, "The last check and the move are queued")
            if stop == "scan" { f.main = nil; f.press("disk.scan") } else { f.controller.shutdown() }
            f.runBackground()
            XCTAssertEqual(f.moved, [], "\(stop) after the question: the queued move does not run")
            f.background = nil; f.main = nil
        }
    }

    func testAMoveWaitingOnANewScanIsDropped() {
        let f = Fixture(); defer { f.cleanup() }
        f.duringQuestion = { f.press("disk.scan") }
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.asked.count, 1)
        XCTAssertEqual(f.moved, [], "A new scan started while asking: nothing moves")
    }

    func testAMoveWaitingOnARescanIsDropped() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.duringQuestion = {
            guard let scan = f.controller.scan else { return }
            XCTAssertTrue(scan.rescan(scan.root))
            XCTAssertTrue(scan.wait(timeout: 5))
        }
        f.press("disk.trash")
        XCTAssertEqual(f.moved, [], "The scanned item it was about is gone from the result")
    }

    func testTheQuestionDoesNotShowAPartialSizeAsComplete() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home", [f.listing.dir("project")])
        f.listing.folder("/Home/project", [f.listing.file("data", 1_000_000), f.listing.dir("locked")])
        f.listing.fail("/Home/project/locked", .denied)
        f.scan()
        f.answer = false
        f.select("project")
        f.press("disk.trash")
        XCTAssertEqual(f.asked.last?.size, "at least 1 MB on disk (part unknown)")
        f.listing.folder("/Home", [f.listing.file("whole", 2_000_000)])
        f.scan()
        f.select("whole")
        f.press("disk.trash")
        XCTAssertEqual(f.asked.last?.size, "2 MB on disk")
    }

    // MARK: - Failures and timing

    func testAFailedMoveSaysWhyAndChangesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        f.failMove = true
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.moved, [])
        XCTAssertTrue(f.message.hasPrefix("Couldn't move “old.zip” to the Trash: "), f.message)
        XCTAssertTrue(f.labels("disk.column.0").contains { $0.hasPrefix("old.zip,") })
    }

    func testNotWhileAScanIsRunning() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.hold("/Home/Library")
        // A slow home folder, as on a busy machine.
        f.listing.hold("/Home")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { f.listing.release("/Home") }
        f.press("disk.scan")
        // The home folder's two files are read; only Library is still held.
        XCTAssertTrue(waitFor { (f.controller.scan?.progress.files ?? 0) >= 2 }, "setup: the home folder was read")
        f.ticks.last?()
        f.select("old.zip")
        XCTAssertEqual(f.find("disk.trash", as: NSButton.self)?.isEnabled, false, "Only once the scan has ended")
        f.listing.release("/Home/Library")
    }

    private func waitFor(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline { if condition() { return true }; Thread.sleep(forTimeInterval: 0.002) }
        return condition()
    }

    func testTheRowMenuOffersMoveToTrash() {
        let f = Fixture(); defer { f.cleanup() }
        let titles = f.find("disk.column.0", as: NSTableView.self)?.menu?.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(titles, ["Show in Finder", "Copy Path", "Open", "Quick Look", "Move to Trash"])
    }

    // MARK: - Task 6: Quit while a move to the Trash is running (FR-004)

    func testQuitWaitsForARunningMoveAndRecordsItsOutcome() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.main = []
        f.press("disk.trash")
        f.runMainOnce()
        XCTAssertEqual(f.moved, ["/Home/old.zip"], "setup: confirmed and moving, the result not back yet")
        var ended = 0
        f.controller.whenMovesEnd { ended += 1 }
        XCTAssertEqual(ended, 0, "Quit waits while the move runs")
        f.runMain()
        XCTAssertEqual(ended, 1, "Quit goes on once the move is done")
        XCTAssertEqual(f.logged, ["Moved “old.zip” to the Trash."], "The outcome is recorded")
    }

    func testAMoveThatEndsAfterThePageStoppedIsStillRecorded() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.main = []
        f.press("disk.trash")
        f.runMainOnce()
        f.controller.shutdown()
        f.runMain()
        XCTAssertEqual(f.logged, ["Moved “old.zip” to the Trash."])
    }

    func testAFailedMoveIsRecorded() {
        let f = Fixture(); defer { f.cleanup() }
        f.failMove = true
        f.select("old.zip")
        f.press("disk.trash")
        XCTAssertEqual(f.logged.count, 1)
        XCTAssertTrue(f.logged.first?.hasPrefix("Couldn't move “old.zip” to the Trash: ") == true, f.logged.first ?? "nothing recorded")
    }

    func testQuitCallsOffAMoveThatHasNotStarted() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.background = []
        f.press("disk.trash")
        f.runBackgroundOnce()
        XCTAssertEqual(f.asked.count, 1, "setup: confirmed, the move still waiting to start")
        var ended = 0
        f.controller.whenMovesEnd { ended += 1 }
        XCTAssertEqual(ended, 1, "Nothing is running, so Quit goes on at once")
        f.runBackground()
        XCTAssertEqual(f.moved, [], "A move that hadn't started never starts after Quit")
        XCTAssertEqual(f.logged, ["Quit before “old.zip” was moved to the Trash; nothing was moved."])
    }

    // MARK: - Sales task 3: memory after the window closes

    func testAMoveToTheTrashIsNotCutShortByTheMemoryRelease() {
        let f = Fixture(); defer { f.cleanup() }
        f.select("old.zip")
        f.main = []
        f.press("disk.trash")
        f.runMainOnce()
        XCTAssertEqual(f.moved, ["/Home/old.zip"], "setup: moving, the result not back yet")
        f.controller.detach()
        f.controller.windowClosed()
        f.timers.fireAll()
        XCTAssertNotNil(f.controller.scan, "The scan stays while the move runs")
        XCTAssertEqual(f.timers.waiting, [300], "The release is tried again five minutes later")
        f.runMain()
        XCTAssertEqual(f.logged, ["Moved “old.zip” to the Trash."], "The move ends and is recorded as usual")
        // After a move its folder is read again; that rescan isn't cut short either.
        XCTAssertTrue(f.controller.scan?.wait(timeout: 5) ?? false)
        f.timers.fireAll()
        XCTAssertNil(f.controller.scan, "Once the move has ended, the scan is let go")
    }

    func testAPendingTrashCheckNeverKeepsAReleasedScanForTheMainThread() {
        let f = Fixture(); defer { f.cleanup() }
        weak var held = f.controller.scan
        f.select("old.zip")
        f.background = []
        f.main = []
        f.press("disk.trash")
        f.controller.detach()
        f.controller.windowClosed()
        f.timers.fireAll()
        XCTAssertNil(f.controller.scan, "setup: the check before the question still waits, nothing is moving, so the scan is let go")
        f.runBackground()
        XCTAssertTrue(waitFor { held == nil }, "Freed in the background; the check's waiting main-thread step doesn't hold it")
        f.runMain()
        XCTAssertEqual(f.asked.count, 0, "The check belongs to a scan that is gone, so nothing is asked")
        XCTAssertEqual(f.moved, [])
    }

    func testQuitWithNoMoveGoesOnAtOnce() {
        let f = Fixture(); defer { f.cleanup() }
        var ended = 0
        f.controller.whenMovesEnd { ended += 1 }
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(f.logged, [])
    }
}

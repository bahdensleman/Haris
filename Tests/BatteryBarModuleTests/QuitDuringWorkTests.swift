import XCTest
import AppKit
@testable import BatteryBar
@testable import BatteryBarCore
import DiskScanCore

/// Task 6 (FR-004, US8): quitting while something is running. The app and its
/// window run on fakes; no real files, Trash, network or
/// owner settings are touched.
final class QuitDuringWorkTests: XCTestCase {
    func testDiagnosticQuitUsesOneDeadlineAndRequestsEveryParticipant() {
        for stalled in [-1,0,1,2,3] {
            let disk=DiskSpeedControllerTests.Fixture(), network=NetworkSpeedControllerTests.Fixture(), history=ConnectionHistoryControllerTests.Fixture(), report=HealthReportControllerTests.Fixture()
            disk.begin();_=network.owner.start();history.preference=true;history.owner.start();history.callbacks.last?(.available)
            report.owner.open();report.owner.save(choose:report.choose);report.choice?(report.url)
            let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
            let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],healthReport:report.owner,connectionHistory:history.owner,networkSpeed:network.owner,diskSpeed:disk.controller)
            var replies:[Bool]=[], timers:[(TimeInterval,()->Void)]=[];app.replyToTermination={replies.append($0)};app.afterDelay={timers.append(($0,$1))};app.quitClock={0};app.log={_ in}
            XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateLater)
            XCTAssertEqual(timers.count,1);XCTAssertEqual(timers.first?.0,10)
            XCTAssertTrue(disk.cancellation?.isCancelled == true);XCTAssertTrue(network.cancel?.isCancelled == true);XCTAssertFalse(history.owner.recording)
            XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateLater);XCTAssertEqual(timers.count,1)
            if stalled != 0 { report.finish() }
            if stalled != 1 { disk.done?(.init(result:nil,failure:.cancelled,cleanupSucceeded:true)) }
            if stalled != 2 { network.done?(.init(result:nil,failure:.cancelled)) }
            if stalled != 3 { history.flushDone?() }
            if stalled >= 0 { XCTAssertTrue(replies.isEmpty);timers.first?.1() }
            XCTAssertEqual(replies,[true]);report.finish();disk.done?(.init(result:nil,failure:.cancelled,cleanupSucceeded:true))
            network.done?(.init(result:nil,failure:.cancelled));history.flushDone?();timers.first?.1()
            XCTAssertEqual(report.commits,0);XCTAssertEqual(report.discards,1);XCTAssertEqual(replies,[true]);runtime.shutdown()
        }
    }

    private final class Fixture {
        let port = FakePreferencesStorage(PreferencesSchema())
        let listing = DiskFakeListing()
        var moved: [String] = []
        var main: [() -> Void]?
        var ticks: [() -> Void] = []
        var diskLog: [String] = []
        var appLog: [String] = []
        var replies: [Bool] = []
        var delayed: [(seconds: TimeInterval, work: () -> Void)] = []
        var now: Double = 0
        var root: NSView?
        var window: MainWindowController!
        var app: AppDelegate!
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })

        init() throws {
            port.emptyRestoreIsNil = false
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            listing.root("/Home")
            listing.folder("/Home", [listing.file("old.zip", 2_000_000), listing.dir("Library")])
            listing.folder("/Home/Library", [listing.file("cache", 1_000_000)])
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { [unowned self] in now }, deliverOnMain: { $0() },
                diskEnvironment: { [unowned self] in
                    DiskEnvironment(
                        listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
                        chooseFolder: { nil }, volumeUsage: { _ in nil },
                        startTicker: { [unowned self] _, tick in ticks.append(tick); return {} },
                        observeUnmount: { _ in {} },
                        actions: DiskActions(reveal: { _ in }, copyPath: { _ in }, open: { _ in }, quickLook: { _ in },
                                             confirmDownload: { _ in false },
                                             moveToTrash: { [unowned self] path in moved.append(path); listing.remove(path) },
                                             confirmTrash: { _ in true }),
                        inBackground: { $0() },
                        onMain: { [unowned self] work in if main != nil { main!.append(work) } else { work() } },
                        log: { [unowned self] in diskLog.append($0) })
                })
            // The owner allowed Move to Trash in Settings (task 10).
            let trash = SafeTrash(environment: TrashEnvironment(listing: listing, homePath: { "/Home" }, appFolders: { [] },
                                                                moveToTrash: { _ in }, showTrash: {}, now: Date.init),
                                  persistence: SafeTrashTests.Storage())
            trash.open()
            try trash.setAllowed(true)
            app = AppDelegate(preferences: PreferencesStore(persistence: port), runtime: runtime, controllers: [],
                              mainWindow: window, trash: trash)
            app.replyToTermination = { [unowned self] in replies.append($0) }
            app.afterDelay = { [unowned self] in delayed.append(($0, $1)) }
            app.log = { [unowned self] in appLog.append($0) }
            try app.startMonitoring()
        }
        func runMain() { while let next = main?.first { main?.removeFirst(); next() } }
        func runMainOnce() { if let next = main?.first { main?.removeFirst(); next() } }
        func quit() { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func find<T: NSView>(_ id: String, as type: T.Type = T.self) -> T? {
            root.flatMap { descendants($0).first { $0.accessibilityIdentifier() == id } as? T }
        }
        func press(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            guard let button = find(id, as: NSButton.self), let action = button.action, let target = button.target as? NSObject else {
                return XCTFail("Missing button \(id)", file: file, line: line)
            }
            _ = target.perform(action, with: button)
        }
        /// The Disk page, scanned and drawn.
        func openDisk() {
            window.open()
            window.select(.disk)
            press("disk.scan")
        }
        func select(_ name: String) {
            guard let table = find("disk.column.0", as: NSTableView.self) else { return XCTFail("No first column") }
            let labels = (0..<table.numberOfRows).map { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() ?? "" }
            guard let row = labels.firstIndex(where: { $0.hasPrefix(name + ",") }) else { return XCTFail("No row \(name) in \(labels)") }
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
    }

    private func waitFor(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline { if condition() { return true }; Thread.sleep(forTimeInterval: 0.002) }
        return condition()
    }

    /// Opens the Disk page, scans it, and confirms a move whose result isn't back yet.
    private func startAMove(_ f: Fixture) {
        f.openDisk()
        XCTAssertTrue(waitFor { f.ticks.last?(); return f.find("disk.column.0", as: NSTableView.self)?.numberOfRows ?? 0 >= 2 },
                      "setup: the scan ended and was drawn")
        f.select("old.zip")
        f.main = []
        f.press("disk.trash")
        f.runMainOnce()
        XCTAssertEqual(f.moved, ["/Home/old.zip"], "setup: the move ran; its result isn't back yet")
    }

    // MARK: - Criterion 1: a move to the Trash

    /// Issue #270: a Quit that waits for the Trash already holds back the move-to-Applications alert.
    func testAQuitWaitingForTheTrashAlreadyHoldsBackTheMoveAlert() throws {
        let f = try Fixture(); defer { f.quit() }
        XCTAssertFalse(f.app.isQuitting)
        startAMove(f)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(f.app.isQuitting, "The alert sees the quit while Quit waits for the Trash")
        f.runMain()
        XCTAssertEqual(f.replies, [true])
        f.quit()
        XCTAssertNil(f.app.topbarCommands, "The normal cleanup still runs after the wait")
        f.delayed.first?.work()
    }

    func testQuitCallsOffTheAppsBatchAtOnceWhileADiskMoveEnds() throws {
        let f = try Fixture(); defer { f.quit() }
        var queued: [() -> Void] = [], trashed: [String] = []
        let listing = DiskFakeListing()
        listing.root("/Home")
        listing.folder("/Home", [listing.dir("Library")])
        listing.folder("/Home/Library", [listing.dir("Caches")])
        listing.folder("/Home/Library/Caches", [listing.dir("com.example")])
        listing.folder("/Home/Library/Caches/com.example", [])
        let trash = SafeTrash(environment: TrashEnvironment(listing: listing, homePath: { "/Home" }, appFolders: { [] },
                                                            moveToTrash: { trashed.append($0) }, showTrash: {}, now: Date.init,
                                                            inBackground: { queued.append($0) }, onMain: { $0() }),
                              persistence: SafeTrashTests.Storage())
        trash.open()
        try trash.setAllowed(true)
        f.window.bindTrash(trash)
        let entry = try listing.entry(at: "/Home/Library/Caches/com.example")
        trash.move([TrashCandidate(path: "/Home/Library/Caches/com.example", name: "com.example", identity: entry.identity, size: 1)]) { _ in }
        startAMove(f)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        queued.forEach { $0() }
        XCTAssertEqual(trashed, [], "Quit called the Apps batch off without waiting for the Disk move")
        f.runMain()
        XCTAssertEqual(f.replies, [true])
        f.delayed.first?.work()
    }

    func testQuitWaitsForAMoveToTheTrashThenQuits() throws {
        let f = try Fixture(); defer { f.quit() }
        startAMove(f)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateLater, "Quit waits for the move")
        XCTAssertEqual(f.replies, [])
        f.runMain()
        XCTAssertEqual(f.replies, [true], "Quit goes on once the move is done")
        XCTAssertEqual(f.diskLog, ["Moved “old.zip” to the Trash."], "Its outcome is recorded first")
        XCTAssertEqual(f.delayed.count, 1)
        XCTAssertLessThanOrEqual(f.delayed.first?.seconds ?? 99, 10, "A few seconds at most")
        f.delayed.first?.work()
        XCTAssertEqual(f.replies, [true], "Quit is answered once")
        XCTAssertEqual(f.appLog, [])
    }

    func testQuitStopsWaitingAfterTheTimeLimitAndSaysSo() throws {
        let f = try Fixture(); defer { f.quit() }
        startAMove(f)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        f.delayed.first?.work()
        XCTAssertEqual(f.replies, [true], "A move that doesn't end never blocks Quit")
        XCTAssertEqual(f.appLog, ["Quit before a move to the Trash ended; look in the Trash for the item."])
        f.runMain()
        XCTAssertEqual(f.replies, [true], "Quit is answered once")
        XCTAssertEqual(f.diskLog, ["Moved “old.zip” to the Trash."], "A late outcome is still recorded")
    }

    func testQuitWithNothingRunningQuitsAtOnce() throws {
        let f = try Fixture(); defer { f.quit() }
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateNow, "No Disk page yet")
        startAMove(f)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateLater, "A newly started move must re-evaluate the formerly idle quit")
        XCTAssertTrue(f.replies.isEmpty);f.runMain();XCTAssertEqual(f.replies,[true]);XCTAssertEqual(f.delayed.count,1)
    }

    /// What the app's real log (NSLog, which also writes to standard error) printed while `body` ran.
    private func printedToLog(_ body: () -> Void) -> String {
        let pipe = Pipe(), saved = dup(STDERR_FILENO)
        fflush(stderr)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        body()
        fflush(stderr)
        dup2(saved, STDERR_FILENO); close(saved)
        pipe.fileHandleForWriting.closeFile()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    // Codex r1: a name is written to the app's log as it is, never read as a format.
    func testTheAppsLogWritesANameWithPercentSignsAsItIs() throws {
        let f = try Fixture(); defer { f.quit() }
        let real = AppDelegate(preferences: PreferencesStore(persistence: f.port), runtime: f.runtime, controllers: [])
        let printed = printedToLog {
            DiskEnvironment.live().log("Moved “report%@%d.pdf” to the Trash.")
            real.log("Quit with “50%@%d” still moving.")
        }
        XCTAssertTrue(printed.contains("Haris: Moved “report%@%d.pdf” to the Trash."), printed)
        XCTAssertTrue(printed.contains("Haris: Quit with “50%@%d” still moving."), printed)
    }

    // MARK: - Criterion 3: a disk scan

    func testQuitDuringAScanStopsItWithoutWaiting() throws {
        let f = try Fixture()
        f.listing.hold("/Home/Library")
        defer { f.listing.release("/Home/Library") }
        f.openDisk()
        XCTAssertTrue(waitFor { f.listing.isWaiting("/Home/Library") }, "setup: a folder is being read")
        let scan = try XCTUnwrap(f.window.diskPage?.scan)
        XCTAssertEqual(scan.progress.state, .scanning)
        XCTAssertEqual(f.app.applicationShouldTerminate(NSApplication.shared), .terminateNow, "A scan doesn't hold Quit back")
        let start = Date()
        f.quit()
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "Quit doesn't wait for a folder that is still being read")
        XCTAssertEqual(scan.progress.state, .stopped, "Quit stops the scan")
    }
}

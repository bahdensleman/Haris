import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class DiskSpeedControllerTests: XCTestCase {
    func testFolderLabelsDoNotCallUsersOrSharedHome() {
        for path in ["/Users","/Users/Shared"] {
            let f=Fixture();f.controller.select(URL(fileURLWithPath:path));XCTAssertEqual(f.controller.folderSummary,"Users folder")
            XCTAssertEqual(DiskSpeedScratch.folderLabel(URL(fileURLWithPath:path)),"Users folder")
        }
        XCTAssertEqual(DiskSpeedScratch.folderLabel(URL(fileURLWithPath:"/Users/sample")),"Home folder")
    }
    func testCapacityPreflightAndRunUseIdenticalMessage() {
        let f=Fixture();f.controller.select(URL(fileURLWithPath:"/synthetic"));_ = f.controller.start();f.prepared?(.failure(.capacity))
        XCTAssertEqual(f.controller.message,DiskSpeedController.refusalMessage(.capacity))
    }

    func testDiskStartReenablesAfterEjectLeaseReleasesWithoutReattach() throws {
        let lease=DiagnosticLease(),owner=DiskSpeedController(environment:.init(prepare:{_,_ in},execute:{_,_,_,_ in},preflight:{_,done in done(.success(9))}),lease:lease)
        owner.select(URL(fileURLWithPath:"/synthetic"));let held=try XCTUnwrap(lease.acquire(.eject,device:9))
        let view=DiskSpeedView(controller:{owner},back:{});view.start();defer{view.stop()}
        let button=try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier()=="diskSpeed.start"})
        XCTAssertFalse(button.isEnabled);lease.release(held);XCTAssertTrue(button.isEnabled)
    }

    func testBusyAfterSuccessfulPreflightDisablesStartAndExplainsReason() throws {
        let lease=DiagnosticLease()
        let owner=DiskSpeedController(environment:.init(prepare:{_,_ in XCTFail("Busy")},execute:{_,_,_,_ in},preflight:{_,done in done(.success(9))}),lease:lease)
        owner.select(URL(fileURLWithPath:"/synthetic"));let held=try XCTUnwrap(lease.acquire(.eject,device:9));defer{lease.release(held)}
        XCTAssertFalse(owner.canStart);XCTAssertTrue(owner.startReason?.contains("ejected") == true)
        let view=DiskSpeedView(controller:{owner},back:{});view.start();defer{view.stop()}
        XCTAssertTrue(all(view).compactMap{($0 as? NSTextField)?.stringValue}.joined().contains("ejected"))
    }

    func testCleanupWarningCarriesExactVolumeFolderAndScratchNames() {
        let f=Fixture();var io=f.target.io
        io.cleanupLocation="Volume “Sample Disk”, folder “Benchmarks”, “Haris Speed Test-12345678” → “Haris Speed Test.tmp”"
        f.target = .init(device:9,io:io);f.begin();f.done?(.init(result:nil,failure:.io,cleanupSucceeded:false))
        XCTAssertTrue(f.controller.message.contains("Sample Disk"));XCTAssertTrue(f.controller.message.contains("Benchmarks"))
        XCTAssertTrue(f.controller.message.contains("Haris Speed Test-12345678"));XCTAssertTrue(f.controller.message.contains("Haris Speed Test.tmp"))
        XCTAssertFalse(f.controller.message.contains("/"))
    }

    func testFailedPreflightDisablesStartWithReason() {
        for (failure,text) in [(DiskSpeedFailure.capacity,"Not enough free space: 512 MiB plus 5 GiB kept free is required."),(.readOnly,"The selected volume is read-only."),(.notLocal,"Choose a local volume."),(.busy,"This disk is being ejected or another speed test is running.")] {
            let owner = DiskSpeedController(environment:.init(prepare:{_,_ in XCTFail("Refused")},execute:{_,_,_,_ in},preflight:{_,done in done(.failure(failure))}),lease:DiagnosticLease())
            owner.select(URL(fileURLWithPath:"/synthetic")); XCTAssertFalse(owner.canStart); XCTAssertFalse(owner.start()); XCTAssertEqual(owner.message,text); XCTAssertEqual(owner.startReason,text)
        }
    }

    func testPreparedTargetCleanupUsesInjectedWorker() {
        var prepared: ((Result<DiskSpeedTarget,DiskSpeedFailure>)->Void)?, queued: (() -> Void)?, closed = false, worker = false
        let io = DiskSpeedIO(validate:{.max},create:{},write:{$0},flush:{},rewind:{},read:{$0},closeAndRemove:{XCTAssertTrue(worker);closed = true;return true})
        let owner = DiskSpeedController(environment:.init(prepare:{_,cb in prepared = cb},execute:{_,_,_,_ in XCTFail("Cancelled")},cleanup:{io,done in queued = { worker = true;done(io.closeAndRemove());worker = false }}),lease:DiagnosticLease())
        owner.select(URL(fileURLWithPath:"/synthetic")); _ = owner.start(); owner.cancel(); prepared?(.success(.init(device:9,io:io)))
        XCTAssertFalse(closed); XCTAssertTrue(owner.busy); queued?(); XCTAssertTrue(closed); XCTAssertFalse(owner.busy)
    }

    func testCancellationDoesNotClaimCleanupBeforeWorkerAcknowledges() {
        let f = Fixture(); f.begin(); var finished = false
        f.controller.cancel(); f.controller.whenIdle { finished = true }
        XCTAssertTrue(f.cancellation?.isCancelled == true); XCTAssertFalse(finished)
        f.done?(.init(result:nil,failure:.cancelled,cleanupSucceeded:true)); XCTAssertTrue(finished)
    }

    func testPreparationRefusalsRemainDistinctAndResultIncludesSize() {
        for (failure, phrase) in [(DiskSpeedFailure.capacity,"5 GiB"),(.readOnly,"read-only"),(.busy,"running"),(.notLocal,"local")] {
            let f = Fixture(); f.controller.select(URL(fileURLWithPath:"/synthetic")); _ = f.controller.start(); f.prepared?(.failure(failure))
            XCTAssertTrue(f.controller.message.contains(phrase), f.controller.message)
        }
        let f = Fixture(), view = DiskSpeedView(controller: { f.controller }, back: {})
        view.start(); f.begin(); f.done?(.init(result:.init(capturedAt:Date(timeIntervalSince1970:1),bytes:64 * 1024 * 1024,writeMBps:1,readMBps:2),failure:nil,cleanupSucceeded:true))
        XCTAssertTrue(all(view).compactMap { ($0 as? NSTextField)?.stringValue }.joined().contains("64 MiB")); view.stop()
    }

    func testCleanupFailureNamesVisibleScratchAndSafeFolder() {
        let f = Fixture(); f.begin(); f.done?(.init(result:nil, failure:.io, cleanupSucceeded:false))
        XCTAssertTrue(f.controller.message.contains("Haris Speed Test")); XCTAssertTrue(f.controller.message.contains("synthetic"))
        XCTAssertFalse(f.controller.message.contains("/"))
        XCTAssertFalse(DiskSpeedScratch.scratchName.hasPrefix("."))
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    func testQuitWaiterOnlyCompletesAfterWorkerCloses() {
        let f = Fixture(); f.begin(); var replies = 0
        f.controller.cancel(); f.controller.whenIdle { replies += 1 }
        XCTAssertEqual(replies, 0)
        f.done?(.init(result: nil, failure: .cancelled, cleanupSucceeded: true))
        XCTAssertEqual(replies, 1)
    }
    func testAppQuitWaitsForDiskWorkerAndRepliesOnce() {
        let f = Fixture(); f.begin()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], diskSpeed: f.controller)
        var replies: [Bool] = []; app.replyToTermination = { replies.append($0) }
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(replies.isEmpty); XCTAssertTrue(f.cancellation?.isCancelled == true)
        f.done?(.init(result: nil, failure: .cancelled, cleanupSucceeded: true))
        XCTAssertEqual(replies, [true]); runtime.shutdown()
    }
    func testApprovedViewHasCostAndControlsAndNoAutomaticWork() throws {
        let f = Fixture(), view = DiskSpeedView(controller: { f.controller }, back: {})
        view.start(); defer { view.stop() }; view.layoutSubtreeIfNeeded()
        let words = all(view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ")
        XCTAssertTrue(words.contains("512 MiB")); XCTAssertTrue(words.contains("5 GiB"))
        let start = try XCTUnwrap(all(view).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "diskSpeed.start" })
        XCTAssertFalse(start.isEnabled); XCTAssertNotNil(view.firstControl); XCTAssertEqual(f.preparations, 0)
        f.controller.select(URL(fileURLWithPath: "/synthetic")); XCTAssertTrue(start.isEnabled)
    }
    func testNativeViewRendersBothAppearances() throws {
        let f = Fixture(), view = DiskSpeedView(controller: { f.controller }, back: {})
        view.start(); defer { view.stop() }
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            view.appearance = NSAppearance(named: appearance); view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(ovBitmap(of: view))
            let color = try XCTUnwrap(bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
            if suffix == "light" { XCTAssertGreaterThan(color.brightnessComponent, 0.8) }
            else { XCTAssertLessThan(color.brightnessComponent, 0.3) }
            if let path = ProcessInfo.processInfo.environment["HARIS_D3_RENDER_DIR"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("disk-speed-native-\(suffix).png"))
            }
        }
    }
    final class Fixture {
        let lease = DiagnosticLease()
        var preparations = 0, executions = 0, closes = 0
        var prepared: ((Result<DiskSpeedTarget, DiskSpeedFailure>) -> Void)?
        var progress: ((DiskSpeedStage) -> Void)?
        var done: ((DiskSpeedOutcome) -> Void)?
        var cancellation: DiskSpeedCancellation?
        lazy var target = DiskSpeedTarget(device: 9, io: .init(validate: { .max }, create: {}, write: { $0 }, flush: {}, rewind: {}, read: { $0 }, closeAndRemove: { [unowned self] in closes += 1; return true }))
        lazy var controller = DiskSpeedController(environment: .init(prepare: { [unowned self] _, callback in
            preparations += 1; prepared = callback
        }, execute: { [unowned self] _, cancel, stage, callback in
            executions += 1; cancellation = cancel; progress = stage; done = callback
        }), lease: lease)
        func begin() { controller.select(URL(fileURLWithPath: "/synthetic")); XCTAssertTrue(controller.start()); prepared?(.success(target)) }
    }
    func testNoEffectOnConstructionOrSelection() {
        let f = Fixture(); f.controller.select(URL(fileURLWithPath: "/synthetic"))
        XCTAssertEqual(f.preparations, 0)
        XCTAssertTrue(f.controller.start()); XCTAssertEqual(f.preparations, 1)
    }
    func testCancelRetainsLeaseUntilWorkerCompletionAndIgnoresLateCallbacks() throws {
        let f = Fixture(); f.begin(); XCTAssertEqual(f.executions, 1)
        let old = try XCTUnwrap(f.done); f.controller.cancel()
        XCTAssertEqual(f.controller.stage, .stopping); XCTAssertTrue(f.cancellation?.isCancelled == true)
        XCTAssertNil(f.lease.acquire(.eject, device: 9)); XCTAssertFalse(f.controller.start())
        old(.init(result: nil, failure: .cancelled, cleanupSucceeded: true))
        XCTAssertFalse(f.controller.busy); XCTAssertEqual(f.controller.stage, .cancelled)
        f.begin(); old(.init(result: nil, failure: .io, cleanupSucceeded: true))
        XCTAssertTrue(f.controller.busy); XCTAssertNil(f.lease.acquire(.eject, device: 9))
    }
    func testPendingEjectBlocksBenchmarkAndClosesPreparedHandle() throws {
        let f = Fixture(); let token = try XCTUnwrap(f.lease.acquire(.eject, device: 9))
        f.begin(); XCTAssertEqual(f.executions, 0); XCTAssertEqual(f.closes, 1)
        XCTAssertFalse(f.controller.busy); f.lease.release(token)
        f.begin(); XCTAssertEqual(f.executions, 1)
    }
    func testCleanupWarningDoesNotBecomeLatestSuccessfulResult() {
        let f = Fixture(); f.begin()
        f.done?(.init(result: .init(capturedAt: Date(timeIntervalSince1970: 1), bytes: 20, writeMBps: 1, readMBps: 2), failure: nil, cleanupSucceeded: false))
        XCTAssertNil(f.controller.latest); XCTAssertEqual(f.controller.stage, .failed)
        XCTAssertTrue(f.controller.message.lowercased().contains("cleanup"))
    }
}

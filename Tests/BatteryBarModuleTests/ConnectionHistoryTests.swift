import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class ConnectionHistoryControllerTests: XCTestCase {
    func testTrimRewriteWarningKeepsLoadedHistoryVisible() {
        var history=ConnectionHistory();history.observe(.available,wall:Date(timeIntervalSince1970:100),monotonic:0)
        let owner=ConnectionHistoryController(environment:.init(load:{$0(history)},save:{_,done in done(true)},clear:{$0(ConnectionHistory())},flush:{$0()},recordingEnabled:{false},setRecording:{_ in},observe:{_ in {}},now:{Date(timeIntervalSince1970:100)},monotonic:{0},loadWriteFailed:{true}))
        owner.start();XCTAssertTrue(owner.available);XCTAssertEqual(owner.history.records.count,1)
        XCTAssertTrue(owner.message.contains("trimmed copy could not be saved"))
    }

    func testTimelineDescribesStateDurationAndCleanReason() {
        var h=ConnectionHistory();let t=Date(timeIntervalSince1970:100)
        h.observe(.available,wall:t,monotonic:0);h.observe(.unavailable,wall:t.addingTimeInterval(1),monotonic:1);h.end(.sleep,wall:t.addingTimeInterval(6),monotonic:6)
        let text=h.records.map(ConnectionHistoryView.describe).joined(separator:" ")
        XCTAssertTrue(text.contains("Local connection lost"));XCTAssertTrue(text.contains("5 observed seconds"));XCTAssertTrue(text.contains("Mac asleep"));XCTAssertTrue(text.contains("Not observed"));XCTAssertFalse(text.contains("unexpectedly"))
    }

    final class Fixture {
        var preference = false, starts = 0, stops = 0, preferenceWrites = 0, saves = 0, failSave = false
        var stored: ConnectionHistory? = ConnectionHistory(), callbacks: [(ConnectionPathState) -> Void] = []
        var clearDone: ((ConnectionHistory?) -> Void)?, flushDone: (() -> Void)?
        var time = 0.0, wallOffset = 0.0
        lazy var owner = ConnectionHistoryController(environment: .init(load: { [unowned self] in $0(stored) },
            save: { [unowned self] value, done in saves += 1; if !failSave { stored = value }; done(!failSave) },
            clear: { [unowned self] in clearDone = $0 }, flush: { [unowned self] in flushDone = $0 },
            recordingEnabled: { [unowned self] in preference }, setRecording: { [unowned self] in preference = $0; preferenceWrites += 1 },
            observe: { [unowned self] callback in starts += 1; callbacks.append(callback); return { [unowned self] in stops += 1 } },
            now: { [unowned self] in Date(timeIntervalSince1970: 100 + time + wallOffset) }, monotonic: { [unowned self] in time }))
    }
    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    func testClearWhileEnabledRejectsOldGenerationAfterNewObserverStarts() throws {
        let f = Fixture(); f.preference = true; f.owner.start(); let old = try XCTUnwrap(f.callbacks.last)
        old(.available); f.owner.clear(); f.clearDone?(ConnectionHistory())
        XCTAssertTrue(f.owner.recording); XCTAssertEqual(f.starts, 2)
        old(.unavailable); XCTAssertTrue(f.owner.history.records.isEmpty)
        f.callbacks.last?(.unavailable); XCTAssertEqual(f.owner.interruptionCount, 0)
    }
    func testExpiredHistoryPrunesOnWakeWhileNotRecording() {
        let f = Fixture(); var h = ConnectionHistory()
        h.observe(.available, wall: Date(timeIntervalSince1970: 100), monotonic: 0); f.stored = h
        f.owner.start(); f.time = 31 * 86400; f.owner.wake()
        XCTAssertTrue(f.owner.history.records.isEmpty); XCTAssertEqual(f.starts, 0)
        XCTAssertTrue(f.stored?.records.isEmpty == true)
    }
    /// Real adapter over in-memory storage, captured observer callbacks and a mutable
    /// clock, all in one controller (no relaunch hides what the first save writes).
    final class DiskFixture {
        static let t = Date(timeIntervalSince1970: 100)
        var disk: Data?, writes = 0, wall = DiskFixture.t, uptime = 0.0, callbacks: [(ConnectionPathState) -> Void] = []
        /// The saved Record switch; on unless a test turns it off before `start()`.
        var recordingEnabled = true
        let ids: [UUID]
        /// `rows` cleanly closed records one second apart from `t`: observations, then a stop marker.
        init(rows: Int = 2) throws {
            var h = ConnectionHistory()
            for i in 0..<(rows - 1) { h.observe(i % 2 == 0 ? .available : .unavailable, wall: Self.t.addingTimeInterval(Double(i)), monotonic: Double(i)) }
            h.end(.stopped, wall: Self.t.addingTimeInterval(Double(rows - 1)), monotonic: Double(rows - 1))
            ids = h.records.map(\.id); XCTAssertEqual(ids.count, rows); XCTAssertFalse(h.records.contains { $0.endReason == nil }); disk = try h.encoded()
        }
        lazy var adapter = ConnectionHistoryAdapter(storage: .init(read: { [unowned self] _ in disk }, replace: { [unowned self] in disk = $0; writes += 1 }))
        lazy var owner = ConnectionHistoryController(environment: .init(load: { [unowned self] in $0(try? adapter.load(now: wall)) },
            save: { [unowned self] value, done in done((try? adapter.save(value)) != nil) }, clear: { [unowned self] in $0(try? adapter.clear()) }, flush: { $0() },
            recordingEnabled: { [unowned self] in recordingEnabled }, setRecording: { _ in }, observe: { [unowned self] in callbacks.append($0); return {} },
            now: { [unowned self] in wall }, monotonic: { [unowned self] in uptime }, loadWriteFailed: { [unowned self] in adapter.lastWriteFailed }))
        /// Stored ids, decoded at the original time so decoding itself never hides a row.
        func stored() throws -> [UUID] { try ConnectionHistory.decode(XCTUnwrap(disk), now: Self.t).records.map(\.id) }
        func memory() -> [UUID] { owner.history.records.map(\.id) }
    }
    func testCleanlyClosedHistoryLoadedWithWrongClockStaysOnDiskAndReturnsAfterCorrection() throws {
        let f = try DiskFixture(); f.wall = DiskFixture.t.addingTimeInterval(40 * 86400); f.uptime = 1000
        f.owner.start(); XCTAssertTrue(f.owner.recording); XCTAssertTrue(f.owner.visibleRecords.isEmpty)
        try XCTUnwrap(f.callbacks.last)(.available)
        let added = try XCTUnwrap(f.owner.history.records.last?.id); XCTAssertFalse(f.ids.contains(added))
        XCTAssertEqual(f.memory(), f.ids + [added], "first observation keeps every loaded row in memory")
        XCTAssertEqual(try f.stored(), f.ids + [added], "first save writes the loaded rows plus the new one")
        XCTAssertEqual(f.owner.visibleRecords.map(\.id), [added])
        f.wall = DiskFixture.t.addingTimeInterval(86400); f.uptime = 1005
        try XCTUnwrap(f.callbacks.last)(.unavailable)
        XCTAssertEqual(f.owner.visibleRecords.map(\.id), f.ids, "original rows visible again after the correction")
        XCTAssertEqual(try f.stored(), f.ids + [added]); XCTAssertEqual(f.memory(), f.ids + [added])
        // The observation-triggered close is saved at once and survives a relaunch with no further event.
        var reloaded = try ConnectionHistory.decode(XCTUnwrap(f.disk), now: DiskFixture.t.addingTimeInterval(86400)); reloaded.recoverInterrupted()
        XCTAssertEqual(reloaded.records.first { $0.id == added }?.endReason, .clockChanged, "stored close keeps its clock-change reason")
        // Recording resumes from a fresh baseline at the corrected time; no days-long quarantine.
        XCTAssertTrue(f.owner.recording)
        f.wall = DiskFixture.t.addingTimeInterval(86460); f.uptime = 1065
        try XCTUnwrap(f.callbacks.last)(.unavailable)
        f.wall = DiskFixture.t.addingTimeInterval(86520); f.uptime = 1125
        try XCTUnwrap(f.callbacks.last)(.available)
        let fresh = Array(f.memory().suffix(2)); XCTAssertEqual(f.memory(), f.ids + [added] + fresh, "corrected-time events reach memory")
        XCTAssertEqual(try f.stored(), f.ids + [added] + fresh, "and storage")
        XCTAssertEqual(f.owner.visibleRecords.map(\.id), f.ids + fresh)
        XCTAssertEqual(f.owner.history.records.first { $0.id == added }?.endReason, .clockChanged)
    }
    func testClockCorrectedBeforeFirstObservationKeepsLoadedRowsInTheFirstSave() throws {
        let f = try DiskFixture(); f.wall = DiskFixture.t.addingTimeInterval(40 * 86400); f.uptime = 1000
        f.owner.start(); XCTAssertTrue(f.owner.recording)
        f.wall = DiskFixture.t.addingTimeInterval(86400); f.uptime = 1005
        // The launch tick is the baseline, so the corrected time is a detected jump: not stamped, nothing saved.
        try XCTUnwrap(f.callbacks.last)(.available)
        XCTAssertEqual(f.memory(), f.ids); XCTAssertEqual(f.writes, 0)
        f.wall = DiskFixture.t.addingTimeInterval(86460); f.uptime = 1065
        try XCTUnwrap(f.callbacks.last)(.available)
        let added = try XCTUnwrap(f.owner.history.records.last?.id); XCTAssertFalse(f.ids.contains(added))
        XCTAssertEqual(f.owner.visibleRecords.map(\.id), f.ids + [added])
        XCTAssertEqual(try f.stored(), f.ids + [added]); XCTAssertEqual(f.writes, 1)
    }
    func testGenuineDowntimeExpiresOldRowsAfterTenTrustedMinutes() throws {
        let f = try DiskFixture(); f.wall = DiskFixture.t.addingTimeInterval(40 * 86400); f.uptime = 1000
        f.owner.start(); try XCTUnwrap(f.callbacks.last)(.available)
        let first = try XCTUnwrap(f.owner.history.records.last?.id)
        f.wall = f.wall.addingTimeInterval(5); f.uptime = 1005
        try XCTUnwrap(f.callbacks.last)(.unavailable)
        let second = try XCTUnwrap(f.owner.history.records.last?.id)
        XCTAssertEqual(f.memory(), f.ids + [first, second], "inside the trust window nothing is deleted")
        XCTAssertEqual(try f.stored(), f.ids + [first, second])
        f.wall = f.wall.addingTimeInterval(600); f.uptime = 1605
        try XCTUnwrap(f.callbacks.last)(.available)
        let third = try XCTUnwrap(f.owner.history.records.last?.id)
        XCTAssertEqual(f.memory(), [first, second, third]); XCTAssertEqual(try f.stored(), [first, second, third])
        XCTAssertEqual(f.owner.visibleRecords.map(\.id), [first, second, third])
    }
    func testFirstSaveAfterLoadingAFullHistoryStaysWithinTheCap() throws {
        let f = try DiskFixture(rows: 1000); f.wall = DiskFixture.t.addingTimeInterval(2000); f.uptime = 5000
        f.owner.start(); try XCTUnwrap(f.callbacks.last)(.available)
        let added = try XCTUnwrap(f.owner.history.records.last?.id); XCTAssertFalse(f.ids.contains(added))
        let stored = try f.stored()
        XCTAssertEqual(stored.count, 1000, "the first post-load save keeps the 1,000-record bound")
        XCTAssertEqual(stored, Array(f.ids.dropFirst()) + [added]); XCTAssertEqual(f.memory(), stored)
    }
    /// Recording off: lifecycle ticks alone build clock trust, and once trusted the expired
    /// rows loaded from storage are deleted from storage too, without ever observing.
    func testExpiredHistoryLoadedFromDiskLeavesStorageAfterATrustedRunWhileNotRecording() throws {
        let f = try DiskFixture(); f.recordingEnabled = false; f.wall = DiskFixture.t.addingTimeInterval(40 * 86400); f.uptime = 1000
        f.owner.start(); XCTAssertFalse(f.owner.enabled); XCTAssertFalse(f.owner.recording); XCTAssertTrue(f.callbacks.isEmpty)
        XCTAssertTrue(f.owner.visibleRecords.isEmpty, "rows older than 30 days are hidden at once")
        XCTAssertEqual(f.memory(), f.ids); XCTAssertEqual(try f.stored(), f.ids); XCTAssertEqual(f.writes, 0)
        f.wall = f.wall.addingTimeInterval(599); f.uptime = 1599; f.owner.sleep()
        XCTAssertEqual(f.memory(), f.ids, "599 consistent seconds are not trusted yet")
        XCTAssertEqual(try f.stored(), f.ids, "so nothing leaves storage"); XCTAssertEqual(f.writes, 0)
        f.wall = f.wall.addingTimeInterval(1); f.uptime = 1600; f.owner.wake()
        XCTAssertTrue(f.memory().isEmpty, "600 trusted seconds expire the rows in memory")
        XCTAssertEqual(try f.stored(), [], "and in storage, while recording is off"); XCTAssertEqual(f.writes, 1)
        XCTAssertFalse(f.owner.recording); XCTAssertTrue(f.callbacks.isEmpty, "no observer is ever created")
    }
    func testLifecycleTickAcrossAWallJumpClosesTheOpenRowSavesItAndKeepsHistory() throws {
        for disable in [false,true] {
            let f=Fixture();f.preference=true;f.owner.start();f.callbacks.last?(.available)
            let id=try XCTUnwrap(f.owner.history.records.first?.id)
            f.wallOffset=40*86400
            if disable { f.owner.setEnabled(false) } else { f.owner.sleep() }
            XCTAssertFalse(f.owner.recording)
            XCTAssertTrue(f.owner.history.records.contains{$0.id == id},"in memory, disable=\(disable)")
            XCTAssertTrue(f.stored?.records.contains{$0.id == id} == true,"on disk, disable=\(disable)")
            XCTAssertEqual(f.stored?.records.first{$0.id == id}?.endReason,.clockChanged,"the tick's close is saved, disable=\(disable)")
            f.wallOffset=0;f.time=10
            if disable { f.owner.setEnabled(true) } else { f.owner.wake() }
            XCTAssertTrue(f.owner.recording);f.callbacks.last?(.unavailable)
            XCTAssertTrue(f.stored?.records.contains{$0.id == id} == true,"after correction, disable=\(disable)")
            XCTAssertEqual(f.stored?.records.last?.state,.unavailable)
        }
    }
    func testAppQuitWaitsForHistoryFlush() {
        let f = Fixture(); f.preference = true; f.owner.start(); f.callbacks.last?(.available)
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())), runtime: runtime,
                              controllers: [], connectionHistory: f.owner)
        var replies: [Bool] = []; app.replyToTermination = { replies.append($0) }
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(replies.isEmpty); f.flushDone?(); XCTAssertEqual(replies, [true]); runtime.shutdown()
    }
    func testDefaultOffHasNoMonitorOrPreferenceWriteAndPageDetachKeepsOptInMonitor() {
        let f=Fixture();f.owner.start();XCTAssertFalse(f.owner.enabled);XCTAssertEqual(f.starts,0);XCTAssertEqual(f.preferenceWrites,0)
        f.owner.setEnabled(true);XCTAssertEqual(f.starts,1)
        let view=ConnectionHistoryView(controller:{ f.owner },back:{});view.start();view.stop()
        XCTAssertEqual(f.stops,0);XCTAssertTrue(f.owner.recording)
    }
    func testSleepAndOffInvalidateCallbacksWithoutErasingHistory() throws {
        let f=Fixture();f.preference=true;f.owner.start();let old=try XCTUnwrap(f.callbacks.last)
        old(.available);f.time=2;old(.unavailable);f.time=5;f.owner.sleep()
        XCTAssertFalse(f.owner.recording);let count=f.owner.history.records.count
        old(.available);XCTAssertEqual(f.owner.history.records.count,count)
        f.time=100;f.owner.wake();XCTAssertEqual(f.starts,2)
        f.callbacks.last?(.unavailable);XCTAssertEqual(f.owner.interruptionCount,1)
        f.owner.setEnabled(false);XCTAssertFalse(f.owner.recording);XCTAssertFalse(f.preference);XCTAssertFalse(f.owner.history.records.isEmpty)
    }
    func testClearWhileOffResetsGenerationAndNeverStartsMonitor() throws {
        let f=Fixture();f.preference=true;f.owner.start();let old=try XCTUnwrap(f.callbacks.last);old(.unavailable)
        f.owner.setEnabled(false);f.owner.clear();old(.available)
        f.clearDone?(ConnectionHistory());XCTAssertTrue(f.owner.history.records.isEmpty);XCTAssertFalse(f.owner.recording)
        old(.unavailable);XCTAssertTrue(f.owner.history.records.isEmpty)
    }
    func testUnavailableStoreAndFailedSaveStopObservation() {
        let f=Fixture();f.stored=nil;f.preference=true;f.owner.start()
        XCTAssertFalse(f.owner.available);XCTAssertEqual(f.starts,0)
        let g=Fixture();g.preference=true;g.owner.start();g.failSave=true;g.callbacks.last?(.available)
        XCTAssertFalse(g.owner.recording);XCTAssertFalse(g.owner.available)
    }
    func testShutdownWaitsForStorageFlush() {
        let f=Fixture();f.preference=true;f.owner.start();f.callbacks.last?(.available)
        var done=false;f.owner.shutdown { done=true };XCTAssertFalse(done);XCTAssertFalse(f.owner.recording)
        f.flushDone?();XCTAssertTrue(done)
    }
    func testViewExplainsLocalOnlyAndRendersAppearances() throws {
        let f=Fixture();f.owner.start();let view=ConnectionHistoryView(controller:{f.owner},back:{});view.start();defer{view.stop()}
        let words=all(view).compactMap{($0 as? NSTextField)?.stringValue}.joined(separator:" ")
        XCTAssertTrue(words.contains("does not check"));XCTAssertTrue(words.contains("Not observed"));XCTAssertNotNil(view.firstControl)
        view.layoutSubtreeIfNeeded()
        let toggleLabel = try XCTUnwrap(all(view).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Record connection history" })
        XCTAssertGreaterThan(toggleLabel.bounds.width, 100)
        XCTAssertGreaterThan(toggleLabel.bounds.height, 10)
        for (name,suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            view.appearance=NSAppearance(named:name);view.layoutSubtreeIfNeeded()
            let bitmap=try XCTUnwrap(ovBitmap(of:view)),color=try XCTUnwrap(bitmap.colorAt(x:4,y:4)?.usingColorSpace(.sRGB))
            if suffix == "light" {XCTAssertGreaterThan(color.brightnessComponent,0.8)} else {XCTAssertLessThan(color.brightnessComponent,0.3)}
            if let path=ProcessInfo.processInfo.environment["HARIS_D5_RENDER_DIR"] {try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path).appendingPathComponent("connection-history-native-\(suffix).png"))}
        }
    }
}

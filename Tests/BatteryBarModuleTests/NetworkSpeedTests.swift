import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class NetworkSpeedControllerTests: XCTestCase {
    func testStartButtonReenablesWhenSharedLeaseReleasesWithoutReattach() throws {
        let f=Fixture();let held=try XCTUnwrap(f.lease.acquire(.diskSpeed,device:9))
        let view=NetworkSpeedView(controller:{f.owner},back:{});view.start();defer{view.stop()}
        let button=try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier()=="networkSpeed.start"})
        XCTAssertFalse(button.isEnabled);f.lease.release(held);XCTAssertTrue(button.isEnabled);XCTAssertNil(f.owner.startReason)
    }

    func testRunningStateShowsProgressUntilCompletion() {
        let f=Fixture();XCTAssertFalse(f.owner.showsProgress);_=f.owner.start();XCTAssertTrue(f.owner.showsProgress)
        f.owner.cancel();XCTAssertTrue(f.owner.showsProgress);f.done?(.init(result:nil,failure:.cancelled));XCTAssertFalse(f.owner.showsProgress)
    }

    func testStartDisabledWithReasonWhileAnotherBenchmarkOwnsLease() throws {
        let f=Fixture();let token=try XCTUnwrap(f.lease.acquire(.diskSpeed,device:9));defer{f.lease.release(token)}
        let view=NetworkSpeedView(controller:{f.owner},back:{});view.start();defer{view.stop()}
        XCTAssertFalse(try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier()=="networkSpeed.start"}).isEnabled)
        XCTAssertTrue(all(view).compactMap{($0 as? NSTextField)?.stringValue}.joined().contains("Another speed test"))
    }

    func testDisplayUnitsRoundingAndUnknownPlaceholder() {
        XCTAssertEqual(NetworkSpeedView.measurement(12.34,unit:"Mbps",locale:Locale(identifier:"en_US_POSIX")),"12.3 Mbps")
        XCTAssertEqual(NetworkSpeedView.measurement(8.76,unit:"ms",locale:Locale(identifier:"en_US_POSIX")),"8.8 ms")
        XCTAssertEqual(NetworkSpeedView.measurement(150.25,unit:"RPM",locale:Locale(identifier:"en_US_POSIX")),"150.2 RPM")
        XCTAssertEqual(NetworkSpeedView.measurement(nil,unit:"ms"),"— ms")
        XCTAssertEqual(NetworkSpeedView.measurement(.nan,unit:"RPM"),"— RPM")
    }

    final class Fixture {
        let lease = DiagnosticLease()
        var starts = 0
        var cancel: NetworkSpeedCancellation?
        var stopped: (() -> Void)?
        var done: ((NetworkSpeedOutcome) -> Void)?
        lazy var owner = NetworkSpeedController(environment: .init(execute: { [unowned self] token, stop, callback in
            starts += 1; cancel = token; stopped = stop; done = callback
        }), lease: lease)
    }
    private func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
    func testAppSleepCancelsAndQuitWaitsForReapedChild() throws {
        let f = Fixture(); XCTAssertTrue(f.owner.start())
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let center = NotificationCenter()
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], networkSpeed: f.owner, workspaceNotifications: center)
        try app.startMonitoring(); center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(f.cancel?.isCancelled == true)
        var replies: [Bool] = []; app.replyToTermination = { replies.append($0) }
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(replies.isEmpty)
        f.done?(.init(result: nil, failure: .cancelled)); XCTAssertEqual(replies, [true]); runtime.shutdown()
    }
    func testIdleViewHasNoticeNoFreeBadgeAndNoAutoTest() throws {
        let f = Fixture(), view = NetworkSpeedView(controller: { f.owner }, back: {})
        view.start(); defer { view.stop() }
        let words = all(view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ")
        XCTAssertTrue(words.contains("Apple")); XCTAssertTrue(words.contains("not capped")); XCTAssertFalse(words.contains("FREE"))
        XCTAssertTrue(words.contains("RPM")); XCTAssertEqual(f.starts, 0)
        let button = try XCTUnwrap(all(view).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "networkSpeed.start" })
        XCTAssertTrue(button.isEnabled); button.performClick(nil); XCTAssertEqual(f.starts, 1)
    }
    func testDetachWaitsForReapingAndLateCompletionDoesNotReleaseNewLease() throws {
        let f = Fixture(), view = NetworkSpeedView(controller: { f.owner }, back: {})
        view.start(); XCTAssertTrue(f.owner.start()); let old = try XCTUnwrap(f.done)
        view.stop(); XCTAssertTrue(f.cancel?.isCancelled == true); XCTAssertEqual(f.owner.stage, .stopping)
        XCTAssertNil(f.lease.acquire(.diskSpeed, device: 7)); XCTAssertFalse(f.owner.start())
        var replies = 0; f.owner.whenIdle { replies += 1 }; XCTAssertEqual(replies, 0)
        old(.init(result: nil, failure: .cancelled)); XCTAssertEqual(replies, 1)
        XCTAssertTrue(f.owner.start()); old(.init(result: nil, failure: .io))
        XCTAssertTrue(f.owner.busy); XCTAssertNil(f.lease.acquire(.networkSpeed))
    }
    func testOtherBenchmarkBlocksStartButFailurePreservesTimestampedLastResult() throws {
        let f = Fixture(); let token = try XCTUnwrap(f.lease.acquire(.diskSpeed, device: 7))
        XCTAssertFalse(f.owner.start()); XCTAssertEqual(f.starts, 0); f.lease.release(token)
        XCTAssertTrue(f.owner.start())
        let result = try XCTUnwrap(NetworkSpeedResult.parse(Data(#"{"dl_throughput":1000000,"ul_throughput":2000000}"#.utf8), exitCode: 0, capturedAt: Date(timeIntervalSince1970: 7)))
        f.done?(.init(result: result, failure: nil)); XCTAssertEqual(f.owner.latest, result)
        XCTAssertTrue(f.owner.start()); f.done?(.init(result: nil, failure: .io))
        XCTAssertEqual(f.owner.latest, result); XCTAssertEqual(f.owner.stage, .failed)
    }
    func testSyntheticViewRendersBothAppearances() throws {
        let f = Fixture(), view = NetworkSpeedView(controller: { f.owner }, back: {})
        view.start(); defer { view.stop() }
        for (name, suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            view.appearance = NSAppearance(named: name); view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(ovBitmap(of: view)), color = try XCTUnwrap(bitmap.colorAt(x: 4,y: 4)?.usingColorSpace(.sRGB))
            if suffix == "light" { XCTAssertGreaterThan(color.brightnessComponent, 0.8) } else { XCTAssertLessThan(color.brightnessComponent, 0.3) }
            if let directory = ProcessInfo.processInfo.environment["HARIS_D4_RENDER_DIR"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("network-speed-native-\(suffix).png"))
            }
        }
    }
}

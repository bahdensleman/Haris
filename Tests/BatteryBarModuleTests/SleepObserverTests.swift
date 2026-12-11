import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class SleepObserverTests: XCTestCase {
    private let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
    private let center = NotificationCenter()
    override func tearDown() { runtime.shutdown(); super.tearDown() }
    private func app(networkSpeed: NetworkSpeedController? = nil, diskSpeed: DiskSpeedController? = nil,
                     connectionHistory: ConnectionHistoryController? = nil) throws -> AppDelegate {
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())), runtime: runtime,
                              controllers: [], connectionHistory: connectionHistory, networkSpeed: networkSpeed, diskSpeed: diskSpeed,
                              workspaceNotifications: center)
        try app.startMonitoring(); return app
    }
    private func stop(_ app: AppDelegate) { (app.topbarCommands as? TopbarController)?.shutdown() }
    private func postSleep(on c: NotificationCenter? = nil) { (c ?? center).post(name: NSWorkspace.willSleepNotification, object: nil) }
    private func postWake(on c: NotificationCenter? = nil) { (c ?? center).post(name: NSWorkspace.didWakeNotification, object: nil) }

    func testSleepNotificationCancelsRunningNetworkSpeedTest() throws {
        let f = NetworkSpeedControllerTests.Fixture(); XCTAssertTrue(f.owner.start())
        let app = try app(networkSpeed: f.owner); defer { stop(app) }
        XCTAssertFalse(f.cancel?.isCancelled == true); postSleep()
        XCTAssertTrue(f.cancel?.isCancelled == true, "Sleep stops the network test")
    }
    func testSleepNotificationCancelsRunningDiskSpeedTest() throws {
        let f = DiskSpeedControllerTests.Fixture(); f.begin(); XCTAssertEqual(f.executions, 1)
        let app = try app(diskSpeed: f.controller); defer { stop(app) }
        XCTAssertFalse(f.cancellation?.isCancelled == true); postSleep()
        XCTAssertTrue(f.cancellation?.isCancelled == true, "Sleep stops the disk test")
        XCTAssertEqual(f.controller.stage, .stopping)
    }
    func testSleepNotificationPutsConnectionHistoryToSleepAndWakeResumesIt() throws {
        let f = ConnectionHistoryControllerTests.Fixture(); f.preference = true
        let app = try app(connectionHistory: f.owner); defer { stop(app) }
        XCTAssertTrue(f.owner.recording); XCTAssertEqual(f.starts, 1)
        postSleep()
        XCTAssertFalse(f.owner.recording, "Sleep stops recording"); XCTAssertEqual(f.stops, 1)
        XCTAssertEqual(f.owner.message, "Not observed while your Mac is asleep.")
        postWake()
        XCTAssertTrue(f.owner.recording, "Wake resumes recording"); XCTAssertEqual(f.starts, 2)
    }
    func testWorkspaceObserversUseTheInjectedCentreOnly() throws {
        let n = NetworkSpeedControllerTests.Fixture(); XCTAssertTrue(n.owner.start())
        let d = DiskSpeedControllerTests.Fixture(); d.begin()
        let app = try app(networkSpeed: n.owner, diskSpeed: d.controller); defer { stop(app) }
        postSleep(on: NotificationCenter()); postSleep(on: NSWorkspace.shared.notificationCenter)
        XCTAssertFalse(n.cancel?.isCancelled == true); XCTAssertFalse(d.cancellation?.isCancelled == true)
        postSleep()
        XCTAssertTrue(n.cancel?.isCancelled == true); XCTAssertTrue(d.cancellation?.isCancelled == true)
    }
    func testTerminationRemovesTheWorkspaceObservers() throws {
        let app = try app()
        // The app's own wake count is the probe: it is the one thing a wake still changes after quitting.
        func wakes() -> UInt64? { Mirror(reflecting: app).children.first { $0.label == "wakeEpoch" }?.value as? UInt64 }
        var before = try XCTUnwrap(wakes(), "setup: the app counts wakes"); postWake()
        XCTAssertGreaterThan(try XCTUnwrap(wakes()), before, "Wake reaches the app")
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        before = try XCTUnwrap(wakes()); postSleep(); postWake()
        XCTAssertEqual(wakes(), before, "No workspace notification reaches a terminated app")
    }
}

import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Controllable worker and delivery queues. All effects are in memory.
final class SmartHealthFixture {
    var time: Double = 100
    var wall = Date(timeIntervalSince1970: 2_000_000_000)
    var next = DiskHealthResult(state: .verified)
    var work: [() -> Void] = [], main: [() -> Void] = []
    var reads = 0
    let timers = BusyAppAlertsTests.Timers()
    let notifications = AlertsControllerTests.FakeNotifications()
    let storage = AlertsControllerTests.Storage()
    let sampler = BusyAppAlertsTests.Sampler()
    let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
    lazy var health = DiskHealthController(read: { [unowned self] in reads += 1; return next },
        clock: { [unowned self] in time }, now: { [unowned self] in wall },
        inBackground: { [unowned self] in work.append($0) }, onMain: { [unowned self] in main.append($0) },
        every: { [unowned self] in timers.start($0, $1) })
    lazy var alerts: AlertsController = {
        let a = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
            clock: { [unowned self] in time }, now: { [unowned self] in wall }, processes: sampler,
            every: { _, _ in XCTFail("Drive health must not start the process sampler's timer"); return {} })
        a.bindDiskHealth(health)
        return a
    }()
    init() {
        notifications.current = .authorized
        storage.data = try! JSONEncoder().encode(AlertSettings.withoutChargerGlow)
    }
    func startAlerts(enabled: Bool = true) throws {
        alerts.start(); try turn(enabled)
    }
    func turn(_ enabled: Bool) throws {
        var s = alerts.settings; s.driveHealth.enabled = enabled; try alerts.update(s)
    }
    func finish(_ state: DiskHealthState = .verified, stores: [DiskHealthStore] = [], deliver: Bool = true) {
        next = DiskHealthResult(state: state, stores: stores)
        if !work.isEmpty { work.removeFirst()() }
        if deliver { flush() }
    }
    func flush() { let pending = main; main.removeAll(); for callback in pending { callback() } }
    func read(_ state: DiskHealthState, at: Double, deliver: Bool = true) {
        time = at; health.checkNow(); finish(state, deliver: deliver)
    }
    func cleanup() { alerts.shutdown(); health.shutdown(); runtime.shutdown(); work.removeAll(); main.removeAll() }
}

final class DiskHealthTests: XCTestCase {
    func testHealthConsumersShareOneOffMainRead() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        for consumer in [DiskHealthConsumer.overview, .alert] { f.health.demand(consumer, active: true) }
        XCTAssertEqual(f.work.count, 1, "Simultaneous visible-page and alert demand queues exactly one worker")
        XCTAssertEqual(f.reads, 0, "The caller must not execute the blocking read inline")
        f.finish()
        XCTAssertEqual(f.reads, 1, "One shared read services all consumers")
        XCTAssertEqual(f.health.snapshot?.result.state, .verified, "Publish the shared result")
        XCTAssertEqual(f.health.snapshot?.capturedAt, 100, "Capture the health read's monotonic time")
        XCTAssertEqual(f.health.snapshot?.checkedAt, f.wall, "Capture the health read's wall time")
    }
    func testReaderRunsOnInjectedBackgroundExecutorAndPublishesOnMain() {
        let worker = expectation(description: "Synthetic health reader executes off main")
        let published = expectation(description: "Result delivered through main executor")
        let controller = DiskHealthController(read: {
            XCTAssertFalse(Thread.isMainThread, "Blocking drive read must run off main")
            worker.fulfill()
            return DiskHealthResult(state: .verified)
        }, clock: { 100 }, now: { Date(timeIntervalSince1970: 2_000_000_000) },
           inBackground: { work in DispatchQueue.global(qos: .utility).async(execute: DispatchWorkItem(block: work)) },
           onMain: { work in DispatchQueue.main.async { work(); published.fulfill() } }, every: { _, _ in {} })
        defer { controller.shutdown() }
        controller.demand(.overview, active: true)
        wait(for: [worker, published], timeout: 2)
        XCTAssertEqual(controller.snapshot?.result.state, .verified, "Background result becomes the visible snapshot")
    }
    func testSixHourCacheAndFirstStaleDemand() {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        f.health.demand(.overview, active: true); f.finish()
        f.health.demand(.overview, active: false)
        f.time += 21_599
        f.health.demand(.alert, active: true)
        XCTAssertEqual(f.reads, 1, "Fresh cache is reused across consumers")
        XCTAssertEqual(f.work.count, 0, "No subprocess within six hours")
        f.health.demand(.alert, active: false); f.time += 2
        f.health.demand(.overview, active: true)
        XCTAssertEqual(f.work.count, 1, "First demand past six hours refreshes")
        XCTAssertEqual(f.health.snapshot?.capturedAt, 100, "Starting refresh cannot make the cached result fresh")
        f.finish(.readError)
        XCTAssertEqual(f.health.snapshot?.result.state, .verified, "Failed refresh retains the last evidence as stale")
        XCTAssertEqual(f.health.snapshot?.capturedAt, 100, "Read error cannot advance successful check time")
    }
    func testCheckNowForcesOneReadEvenWithFreshCacheAndRapidClicks() {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        f.health.demand(.overview, active: true); f.finish()
        f.time += 1
        for _ in 0..<8 { f.health.checkNow() }
        XCTAssertEqual(f.work.count, 1, "Rapid Check now clicks share one in-flight read")
        f.finish(.failing)
        XCTAssertEqual(f.reads, 2, "Manual check bypasses a fresh cache once")
        XCTAssertEqual(f.health.snapshot?.result.state, .failing, "Manual read replaces cached health")
        XCTAssertTrue(f.work.isEmpty, "Coalesced clicks cannot queue a trailing read")
    }
    func testAlertDemandKeepsSixHourChecksWithWindowClosedAndStopsWhenDisabled() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        try f.startAlerts(); f.finish()
        XCTAssertEqual(f.reads, 1, "Enabled rule checks without any page")
        XCTAssertEqual(f.timers.started.map(\.seconds), [21_600], "One six-hour background schedule")
        f.time += 21_600; f.timers.tick(); f.finish()
        XCTAssertEqual(f.reads, 2, "Window closed: the next scheduled check still runs")
        try f.turn(false)
        XCTAssertEqual(f.timers.running, 0, "Turning the rule off removes its schedule")
        f.time += 21_600; f.timers.tick(); f.finish()
        XCTAssertEqual(f.reads, 2, "An already queued timer callback cannot restart disabled demand")
        XCTAssertEqual(f.sampler.calls, 0, "Health does not run ps")
        XCTAssertTrue(f.alerts.reading.isEmpty, "Health does not subscribe to numeric disk capacity or start scanning")
    }
    func testObsoleteReadAfterWakeOrShutdownCannotReplaceSnapshot() {
        for stop in [false, true] {
            let f = SmartHealthFixture(); defer { f.cleanup() }
            f.health.demand(.overview, active: true); f.finish()
            f.time = 101; f.health.checkNow(); f.finish(.failing, deliver: false)
            XCTAssertEqual(f.main.count, 1, "Hold a real completed worker result before main delivery")
            if stop { f.health.shutdown() } else { f.time = 102; f.health.wake() }
            f.flush()
            XCTAssertNotEqual(f.health.snapshot?.result.state, .failing, "Pre-wake/shutdown callback is obsolete")
            if !stop {
                f.health.checkNow(); f.finish(.notSupported)
                XCTAssertEqual(f.health.snapshot?.result.state, .notSupported, "New post-wake generation may publish")
            }
        }
    }
    func testNoParallelWorkerAcrossWakeAndRepeatedDemand() {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        f.health.demand(.overview, active: true)
        f.time += 1; f.health.wake(); f.health.checkNow(); f.health.demand(.alert, active: true)
        XCTAssertEqual(f.work.count, 1, "Obsoleting work does not permit a second physical read while it is still running")
        f.finish(.failing)
        XCTAssertNotEqual(f.health.snapshot?.result.state, .failing, "The obsolete worker cannot publish")
        f.health.checkNow(); f.finish(.verified)
        XCTAssertEqual(f.health.snapshot?.result.state, .verified, "A subsequent current read succeeds")
    }
}

final class DiskHealthAlertTests: XCTestCase {
    func testReaderAllVerifiedStoresWithMissingRootStatusRearmAlert() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        var replies: [String: Data] = [:]
        var commands: [[String]] = []
        let reader = DiskHealthReader { path, args, _, _ in
            XCTAssertEqual(path, "/usr/sbin/diskutil", "Reader uses only the fake diskutil port")
            commands.append(args)
            return replies[args.last ?? ""]
        }
        let health = DiskHealthController(read: reader.read,
            clock: { [unowned f] in f.time }, now: { [unowned f] in f.wall },
            inBackground: { [unowned f] in f.work.append($0) }, onMain: { [unowned f] in f.main.append($0) },
            every: { [unowned f] in f.timers.start($0, $1) })
        defer { health.shutdown() }
        f.alerts.bindDiskHealth(health)
        func read(_ storeStatus: String, at time: Double) throws {
            // The logical APFS volume has no SMARTStatus in any episode.
            let fields: [String: [String: Any]] = [
                "/": ["FilesystemType": "apfs", "APFSPhysicalStores": [
                    ["APFSPhysicalStore": "disk4s2"], ["APFSPhysicalStore": "disk7s3"]]],
                "disk4s2": ["SMARTStatus": storeStatus],
                "disk7s3": ["SMARTStatus": "Verified"]]
            replies = try fields.mapValues { try PropertyListSerialization.data(fromPropertyList: $0, format: .xml, options: 0) }
            f.time = time
            health.checkNow()
            XCTAssertEqual(f.work.count, 1, "Reader-to-alert path queues exactly one synthetic read")
            f.finish() // Runs the injected reader and then its main-queue publication.
        }
        try f.startAlerts()
        try read("Failing", at: 100)
        XCTAssertEqual(f.notifications.posts.count, 1, "Reader-confirmed first failure sends an alert")
        try read("Verified", at: 101)
        XCTAssertEqual(health.snapshot?.result.stores.map(\.state), [.verified, .verified], "Recovery includes every physical store")
        XCTAssertEqual(f.notifications.posts.count, 1, "Recovery itself sends no failure alert")
        try read("Failing", at: 1901)
        XCTAssertEqual(f.notifications.posts.count, 2, "All-Verified stores with absent root SMARTStatus re-arm a later failure after cooldown")
        let oneRead = [["info", "-plist", "/"], ["info", "-plist", "disk4s2"], ["info", "-plist", "disk7s3"]]
        XCTAssertEqual(commands, oneRead + oneRead + oneRead, "Each episode reads the root and both stores through the real parser")
    }

    func testMutedFailureInsideCooldownConsumesEpisode() throws {
        try assertFailureInsideCooldownIsConsumed(gate: "muted")
    }
    func testDeniedFailureInsideCooldownConsumesEpisode() throws {
        try assertFailureInsideCooldownIsConsumed(gate: "denied")
    }
    func testPlainCooldownFailureConsumesEpisode() throws {
        try assertFailureInsideCooldownIsConsumed(gate: "plain cooldown")
    }
    private func assertFailureInsideCooldownIsConsumed(gate: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        try f.startAlerts(); f.finish(.failing)
        XCTAssertEqual(f.notifications.posts.count, 1, "\(gate): first failure at t=100 sends", file: file, line: line)
        XCTAssertEqual(f.alerts.last(.driveHealth)?.outcome, .sent, "\(gate): the first alert starts a sent-alert cooldown", file: file, line: line)
        f.read(.verified, at: 101)
        if gate == "muted" { f.alerts.mute(for: 3600) }
        if gate == "denied" { f.notifications.current = .denied; f.alerts.refreshPermission() }
        f.read(.failing, at: 102)
        XCTAssertEqual(f.notifications.posts.count, 1, "\(gate): failure at t=102 cannot send inside cooldown", file: file, line: line)
        f.alerts.unmute()
        f.notifications.current = .authorized; f.alerts.refreshPermission()
        f.read(.failing, at: 1901)
        XCTAssertEqual(f.notifications.posts.count, 1,
            "\(gate): Failing at t=102 consumes the episode; lifting gates and passing cooldown cannot notify without fresh Verified",
            file: file, line: line)
    }

    func testOnlyFreshConfirmedFailingMayNotify() throws {
        for state in DiskHealthState.allCases {
            let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts()
            f.finish(state, stores: [.init(identifier: "disk4s2", state: state), .init(identifier: "disk7s3", state: .readError)])
            XCTAssertEqual(f.notifications.posts.count, state == .failing ? 1 : 0, "Only explicit fresh Failing may notify: \(state)")
            if state == .failing {
                XCTAssertEqual(f.notifications.posts.first?.identifier, "batterybar.alert.driveHealth")
                XCTAssertEqual(f.notifications.posts.first?.title, "Startup drive reports a failure")
                XCTAssertEqual(f.notifications.posts.first?.body, "Back up your files now. Haris read this from the drive's own S.M.A.R.T. check.")
            }
        }
    }
    func testStaleFailingLateDeliveryNeverNotifies() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts()
        f.finish(.failing, deliver: false)
        XCTAssertEqual(f.main.count, 1, "Hold a real result to prove delayed delivery")
        f.time += 21_601; f.flush()
        XCTAssertTrue(f.notifications.posts.isEmpty, "A result older than six hours cannot notify on delivery")
        f.read(.verified, at: f.time + 1); f.read(.failing, at: f.time + 1)
        XCTAssertEqual(f.notifications.posts.count, 1, "A subsequent fresh recovered episode still works")
    }
    func testRuleOffDeniedUnavailableAndMutedDoNotNotify() throws {
        for gate in ["off", "denied", "unavailable", "notDetermined", "muted"] {
            let f = SmartHealthFixture(); defer { f.cleanup() }
            if gate == "denied" { f.notifications.current = .denied }
            if gate == "unavailable" { f.notifications.current = .unavailable }
            if gate == "notDetermined" { f.notifications.current = .notDetermined; f.notifications.hold = true }
            try f.startAlerts(enabled: gate != "off")
            if gate == "muted" { f.alerts.mute(for: 3600) }
            // Overview can still read with the rule off.
            f.health.demand(.overview, active: true); f.finish(.failing)
            XCTAssertEqual(f.notifications.posts.count, 0, "Gate \(gate) must suppress drive alerts")
            XCTAssertEqual(f.reads, 1, "Gate \(gate) is exercised against actual synthetic evidence")
        }
    }
    func testMutedOrDeniedEpisodeIsConsumedUntilFreshVerified() throws {
        for muted in [true, false] {
            let f = SmartHealthFixture(); defer { f.cleanup() }
            if !muted { f.notifications.current = .denied }
            try f.startAlerts()
            if muted { f.alerts.mute(for: 3600) }
            f.finish(.failing)
            f.alerts.unmute(); f.notifications.current = .authorized; f.alerts.refreshPermission()
            f.read(.failing, at: 200)
            XCTAssertEqual(f.notifications.posts.count, 0, "Unmute/permission grant cannot replay a consumed episode")
            f.read(.verified, at: 201); f.read(.failing, at: 202)
            XCTAssertEqual(f.notifications.posts.count, 1, "Fresh all-Verified re-arms a suppressed episode")
        }
    }
    func testDedupAndUnknownStatesAreNotRecovery() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts(); f.finish(.failing)
        XCTAssertEqual(f.notifications.posts.count, 1, "First failing episode sends")
        for state in [DiskHealthState.failing, .notSupported, .notAvailable, .readError, .incomplete] {
            f.read(state, at: f.time + 2000); f.read(.failing, at: f.time + 1)
            XCTAssertEqual(f.notifications.posts.count, 1, "\(state) is not fresh all-Verified recovery, even after cooldown")
        }
        f.read(.verified, at: f.time + 1); f.read(.failing, at: f.time + 1)
        XCTAssertEqual(f.notifications.posts.count, 2, "Only confirmed recovery permits a new episode")
    }
    func testCooldownUsesMonotonicTimeNotWallClock() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts(); f.finish(.failing)
        XCTAssertEqual(f.notifications.posts.count, 1)
        f.read(.verified, at: 101)
        f.wall = f.wall.addingTimeInterval(1_000_000)
        f.read(.failing, at: 1899)
        XCTAssertEqual(f.notifications.posts.count, 1, "Wall clock jump cannot bypass 1,800 monotonic seconds")
        f.wall = f.wall.addingTimeInterval(-2_000_000)
        f.read(.verified, at: 1900); f.read(.failing, at: 1901)
        XCTAssertEqual(f.notifications.posts.count, 2, "Thirty monotonic minutes have elapsed despite wall clock rollback")
    }
    func testStaleVerifiedCannotRearmFailureEpisode() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts(); f.finish(.failing)
        f.time = 101; f.health.checkNow(); f.finish(.verified, deliver: false)
        f.time = 21_702; f.flush(); f.read(.failing, at: 21_703)
        XCTAssertEqual(f.notifications.posts.count, 1, "Delayed stale Verified is not recovery")
        f.read(.verified, at: 21_704); f.read(.failing, at: 21_705)
        XCTAssertEqual(f.notifications.posts.count, 2, "Fresh Verified is recovery")
    }
    func testDisableWakeAndShutdownRejectQueuedFailing() throws {
        for action in ["disable", "wake", "shutdown"] {
            let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts()
            f.finish(.failing, deliver: false)
            XCTAssertEqual(f.main.count, 1, "\(action): real callback is queued")
            switch action {
            case "disable": try f.turn(false); try f.turn(true)
            case "wake": f.time += 1; f.health.wake(); f.alerts.wake()
            default: f.alerts.shutdown(); f.health.shutdown()
            }
            f.flush()
            XCTAssertEqual(f.notifications.posts.count, 0, "\(action): old callback cannot become a phantom alert")
            if action != "shutdown" {
                f.read(.verified, at: 200); f.read(.failing, at: 201)
                XCTAssertEqual(f.notifications.posts.count, 1, "\(action): genuinely new evidence remains usable")
            }
        }
    }
    func testLateNotificationCompletionCannotOverwriteNewEpisode() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }; f.notifications.holdPosts = true; f.notifications.postResult = .failed
        try f.startAlerts(); f.finish(.failing)
        XCTAssertEqual(f.notifications.heldPosts.count, 1, "First send awaits completion")
        let old = f.notifications.heldPosts; f.notifications.heldPosts.removeAll()
        f.notifications.holdPosts = false; f.notifications.postResult = .sent
        f.read(.verified, at: 2000); f.read(.failing, at: 2001)
        let kind = try XCTUnwrap(AlertKind(rawValue: "driveHealth"), "Drive health has its own alert kind")
        XCTAssertEqual(f.alerts.last(kind)?.outcome, .sent, "New episode records its successful send")
        let latest = f.alerts.last(kind)
        for completion in old { completion() }
        XCTAssertEqual(f.alerts.last(kind), latest, "Old delivery cannot rewrite the current episode")
        XCTAssertEqual(f.notifications.posts.count, 2, "Completion never posts another notification")
    }
    func testFailedOrRefusedSendHasNoCooldownButStillNeedsRecovery() throws {
        for result in [NotificationPostResult.failed, .notPermitted(.denied)] {
            let f = SmartHealthFixture(); defer { f.cleanup() }
            f.notifications.postResult = result
            try f.startAlerts(); f.finish(.failing)
            XCTAssertEqual(f.notifications.posts.count, 1, "First send is attempted")
            f.notifications.postResult = .sent; f.notifications.current = .authorized; f.alerts.refreshPermission()
            f.read(.failing, at: 101)
            XCTAssertEqual(f.notifications.posts.count, 1, "Failed send still consumes this episode")
            f.read(.verified, at: 102); f.read(.failing, at: 103)
            XCTAssertEqual(f.notifications.posts.count, 2, "No sent alert: recovered episode need not wait thirty minutes")
        }
    }
    func testDisableAndWakeDoNotRearmConsumedEpisode() throws {
        for action in ["disable", "wake"] {
            let f = SmartHealthFixture(); defer { f.cleanup() }; try f.startAlerts(); f.finish(.failing)
            XCTAssertEqual(f.notifications.posts.count, 1)
            switch action {
            case "disable": try f.turn(false); try f.turn(true)
            default: f.time = 101; f.health.wake(); f.alerts.wake()
            }
            f.read(.failing, at: 4000)
            XCTAssertEqual(f.notifications.posts.count, 1, "\(action) is not proof of recovery even after cooldown")
            f.read(.verified, at: 4001); f.read(.failing, at: 4002)
            XCTAssertEqual(f.notifications.posts.count, 2, "\(action): fresh all-Verified is still required to re-arm")
        }
    }
    func testDisabledRuleStartsNoBackgroundHealthWork() throws {
        let f = SmartHealthFixture(); defer { f.cleanup() }
        try f.startAlerts(enabled: false)
        XCTAssertTrue(f.work.isEmpty, "Without the enabled rule there is no health worker")
        XCTAssertEqual(f.timers.running, 0, "Without the enabled rule there is no health timer")
        try f.turn(true)
        XCTAssertEqual(f.work.count, 1, "Turning the rule on starts exactly one check")
        try f.turn(false)
        XCTAssertEqual(f.timers.running, 0, "Turning it off cancels background cadence")
        f.finish(.failing)
        XCTAssertTrue(f.notifications.posts.isEmpty, "Late worker after the rule is off cannot send")
    }
    func testPersistedRuleAndLegacySettingsDefaultOff() throws {
        let old = AlertsControllerTests.Storage()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AlertSettings())) as? [String: Any])
        json.removeValue(forKey: "driveHealth"); old.data = try JSONSerialization.data(withJSONObject: json)
        let store = AlertSettingsStore(persistence: old); store.open()
        XCTAssertFalse(store.settings.driveHealth.enabled, "Older settings gain the rule off")
        var settings = store.settings; settings.driveHealth.enabled = true; try store.save(settings)
        let reopened = AlertSettingsStore(persistence: old); reopened.open()
        XCTAssertTrue(reopened.settings.driveHealth.enabled, "The enabled drive rule survives a reopen")
        var driveOnly = reopened.settings; driveOnly.chargerConnected.enabled = false
        XCTAssertTrue(driveOnly.anyEnabled, "Drive health participates in enabled-rule policy")
        XCTAssertEqual(Set(AlertKind.allCases.map(\.rawValue)), Set(["heat", "diskSpace", "lowBattery", "chargerDisconnected", "busyApp", "driveHealth", "memoryPressure", "batteryWarm", "chargerConnected"]), "Include drive health without losing existing kinds")
    }
}

import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// US4 alerts wired to the shared runtime with synthetic readings and a fake
/// notification service. No real notification is posted and nothing reads the
/// owner's sensors, disk or battery.
final class AlertsControllerTests: XCTestCase {
    final class FakeNotifications: NotificationService {
        var current = NotificationPermission.notDetermined
        var answer = NotificationPermission.authorized
        var requests = 0
        var queries = 0
        /// When true, permission answers wait in `held` until a test releases them.
        var hold = false
        var held: [() -> Void] = []
        var postResult = NotificationPostResult.sent
        /// When true, post results wait in `heldPosts` until a test releases them.
        var holdPosts = false
        var heldPosts: [() -> Void] = []
        var posts: [(identifier: String, title: String, body: String)] = []
        func permission(_ done: @escaping (NotificationPermission) -> Void) {
            queries += 1
            let value = current
            respond { done(value) }
        }
        /// macOS's state changes only when the owner answers the prompt.
        func requestPermission(_ done: @escaping (NotificationPermission) -> Void) {
            requests += 1
            let value = answer
            respond { self.current = value; done(value) }
        }
        func post(identifier: String, title: String, body: String, completion: @escaping (NotificationPostResult) -> Void) {
            posts.append((identifier, title, body))
            let result = postResult
            if holdPosts { heldPosts.append { completion(result) } } else { completion(result) }
        }
        private func respond(_ answer: @escaping () -> Void) { if hold { held.append(answer) } else { answer() } }
    }
    final class Storage: AlertSettingsPersistence {
        var data: Data?
        var failSave = false
        func load() throws -> Data? { data }
        func save(_ data: Data) throws {
            if failSave { throw AlertSettingsFailure.persistence }
            self.data = data
        }
    }
    /// Records every glow asked for; draws nothing.
    final class FakeGlow: GlowService {
        var plans: [GlowPlan] = []
        /// What `show` answers: false as when the displays sleep.
        var shows = true
        var hides = 0
        func show(_ plan: GlowPlan) -> Bool { plans.append(plan); return shows }
        func hideAll() { hides += 1 }
    }

    private final class Fixture {
        var now: Double = 0
        var date = Date(timeIntervalSince1970: 1_000_000)
        var unit = "celsius"
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        let notifications = FakeNotifications()
        let storage = Storage()
        var alerts: AlertsController!
        /// Only tests about the screen glow pass one.
        var glow: FakeGlow?
        var reduceMotion = false
        init(saved: AlertSettings? = nil, permission: NotificationPermission = .notDetermined, glow: Bool = false) {
            if glow { self.glow = FakeGlow() }
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            runtime.configure(intervals: PreferencesSchema().intervals)
            notifications.current = permission
            if let saved { storage.data = try! JSONEncoder().encode(saved) }
            alerts = makeController()
        }
        func makeController() -> AlertsController {
            AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
                             clock: { self.now }, now: { self.date }, temperatureUnit: { self.unit },
                             processes: BusyAppAlertsTests.Sampler(), glow: glow, reduceMotion: { self.reduceMotion })
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        var readSources: Set<SourceID> { Set(sources.filter { !$0.requests.isEmpty }.map(\.source)) }
        /// Finish every pending read of `id` with `detail`.
        func complete(_ id: SourceID, _ detail: ModuleDetail?) {
            let fake = source(id)
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                }
                let details = request.details.map { kind in
                    DetailSample(kind: kind, state: detail.map { .available($0) } ?? .unavailable(.unsupported),
                                 capturedAt: now, displayTime: wall, completeness: .complete)!
                }
                _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
            }
            runtime.pulse()
        }
        /// Move the clock to `time`, start due reads and finish them with `detail`.
        func read(_ id: SourceID, _ detail: ModuleDetail?, at time: Double) {
            now = time
            runtime.pulse()
            complete(id, detail)
        }
        func enable(_ change: (inout AlertSettings) -> Void) throws {
            var settings = alerts.settings
            change(&settings)
            try alerts.update(settings)
            runtime.pulse()
        }
        func cleanup() { alerts.shutdown(); runtime.shutdown() }
    }

    static func sensors(cpu: Double?) -> ModuleDetail {
        .sensors(SensorsDetail(hidCapability: .available, cpuMaximum: cpu.flatMap(FiniteNumber.init), cpuAverage: nil,
                               ssd: nil, battery: nil, fans: [])!)
    }
    static func disk(free: UInt64) -> ModuleDetail {
        .diskCapacity(DiskCapacityDetail(used: 500_000_000_000 - free, total: 500_000_000_000, free: free)!)
    }
    static func charge(_ percent: Double?, _ source: PowerSourceState?, presence: BatteryPresence = .present) -> ModuleDetail {
        .batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: percent.flatMap(FiniteNumber.init),
                                           charging: nil, powerSource: source)!)
    }

    // MARK: - Criterion 5: bounded reads

    func testWithEveryRuleOffAlertsReadNothing() {
        let f = Fixture(saved: .withoutChargerGlow); defer { f.cleanup() }
        f.alerts.start()
        for t in stride(from: 0.0, through: 600, by: 5) { f.now = t; f.runtime.pulse() }
        XCTAssertEqual(f.readSources, [], "No rule on: no reads at all")
        XCTAssertEqual(f.notifications.requests, 0)
    }

    /// B10: the glow-only Charger Connected rule is on by default and reads only the charge.
    func testByDefaultOnlyTheChargeIsReadForTheChargerGlow() {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        for t in stride(from: 0.0, through: 600, by: 5) { f.now = t; f.runtime.pulse() }
        XCTAssertEqual(f.readSources, [.batteryCharge])
        XCTAssertEqual(f.notifications.requests, 0, "Nothing asks for permission at launch")
    }

    func testEachRuleReadsOnlyWhatItNeeds() throws {
        let f = Fixture(saved: .withoutChargerGlow, permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        XCTAssertEqual(f.readSources, [.sensors], "Heat needs only the sensors")
        try f.enable { $0.diskSpace.enabled = true }
        XCTAssertEqual(f.readSources, [.sensors, .diskCapacity], "Disk space needs capacity, not disk activity")
        try f.enable { $0.lowBattery.enabled = true; $0.chargerDisconnected.enabled = true }
        f.complete(.batteryCharge, Self.charge(80, .adapter))
        for t in stride(from: 5.0, through: 700, by: 5) { f.now = t; f.runtime.pulse(); f.complete(.batteryCharge, Self.charge(80, .adapter)) }
        XCTAssertEqual(f.readSources, [.sensors, .diskCapacity, .batteryCharge], "Battery rules need the charge reading, never the health report")

        try f.enable { $0.heat.enabled = false; $0.diskSpace.enabled = false; $0.lowBattery.enabled = false; $0.chargerDisconnected.enabled = false }
        f.complete(.sensors, nil); f.complete(.diskCapacity, nil); f.complete(.batteryCharge, nil)
        let counts = f.sources.map(\.requests.count)
        for t in stride(from: 705.0, through: 1_400, by: 5) { f.now = t; f.runtime.pulse() }
        XCTAssertEqual(f.sources.map(\.requests.count), counts, "Turning every rule off stops the reads")
    }

    func testAlertsKeepReadingWithNoMenuBarItemShown() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        f.read(.sensors, Self.sensors(cpu: 60), at: 0)
        f.read(.sensors, Self.sensors(cpu: 60), at: 5)
        f.read(.sensors, Self.sensors(cpu: 60), at: 10)
        XCTAssertGreaterThanOrEqual(f.source(.sensors).requests.count, 3, "Alerts are a reader of their own")
    }

    // MARK: - Criterion 4: permission

    func testTurningOnTheFirstRuleAsksForPermissionOnce() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.notifications.answer = .denied
        f.alerts.start()
        XCTAssertEqual(f.notifications.requests, 0, "Never at launch")
        XCTAssertEqual(f.alerts.permission, .notDetermined)
        try f.enable { $0.heat.enabled = true }
        XCTAssertEqual(f.notifications.requests, 1)
        XCTAssertEqual(f.alerts.permission, .denied, "The answer is shown as it is")
        try f.enable { $0.lowBattery.enabled = true }
        XCTAssertEqual(f.notifications.requests, 1, "macOS already answered")
    }

    func testALateLaunchAnswerDoesNotOverwriteTheRequestAnswer() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.notifications.hold = true
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        XCTAssertEqual(f.notifications.held.count, 2, "The launch check and the request are both waiting")
        f.notifications.held[1]()
        XCTAssertEqual(f.alerts.permission, .authorized)
        f.notifications.held[0]()
        XCTAssertEqual(f.alerts.permission, .authorized, "The older launch answer (not asked yet) arrives late and is ignored")
        try f.enable { $0.lowBattery.enabled = true }
        XCTAssertEqual(f.notifications.requests, 1)
    }

    func testACheckDuringAnOpenPromptWaitsForTheAnswer() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.notifications.hold = true
        f.alerts.start()
        f.notifications.held.removeFirst()()
        try f.enable { $0.heat.enabled = true }
        XCTAssertEqual(f.notifications.held.count, 1, "The prompt is open")
        f.alerts.refreshPermission()
        XCTAssertEqual(f.notifications.queries, 1, "No check while the prompt is open")
        f.notifications.held.removeFirst()()
        XCTAssertEqual(f.alerts.permission, .authorized, "The owner's answer counts")
        while !f.notifications.held.isEmpty { f.notifications.held.removeFirst()() }
        XCTAssertEqual(f.notifications.queries, 2, "The postponed check runs after the answer")
        XCTAssertEqual(f.alerts.permission, .authorized)
    }

    func testADelayedPostRefusalDoesNotOverrideNewerPermission() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        f.notifications.holdPosts = true
        f.notifications.postResult = .notPermitted(.denied)
        for t in stride(from: 0.0, through: 120, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.heldPosts.count, 1)
        // The owner turned notifications back on before the old refusal arrives.
        f.notifications.current = .authorized
        f.alerts.refreshPermission()
        f.notifications.heldPosts.removeFirst()()
        XCTAssertEqual(f.alerts.last(.heat)?.outcome, .notPermitted, "That alert was refused")
        XCTAssertEqual(f.alerts.permission, .authorized, "An old refusal does not replace what macOS says now")
    }

    func testRefreshPicksUpAPermissionChangedInSystemSettings() {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.alerts.permission, .authorized)
        f.notifications.current = .denied
        f.alerts.refreshPermission()
        XCTAssertEqual(f.alerts.permission, .denied)
        XCTAssertEqual(f.notifications.requests, 0, "Checking is not asking")
    }

    func testAFailedOrRefusedPostIsNotRecordedAsSent() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        f.notifications.postResult = .failed
        for t in stride(from: 0.0, through: 120, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 1)
        XCTAssertEqual(f.alerts.last(.heat)?.outcome, .failed)

        f.read(.sensors, Self.sensors(cpu: 80), at: 125)
        f.notifications.postResult = .notPermitted(.denied)
        f.notifications.current = .denied
        for t in stride(from: 130.0, through: 250, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 2, "A failed post starts no cooldown")
        XCTAssertEqual(f.alerts.last(.heat)?.outcome, .notPermitted)
        XCTAssertEqual(f.alerts.permission, .denied, "Permission turned off in System Settings is now shown")
    }

    func testRulesSavedOnAreNotAPermissionRequestAtLaunch() {
        var saved = AlertSettings(); saved.heat.enabled = true
        let f = Fixture(saved: saved); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.notifications.requests, 0)
        XCTAssertTrue(f.alerts.settings.heat.enabled)
    }

    func testDeniedPermissionPostsNothingAndRecordsWhy() throws {
        let f = Fixture(permission: .denied); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.alerts.permission, .denied)
        try f.enable { $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 150, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 0)
        XCTAssertEqual(f.alerts.last(.heat)?.outcome, .notPermitted)
    }

    // MARK: - Criteria 1-3 through the runtime

    func testHeatHeldForTheWaitPostsOneNotification() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 115, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 0, "Under 2 minutes")
        for t in stride(from: 120.0, through: 400, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 1)
        let post = try XCTUnwrap(f.notifications.posts.first)
        XCTAssertEqual(post.identifier, "batterybar.alert.heat")
        XCTAssertEqual(post.title, "CPU is hot")
        XCTAssertEqual(post.body, "CPU temperature has been above 90 °C for 2 minutes. Now 95 °C.")
        XCTAssertEqual(f.alerts.last(.heat)?.outcome, .sent)
    }

    func testHeatTextFollowsTheTemperatureUnit() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.unit = "fahrenheit"
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 120, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.first?.body, "CPU temperature has been above 194 °F for 2 minutes. Now 203 °F.")
    }

    func testANearMissIsNotRoundedOntoTheThreshold() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 120, by: 5) { f.read(.sensors, Self.sensors(cpu: 90.43), at: t) }
        XCTAssertEqual(f.notifications.posts.first?.body, "CPU temperature has been above 90 °C for 2 minutes. Now 90.4 °C.")
    }

    func testDiskBatteryAndChargerTexts() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.diskSpace.enabled = true; $0.lowBattery.enabled = true; $0.chargerDisconnected.enabled = true }
        f.read(.batteryCharge, Self.charge(30, .adapter), at: 0)
        f.read(.diskCapacity, Self.disk(free: 8_500_000_000), at: 0)
        f.read(.batteryCharge, Self.charge(18, .battery), at: 30)
        f.read(.diskCapacity, Self.disk(free: 8_500_000_000), at: 30)
        f.read(.batteryCharge, Self.charge(18, .battery), at: 60)
        f.read(.diskCapacity, Self.disk(free: 8_500_000_000), at: 60)
        f.read(.batteryCharge, Self.charge(18, .battery), at: 90)
        let posts = Dictionary(uniqueKeysWithValues: f.notifications.posts.map { ($0.identifier, ($0.title, $0.body)) })
        XCTAssertEqual(posts.count, 3)
        XCTAssertEqual(posts["batterybar.alert.chargerDisconnected"]?.0, "Charger disconnected")
        XCTAssertEqual(posts["batterybar.alert.chargerDisconnected"]?.1, "Your Mac is running on battery. Charge: 18%.")
        XCTAssertEqual(posts["batterybar.alert.diskSpace"]?.0, "Startup disk is almost full")
        XCTAssertEqual(posts["batterybar.alert.diskSpace"]?.1, "Less than 10 GB free. Now 8.5 GB free.")
        XCTAssertEqual(posts["batterybar.alert.lowBattery"]?.0, "Battery is low")
        XCTAssertEqual(posts["batterybar.alert.lowBattery"]?.1, "Battery is below 20%. Now 18%.")
    }

    func testMissingOrNoBatteryReadingsNeverPost() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true; $0.lowBattery.enabled = true; $0.chargerDisconnected.enabled = true }
        for t in stride(from: 0.0, through: 600, by: 30) {
            f.read(.sensors, Self.sensors(cpu: nil), at: t)
            f.read(.sensors, nil, at: t + 5)
            f.read(.batteryCharge, Self.charge(nil, nil, presence: .absent), at: t)
            f.read(.batteryCharge, Self.charge(10, .battery, presence: .unknown), at: t + 10)
        }
        XCTAssertEqual(f.notifications.posts.count, 0)
    }

    func testAGapInReadingsThroughTheRuntimeRestartsTheWait() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 60, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        // Sensors are read every 5 s; nothing arrives for 20 s, so the last reading went stale.
        for t in stride(from: 80.0, through: 195, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 0, "Only readings since the gap count")
        f.read(.sensors, Self.sensors(cpu: 95), at: 200)
        XCTAssertEqual(f.notifications.posts.count, 1)
    }

    func testWakeRestartsEveryWait() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 100, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        f.now = 101
        f.runtime.wake(epoch: 1)
        f.alerts.wake()
        for t in stride(from: 105.0, through: 220, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 0, "Only readings after waking count")
        f.read(.sensors, Self.sensors(cpu: 95), at: 225)
        XCTAssertEqual(f.notifications.posts.count, 1)
    }

    func testMuteForAnHourSilencesEveryRule() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.heat.enabled = true }
        f.alerts.mute(for: 3_600)
        XCTAssertTrue(f.alerts.isMuted)
        XCTAssertEqual(f.alerts.mutedUntil, f.date.addingTimeInterval(3_600))
        for t in stride(from: 0.0, through: 150, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 0)
        XCTAssertEqual(f.alerts.last(.heat)?.outcome, .muted)
        f.alerts.unmute()
        XCTAssertFalse(f.alerts.isMuted)
    }

    // MARK: - Saved settings and app wiring

    func testChangesAreSavedAndRefusedChangesKeepTheRules() throws {
        let f = Fixture(permission: .authorized); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.lowBattery.enabled = true; $0.lowBattery.threshold = 15; $0.lowBattery.reset = 30 }
        let reopened = f.makeController()
        reopened.start()
        XCTAssertEqual(reopened.settings, f.alerts.settings)
        XCTAssertEqual(reopened.settings.lowBattery.threshold, 15)
        reopened.shutdown()

        var invalid = f.alerts.settings
        invalid.heat.enabled = true; invalid.heat.reset = 99
        XCTAssertThrowsError(try f.alerts.update(invalid))
        f.runtime.pulse()
        XCTAssertFalse(f.alerts.settings.heat.enabled)
        XCTAssertFalse(f.readSources.contains(.sensors), "A refused change starts no reads")
    }

    // MARK: - B10 step 2: the screen glow beside the notification

    func testEachAlertGlowsInItsColourAndOnlyAlertsWithANotificationPost() throws {
        let f = Fixture(permission: .authorized, glow: true); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.chargerDisconnected.enabled = true; $0.lowBattery.enabled = true }
        f.read(.batteryCharge, Self.charge(30, .battery), at: 0)
        f.read(.batteryCharge, Self.charge(30, .adapter), at: 30)
        XCTAssertEqual(f.glow?.plans, [GlowPlan(meaning: .good, strength: .medium, animated: true, everyDisplay: true)],
                       "Plugging in glows green with the default settings")
        XCTAssertEqual(f.notifications.posts.count, 0, "Charger Connected never posts")
        XCTAssertEqual(f.alerts.last(.chargerConnected)?.outcome, .sent, "A glow that showed counts as shown")

        f.read(.batteryCharge, Self.charge(30, .battery), at: 60)
        XCTAssertEqual(f.glow?.plans.map(\.meaning), [.good, .change], "Unplugging glows amber")
        XCTAssertEqual(f.notifications.posts.map(\.identifier), ["batterybar.alert.chargerDisconnected"])

        for t in stride(from: 90.0, through: 180, by: 30) { f.read(.batteryCharge, Self.charge(18, .battery), at: t) }
        XCTAssertEqual(f.glow?.plans.map(\.meaning), [.good, .change, .attention], "Low Battery glows red")
        XCTAssertEqual(f.notifications.posts.map(\.identifier), ["batterybar.alert.chargerDisconnected", "batterybar.alert.lowBattery"])
    }

    func testTheGlowFollowsItsSettingsAndReduceMotion() throws {
        let f = Fixture(permission: .authorized, glow: true); defer { f.cleanup() }
        f.reduceMotion = true
        f.alerts.start()
        try f.enable { $0.glow = GlowSettings(enabled: true, strength: .bold, everyDisplay: false) }
        f.read(.batteryCharge, Self.charge(30, .battery), at: 0)
        f.read(.batteryCharge, Self.charge(30, .adapter), at: 30)
        XCTAssertEqual(f.glow?.plans, [GlowPlan(meaning: .good, strength: .bold, animated: false, everyDisplay: false)])

        try f.enable { $0.glow.enabled = false }
        f.read(.batteryCharge, Self.charge(30, .battery), at: 60)
        f.read(.batteryCharge, Self.charge(30, .adapter), at: 90)
        XCTAssertEqual(f.glow?.plans.count, 1, "Glow off: nothing more is asked for")
        XCTAssertEqual(f.alerts.last(.chargerConnected)?.outcome, .notPermitted, "Nothing showed for the glow-only alert")
    }

    func testTurningOnChargerConnectedNeverAsksForPermission() throws {
        var saved = AlertSettings(); saved.chargerConnected.enabled = false
        let f = Fixture(saved: saved, glow: true); defer { f.cleanup() }
        f.alerts.start()
        try f.enable { $0.chargerConnected.enabled = true }
        XCTAssertEqual(f.notifications.requests, 0, "A glow needs no permission")
        try f.enable { $0.lowBattery.enabled = true }
        XCTAssertEqual(f.notifications.requests, 1, "A rule with a notification still asks")
    }

    func testWithNotificationsOffTheGlowStillShowsAndCounts() throws {
        for shows in [true, false] {
            let f = Fixture(permission: .denied, glow: true); defer { f.cleanup() }
            f.glow?.shows = shows
            f.alerts.start()
            try f.enable { $0.lowBattery.enabled = true }
            f.read(.batteryCharge, Self.charge(30, .battery), at: 0)
            for t in stride(from: 30.0, through: 90, by: 30) { f.read(.batteryCharge, Self.charge(18, .battery), at: t) }
            XCTAssertEqual(f.glow?.plans.map(\.meaning), [.attention], "shows \(shows)")
            XCTAssertEqual(f.notifications.posts.count, 0)
            XCTAssertEqual(f.alerts.last(.lowBattery)?.outcome, shows ? .sent : .notPermitted, "shows \(shows)")
        }
    }

    func testANotificationThatFailsBesideAShownGlowCountsAsShown() throws {
        let cases: [(NotificationPostResult, Bool, AlertOutcome)] = [
            (.failed, true, .sent), (.failed, false, .failed),
            (.notPermitted(.denied), true, .sent), (.notPermitted(.denied), false, .notPermitted)]
        for (result, shows, expected) in cases {
            let f = Fixture(permission: .authorized, glow: true); defer { f.cleanup() }
            f.glow?.shows = shows
            f.notifications.postResult = result
            f.alerts.start()
            try f.enable { $0.lowBattery.enabled = true }
            f.read(.batteryCharge, Self.charge(30, .battery), at: 0)
            for t in stride(from: 30.0, through: 90, by: 30) { f.read(.batteryCharge, Self.charge(18, .battery), at: t) }
            XCTAssertEqual(f.notifications.posts.count, 1, "\(result), shows \(shows)")
            XCTAssertEqual(f.alerts.last(.lowBattery)?.outcome, expected, "\(result), shows \(shows)")
        }
    }

    func testShutdownTakesTheGlowAway() {
        let f = Fixture(glow: true); defer { f.cleanup() }
        f.alerts.start()
        f.alerts.shutdown()
        XCTAssertEqual(f.glow?.hides, 1)
    }

    func testAppStartsAlertsAndPassesWakeOn() throws {
        var saved = AlertSettings.withoutChargerGlow; saved.heat.enabled = true
        let f = Fixture(saved: saved, permission: .authorized); defer { f.cleanup() }
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: f.runtime, controllers: [], alerts: f.alerts)
        try app.startMonitoring()
        defer { (app.topbarCommands as? TopbarController)?.shutdown() }
        f.runtime.pulse()
        XCTAssertEqual(f.readSources, [.sensors], "Saved rules start reading at launch")
        for t in stride(from: 0.0, through: 100, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        f.now = 101
        app.handleWake()
        for t in stride(from: 105.0, through: 220, by: 5) { f.read(.sensors, Self.sensors(cpu: 95), at: t) }
        XCTAssertEqual(f.notifications.posts.count, 0, "The app's wake reaches the alerts")
    }
}

extension AlertSettings {
    /// The defaults without the glow-only Charger Connected rule (B10), which is on by
    /// default and reads the battery. Tests about other rules' reads start from it.
    static var withoutChargerGlow: AlertSettings {
        var settings = AlertSettings()
        settings.chargerConnected.enabled = false
        return settings
    }
}

import XCTest
@testable import BatteryBar

/// Issue #225: Smart Power decides when the Mac stays awake. A fake blocker,
/// fake power source, fake storage and fake timers: the owner's Mac is never
/// kept awake and nothing is saved to the owner's preferences.
final class SmartPowerTests: XCTestCase {
    final class Blocker: SleepBlocker {
        var holds: [Bool] = []
        var released = 0
        var refuse = false
        var holding: Bool { holds.count > released }
        var display: Bool? { holding ? holds.last : nil }
        func block(display: Bool) -> (() -> Void)? {
            guard !refuse else { return nil }
            holds.append(display)
            var done = false
            return { [weak self] in
                guard !done else { return }
                done = true
                self?.released += 1
            }
        }
    }
    final class Power: PowerWatcher {
        var handlers: [UInt64: (PowerState) -> Void] = [:]
        var next: UInt64 = 0
        var state = PowerState(percent: 80, onCharger: false)
        /// Like the live reading: the first value arrives later, through `send`.
        var later = false
        var watching: Bool { !handlers.isEmpty }
        /// Every handler ever given, to send a late reading from a stopped watch.
        var every: [UInt64: (PowerState) -> Void] = [:]
        func sendLate(_ state: PowerState) {
            for (id, handler) in every where handlers[id] == nil { handler(state) }
        }
        func watch(_ update: @escaping (PowerState) -> Void) -> () -> Void {
            next += 1
            let id = next
            handlers[id] = update
            every[id] = update
            if !later { update(state) }
            return { [weak self] in self?.handlers[id] = nil }
        }
        func send(_ state: PowerState) {
            self.state = state
            for handler in Array(handlers.values) { handler(state) }
        }
    }
    final class Storage: SmartPowerStorage {
        var data: Data?
        var fail = false
        func load() -> Data? { data }
        func save(_ data: Data) throws {
            if fail { throw CocoaError(.fileWriteUnknown) }
            self.data = data
        }
    }
    final class Timers {
        var pending: [(at: Double, work: () -> Void, cancelled: Bool)] = []
        func after(_ seconds: Double, _ work: @escaping () -> Void, now: Double) -> () -> Void {
            pending.append((now + seconds, work, false))
            let index = pending.count - 1
            return { [weak self] in self?.pending[index].cancelled = true }
        }
        var live: Int { pending.filter { !$0.cancelled }.count }
    }
    final class Fixture {
        let blocker = Blocker()
        let power = Power()
        let storage = Storage()
        let timers = Timers()
        var seconds: Double = 0
        var running = false
        lazy var controller: SmartPowerController = {
            let c = SmartPowerController(blocker: blocker, power: power, storage: storage,
                                         now: { [unowned self] in Date(timeIntervalSince1970: 1_000_000 + seconds) },
                                         after: { [unowned self] in timers.after($0, $1, now: seconds) })
            c.downloadsRunning = { [unowned self] in running }
            return c
        }()
        init(start: Bool = true) { if start { controller.start() } }
        var date: Date { Date(timeIntervalSince1970: 1_000_000 + seconds) }
        /// Moves the clock and runs the timers that are due.
        func advance(to time: Double) {
            seconds = time
            for index in timers.pending.indices where !timers.pending[index].cancelled && timers.pending[index].at <= time {
                timers.pending[index].cancelled = true
                timers.pending[index].work()
            }
        }
        func set(_ change: (inout SmartPowerSettings) -> Void) {
            var settings = controller.settings
            change(&settings)
            XCTAssertTrue(controller.update(settings))
        }
    }

    // MARK: - Criterion 3: saved choices

    func testTheChoicesStartQuietAndAreSaved() throws {
        let f = Fixture()
        XCTAssertEqual(f.controller.settings, SmartPowerSettings())
        XCTAssertFalse(f.controller.settings.keepDisplayOn)
        XCTAssertFalse(f.controller.settings.whileDownloading)
        XCTAssertFalse(f.controller.settings.onlyOnCharger)
        XCTAssertEqual(f.controller.settings.stopBelow, 20)
        XCTAssertEqual(f.controller.status, .sleepsNormally)
        XCTAssertFalse(f.blocker.holding, "Nothing holds by default")
        XCTAssertFalse(f.power.watching, "The battery isn't read for nothing")
        f.set { $0.keepDisplayOn = true; $0.whileDownloading = true; $0.onlyOnCharger = true; $0.stopBelow = 30 }

        let again = Fixture(start: false)
        again.storage.data = f.storage.data
        again.controller.start()
        XCTAssertEqual(again.controller.settings, f.controller.settings, "Saved choices come back after a restart")
    }

    func testUnreadableOrFailedSavesChangeNothing() {
        let f = Fixture(start: false)
        f.storage.data = Data("not json".utf8)
        f.controller.start()
        XCTAssertEqual(f.controller.settings, SmartPowerSettings())
        f.storage.fail = true
        var settings = f.controller.settings
        settings.onlyOnCharger = true
        XCTAssertFalse(f.controller.update(settings))
        XCTAssertFalse(f.controller.settings.onlyOnCharger, "A refused save keeps the old choices")
        settings.stopBelow = 150
        f.storage.fail = false
        XCTAssertFalse(f.controller.update(settings), "Only real percentages")
    }

    func testAManualSessionDoesNotSurviveARestart() {
        let f = Fixture()
        f.controller.keepAwake(for: nil)
        let again = Fixture(start: false)
        again.storage.data = f.storage.data
        again.controller.start()
        XCTAssertFalse(again.blocker.holding)
        XCTAssertEqual(again.controller.status, .sleepsNormally)
    }

    // MARK: - Criterion 2: keep awake by hand

    func testTwoHoursHoldsThenLetsTheMacSleep() {
        let f = Fixture()
        XCTAssertTrue(f.controller.keepAwake(for: 7_200))
        XCTAssertTrue(f.blocker.holding)
        XCTAssertEqual(f.blocker.display, false, "The display can sleep by default")
        XCTAssertEqual(f.controller.status, .awake(until: f.date.addingTimeInterval(7_200), display: false))
        f.advance(to: 7_199)
        XCTAssertTrue(f.blocker.holding)
        f.advance(to: 7_200)
        XCTAssertFalse(f.blocker.holding, "Time is up")
        XCTAssertEqual(f.controller.status, .sleepsNormally)
        XCTAssertFalse(f.power.watching)
    }

    func testATimeThatEndedDuringSleepEndsOnWaking() {
        let f = Fixture()
        f.controller.keepAwake(for: 3_600)
        f.seconds = 5_000
        XCTAssertTrue(f.blocker.holding, "The timer stood still while the Mac slept")
        f.controller.wake()
        XCTAssertFalse(f.blocker.holding)
        XCTAssertEqual(f.controller.status, .sleepsNormally)
    }

    func testStopLetsTheMacSleepAtOnce() {
        let f = Fixture()
        f.controller.keepAwake(for: 3_600)
        f.controller.stop()
        XCTAssertFalse(f.blocker.holding)
        XCTAssertEqual(f.timers.live, 0, "The end-of-time check is cancelled")
        XCTAssertEqual(f.controller.status, .sleepsNormally)
    }

    func testANewChoiceReplacesTheOld() {
        let f = Fixture()
        f.controller.keepAwake(for: 3_600)
        f.controller.keepAwake(for: 14_400)
        XCTAssertEqual(f.blocker.holds.count - f.blocker.released, 1, "One hold at a time")
        f.advance(to: 3_600)
        XCTAssertTrue(f.blocker.holding, "The old hour no longer ends it")
        f.advance(to: 14_400)
        XCTAssertFalse(f.blocker.holding)
    }

    func testUntilStoppedHoldsWithoutAnEnd() {
        let f = Fixture()
        f.controller.keepAwake(for: nil)
        XCTAssertEqual(f.controller.status, .awake(until: nil, display: false))
        f.advance(to: 1_000_000)
        XCTAssertTrue(f.blocker.holding)
    }

    func testKeepTheDisplayOnHoldsTheDisplayToo() {
        let f = Fixture()
        f.controller.keepAwake(for: nil)
        f.set { $0.keepDisplayOn = true }
        XCTAssertEqual(f.blocker.display, true, "Changed while holding")
        XCTAssertEqual(f.controller.status, .awake(until: nil, display: true))
        XCTAssertEqual(f.blocker.holds.count - f.blocker.released, 1)
    }

    func testARetryThatWorksClearsTheRefusal() {
        let f = Fixture()
        f.set { $0.whileDownloading = true }
        f.blocker.refuse = true
        f.running = true
        f.controller.downloadsChanged()
        XCTAssertEqual(f.controller.status, .refused)
        f.blocker.refuse = false
        f.controller.downloadsChanged()
        XCTAssertTrue(f.blocker.holding)
        f.running = false
        f.controller.downloadsChanged()
        XCTAssertEqual(f.controller.status, .sleepsNormally, "Not the old refusal")
    }

    func testASessionWaitingForTheChargerCanBeStopped() {
        let f = Fixture()
        f.set { $0.onlyOnCharger = true }
        f.controller.keepAwake(for: nil)
        XCTAssertEqual(f.controller.status, .waitingForCharger)
        XCTAssertTrue(f.controller.hasSession)
        f.controller.stop()
        XCTAssertFalse(f.controller.hasSession)
        f.power.send(PowerState(percent: 80, onCharger: true))
        XCTAssertFalse(f.blocker.holding, "Stopped while waiting: plugging in doesn't start it")
    }

    func testARefusalIsShown() {
        let f = Fixture()
        f.blocker.refuse = true
        XCTAssertFalse(f.controller.keepAwake(for: 3_600))
        XCTAssertEqual(f.controller.status, .refused)
        XCTAssertFalse(f.power.watching)
    }

    // MARK: - Criterion 3: automatic

    func testItStaysAwakeWhileADownloadRuns() {
        let f = Fixture()
        f.running = true
        f.controller.downloadsChanged()
        XCTAssertFalse(f.blocker.holding, "The rule is off")
        f.set { $0.whileDownloading = true }
        XCTAssertTrue(f.blocker.holding)
        XCTAssertEqual(f.controller.status, .awakeForDownloads(display: false))
        f.running = false
        f.controller.downloadsChanged()
        XCTAssertFalse(f.blocker.holding, "The download ended")
        XCTAssertEqual(f.controller.status, .sleepsNormally)
        XCTAssertFalse(f.power.watching)
    }

    func testOnlyOnTheChargerWaitsForIt() {
        let f = Fixture()
        f.set { $0.onlyOnCharger = true }
        f.controller.keepAwake(for: nil)
        XCTAssertFalse(f.blocker.holding, "On battery")
        XCTAssertEqual(f.controller.status, .waitingForCharger)
        f.power.send(PowerState(percent: 80, onCharger: true))
        XCTAssertTrue(f.blocker.holding)
        f.power.send(PowerState(percent: 80, onCharger: false))
        XCTAssertFalse(f.blocker.holding, "Unplugged")
        XCTAssertEqual(f.controller.status, .waitingForCharger)
    }

    func testAMacWithoutABatteryIsAlwaysOnPower() {
        let f = Fixture()
        f.power.state = PowerState(percent: nil, onCharger: nil)
        f.set { $0.onlyOnCharger = true }
        f.controller.keepAwake(for: nil)
        XCTAssertTrue(f.blocker.holding)
    }

    func testALowBatteryEndsTheSession() {
        let f = Fixture()
        f.controller.keepAwake(for: nil)
        f.power.send(PowerState(percent: 20, onCharger: false))
        XCTAssertTrue(f.blocker.holding, "20% is not below 20%")
        f.power.send(PowerState(percent: 19, onCharger: false))
        XCTAssertFalse(f.blocker.holding)
        XCTAssertEqual(f.controller.status, .stoppedLowBattery(limit: 20))
        f.power.send(PowerState(percent: 19, onCharger: true))
        f.controller.downloadsChanged()
        XCTAssertFalse(f.blocker.holding, "The session ended; plugging in doesn't restart it")
        XCTAssertFalse(f.power.watching)
    }

    func testAnOldLowReadingNeverEndsANewSession() {
        let f = Fixture()
        f.power.later = true
        f.controller.keepAwake(for: nil)
        XCTAssertFalse(f.blocker.holding, "Nothing holds before the first reading")
        XCTAssertEqual(f.controller.status, .checkingPower)
        f.power.send(PowerState(percent: 19, onCharger: false))
        XCTAssertEqual(f.controller.status, .stoppedLowBattery(limit: 20))
        f.power.state = PowerState(percent: 19, onCharger: true)
        f.controller.keepAwake(for: nil)
        XCTAssertFalse(f.blocker.holding, "Waits for a fresh reading")
        XCTAssertTrue(f.power.watching, "Still listening for it")
        XCTAssertEqual(f.controller.status, .checkingPower)
        f.power.send(PowerState(percent: 19, onCharger: true))
        XCTAssertTrue(f.blocker.holding, "Plugged in: the new session holds")
        XCTAssertTrue(f.controller.hasSession)
    }

    func testALateReadingFromAStoppedWatchCountsForNothing() {
        let f = Fixture()
        f.power.later = true
        f.controller.keepAwake(for: nil)
        f.controller.stop()
        f.controller.keepAwake(for: nil)
        f.power.sendLate(PowerState(percent: 5, onCharger: false))
        XCTAssertTrue(f.controller.hasSession, "Not ended by an old watch's reading")
        XCTAssertEqual(f.controller.status, .checkingPower)
    }

    func testOnTheChargerALowBatteryDoesNotStopIt() {
        let f = Fixture()
        f.power.state = PowerState(percent: 5, onCharger: true)
        f.controller.keepAwake(for: nil)
        XCTAssertTrue(f.blocker.holding)
    }

    func testNeverStopsOnlyWhenAskedTo() {
        let f = Fixture()
        f.set { $0.stopBelow = 0 }
        f.power.state = PowerState(percent: 3, onCharger: false)
        f.controller.keepAwake(for: nil)
        XCTAssertTrue(f.blocker.holding)
    }

    func testALowBatteryPausesTheDownloadRule() {
        let f = Fixture()
        f.set { $0.whileDownloading = true }
        f.running = true
        f.controller.downloadsChanged()
        f.power.send(PowerState(percent: 10, onCharger: false))
        XCTAssertFalse(f.blocker.holding)
        XCTAssertEqual(f.controller.status, .stoppedLowBattery(limit: 20))
        f.power.send(PowerState(percent: 10, onCharger: true))
        XCTAssertTrue(f.blocker.holding, "Charging again: downloads keep it awake")
    }

    // MARK: - Criterion 4: quitting

    func testQuittingLetsTheMacSleep() {
        let f = Fixture()
        f.controller.keepAwake(for: nil)
        f.controller.shutdown()
        XCTAssertFalse(f.blocker.holding)
        XCTAssertFalse(f.power.watching)
        XCTAssertFalse(f.controller.keepAwake(for: nil), "Nothing after quitting")
        XCTAssertFalse(f.blocker.holding)
    }

    // MARK: - The live parts (never the real blocker: it would keep the owner's Mac awake)

    func testChoicesRoundTripInAnIsolatedSuite() throws {
        let suite = "local.test.BatteryBar.smartPower.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = DefaultsSmartPowerStorage(defaults: defaults)
        XCTAssertNil(storage.load())
        try storage.save(Data("{}".utf8))
        XCTAssertEqual(DefaultsSmartPowerStorage(defaults: defaults).load(), Data("{}".utf8))
        XCTAssertNotNil(defaults.data(forKey: "smartPower.v1"))
        XCTAssertEqual(try JSONDecoder().decode(SmartPowerSettings.self, from: Data("{}".utf8)), SmartPowerSettings(),
                       "Missing choices keep their defaults")
    }

    func testTheBatteryReadingBecomesThePowerState() {
        typealias C = AlertsControllerTests
        XCTAssertEqual(RuntimePowerWatcher.state(C.charge(55, .adapter)), PowerState(percent: 55, onCharger: true))
        XCTAssertEqual(RuntimePowerWatcher.state(C.charge(40, .battery)), PowerState(percent: 40, onCharger: false))
        XCTAssertEqual(RuntimePowerWatcher.state(C.charge(nil, nil, presence: .absent)), PowerState(percent: nil, onCharger: true),
                       "A Mac without a battery is on power")
        XCTAssertEqual(RuntimePowerWatcher.state(C.charge(nil, nil, presence: .unknown)), PowerState())
        XCTAssertEqual(RuntimePowerWatcher.state(nil), PowerState(), "Unavailable is unknown")
    }

    func testObserversHearEveryChange() {
        let f = Fixture()
        var heard = 0
        let token = f.controller.observe { heard += 1 }
        f.controller.keepAwake(for: 3_600)
        XCTAssertGreaterThan(heard, 0)
        let before = heard
        f.advance(to: 3_600)
        XCTAssertGreaterThan(heard, before, "The end of the time is heard")
        f.controller.removeObserver(token)
        let removed = heard
        f.controller.keepAwake(for: nil)
        XCTAssertEqual(heard, removed)
    }
}

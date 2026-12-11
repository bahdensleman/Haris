import XCTest
@testable import BatteryBarCore

/// Issue #376: the Memory Pressure rule. A fake clock, synthetic pressure levels
/// and swap sizes, and a fake sink; nothing here reads the Mac's memory or posts
/// a notification. Levels are macOS's: 1 Normal, 2 Warning, 4 Critical.
final class MemoryPressureAlertTests: XCTestCase {
    private final class Sink: AlertSink {
        var events: [AlertEvent] = []
        var report: AlertDeliveryResult? = .sent
        weak var engine: AlertEngine?
        func deliver(_ event: AlertEvent) {
            events.append(event)
            if let report { engine?.report(event.id, report) }
        }
    }
    private final class Fixture {
        let sink = Sink()
        var date = Date(timeIntervalSince1970: 1_000_000)
        lazy var engine = AlertEngine(sink: sink, now: { self.date })
        /// Readings arrive at most this far apart; twice it is a gap.
        static let interval = 10.0
        init(_ configure: (inout AlertSettings) -> Void = { $0.memoryPressure.enabled = true }) {
            sink.engine = engine
            var settings = AlertSettings()
            configure(&settings)
            XCTAssertTrue(engine.apply(settings))
            engine.permission = .authorized
        }
        func memory(_ level: Int32?, swap: UInt64? = nil, at time: Double, interval: Double = Fixture.interval) {
            engine.observe(.memory(pressureLevel: level, swapUsed: swap), capturedAt: time, interval: interval)
        }
        /// One reading every `interval` seconds (ten by default) from `start` through `end`, each at this level.
        func memory(_ level: Int32?, swap: UInt64? = nil, from start: Double, through end: Double, interval: Double = Fixture.interval) {
            for t in stride(from: start, through: end, by: interval) { memory(level, swap: swap, at: t, interval: interval) }
        }
        var kinds: [AlertKind] { sink.events.map(\.kind) }
    }
    /// A short cooldown, so re-arming can be seen apart from the cooldown.
    private static func shortCooldown(_ s: inout AlertSettings) { s.memoryPressure.enabled = true; s.cooldown = 60 }
    private static let warning: Int32 = 2, critical: Int32 = 4, normal: Int32 = 1

    // MARK: - Settings

    func testTheRuleStartsOffAtWarningForFiveMinutes() {
        let settings = AlertSettings()
        XCTAssertEqual(settings.memoryPressure, AlertRule(enabled: false, threshold: 2, reset: 1, dwell: 300))
        XCTAssertTrue(settings.isValid)
        XCTAssertEqual(AlertKind.allCases.filter { settings[$0].enabled }, [.chargerConnected], "Only the glow-only charger rule starts on (B10)")
        XCTAssertEqual(AlertKind.memoryPressure.rawValue, "memoryPressure")
        XCTAssertEqual(AlertKind.allCases.firstIndex(of: .memoryPressure), 6, "Added after the first six, so earlier orderings stay")
    }

    func testOnlyTheFixedValuesAreValid() {
        let invalid: [(String, (inout AlertRule) -> Void)] = [
            ("threshold 4", { $0.threshold = 4 }), ("threshold 1", { $0.threshold = 1 }),
            ("reset 2", { $0.reset = 2 }), ("reset 0", { $0.reset = 0 }),
            ("dwell 60", { $0.dwell = 60 }), ("dwell 600", { $0.dwell = 600 }), ("dwell 0", { $0.dwell = 0 }),
        ]
        for (name, change) in invalid {
            var settings = AlertSettings()
            change(&settings.memoryPressure)
            XCTAssertFalse(settings.isValid, name)
            settings.memoryPressure.enabled = true
            XCTAssertFalse(settings.isValid, "\(name), on")
        }
        var on = AlertSettings()
        on.memoryPressure.enabled = true
        XCTAssertTrue(on.isValid, "Turning it on keeps it valid")
    }

    private final class Memory: AlertSettingsPersistence {
        var data: Data?
        func load() throws -> Data? { data }
        func save(_ data: Data) throws { self.data = data }
    }

    func testSettingsSavedBeforeTheRuleExistedKeepEveryRuleAndGetItOff() throws {
        var old = AlertSettings()
        old.heat = AlertRule(enabled: true, threshold: 85, reset: 80, dwell: 300)
        old.busyApp.enabled = true
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "memoryPressure")
        let memory = Memory()
        memory.data = try JSONSerialization.data(withJSONObject: object)
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        XCTAssertEqual(store.settings.heat, old.heat, "The owner's heat rule is kept")
        XCTAssertTrue(store.settings.busyApp.enabled)
        XCTAssertEqual(store.settings.memoryPressure, AlertSettings().memoryPressure, "The new rule is added, off")
        XCTAssertFalse(store.readOnly)
    }

    func testTheRuleIsSavedAndReopened() throws {
        let memory = Memory()
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        var on = AlertSettings()
        on.memoryPressure.enabled = true
        try store.save(on)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(memory.data)) as? [String: Any])
        XCTAssertNotNil(object["memoryPressure"], "Written under its own key")
        let reopened = AlertSettingsStore(persistence: memory)
        reopened.open()
        XCTAssertTrue(reopened.settings.memoryPressure.enabled, "Still on after reopening")
        XCTAssertEqual(reopened.settings, on)
    }

    func testSavedValuesOtherThanTheFixedOnesAreNotUsed() throws {
        var saved = AlertSettings()
        saved.heat.enabled = true
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        // A hand-edited file with a limit and wait the page never offers.
        object["memoryPressure"] = ["enabled": true, "threshold": 4.0, "reset": 1.0, "dwell": 60.0]
        let memory = Memory()
        memory.data = try JSONSerialization.data(withJSONObject: object)
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        XCTAssertEqual(store.settings, AlertSettings(), "Invalid saved settings start with every rule off, heat too")
    }

    // MARK: - Firing: five minutes of Warning or worse

    func testFiresAfterFiveMinutesOfWarningButNotAt299Seconds() throws {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 290)
        f.memory(Self.warning, at: 299)
        XCTAssertEqual(f.kinds, [], "299 s is under five minutes")
        f.memory(Self.warning, at: 300)
        XCTAssertEqual(f.kinds, [.memoryPressure], "Warning for the full 300 s")
        let event = try XCTUnwrap(f.sink.events.first)
        XCTAssertNil(event.subject)
        XCTAssertEqual(event.rule, f.engine.settings.memoryPressure)
        XCTAssertEqual(f.engine.last(.memoryPressure)?.outcome, .sent)
    }

    func testCriticalAndWarningBothCount() {
        let f = Fixture()
        f.memory(Self.critical, from: 0, through: 100)
        f.memory(Self.warning, from: 110, through: 200)
        f.memory(Self.critical, from: 210, through: 290)
        XCTAssertEqual(f.kinds, [])
        f.memory(Self.critical, at: 300)
        XCTAssertEqual(f.kinds, [.memoryPressure], "Warning or worse, mixed, for 300 s")

        let only = Fixture()
        only.memory(Self.critical, from: 0, through: 300)
        XCTAssertEqual(only.kinds, [.memoryPressure], "Critical alone counts too")
    }

    func testNormalNeverFires() {
        let f = Fixture()
        f.memory(Self.normal, from: 0, through: 3_600)
        XCTAssertEqual(f.kinds, [])
        XCTAssertNil(f.engine.last(.memoryPressure))
    }

    func testANormalReadingRestartsTheWait() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 200)
        f.memory(Self.normal, at: 210)
        f.memory(Self.warning, from: 220, through: 510)
        XCTAssertEqual(f.kinds, [], "The wait counts again from 220")
        f.memory(Self.warning, at: 520)
        XCTAssertEqual(f.kinds, [.memoryPressure])
    }

    // MARK: - No fabricated alerts

    func testAMissingLevelRestartsTheWait() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 200)
        f.memory(nil, at: 210)
        f.memory(Self.warning, from: 220, through: 510)
        XCTAssertEqual(f.kinds, [], "An unknown level never counts toward the wait")
        f.memory(Self.warning, at: 520)
        XCTAssertEqual(f.kinds, [.memoryPressure])
    }

    func testAStaleRepeatRestartsTheWait() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 200)
        f.memory(nil, at: 200)
        f.memory(Self.warning, from: 210, through: 500)
        XCTAssertEqual(f.kinds, [], "The reading at 200 went stale; the wait restarted at 210")
        f.memory(Self.warning, at: 510)
        XCTAssertEqual(f.kinds, [.memoryPressure])
    }

    func testAGapRestartsTheWait() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 200)
        f.memory(Self.warning, from: 240, through: 530)
        XCTAssertEqual(f.kinds, [], "40 s without a reading is more than two intervals and more than 30 s")
        f.memory(Self.warning, at: 540)
        XCTAssertEqual(f.kinds, [.memoryPressure])
    }

    // MARK: - Review r1 P2: a slipped fast reading is not a gap

    /// Memory is read every 2 s; a reading that slips by up to 30 s keeps the wait.
    private static let fast = 2.0

    func testASlippedReadingKeepsTheFiveMinuteWait() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 100, interval: Self.fast)
        f.memory(Self.warning, from: 110, through: 200, interval: Self.fast)
        f.memory(Self.warning, from: 225, through: 299, interval: Self.fast)
        XCTAssertEqual(f.kinds, [], "Under five minutes")
        f.memory(Self.warning, at: 300, interval: Self.fast)
        XCTAssertEqual(f.kinds, [.memoryPressure], "A 10 s and a 25 s slip are not gaps")

        let exact = Fixture()
        exact.memory(Self.warning, from: 0, through: 100, interval: Self.fast)
        exact.memory(Self.warning, from: 130, through: 300, interval: Self.fast)
        XCTAssertEqual(exact.kinds, [.memoryPressure], "Readings 30 s apart still count as continuous")
    }

    func testAGapOverThirtySecondsRestartsTheFiveMinuteWait() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 100, interval: Self.fast)
        f.memory(Self.warning, from: 131, through: 429, interval: Self.fast)
        XCTAssertEqual(f.kinds, [], "31 s without a reading: the wait restarted at 131")
        f.memory(Self.warning, at: 431, interval: Self.fast)
        XCTAssertEqual(f.kinds, [.memoryPressure])
    }

    func testASlippedReadingKeepsTheRecoveryAndALongGapRestartsIt() {
        let f = Fixture(Self.shortCooldown)
        f.memory(Self.warning, from: 0, through: 300, interval: Self.fast)
        XCTAssertEqual(f.kinds.count, 1)
        f.memory(Self.normal, from: 302, through: 360, interval: Self.fast)
        f.memory(Self.normal, from: 384, through: 420, interval: Self.fast)
        f.memory(Self.warning, from: 422, through: 1_000, interval: Self.fast)
        XCTAssertEqual(f.kinds.count, 1, "302–420 is 118 s of Normal, despite the 24 s slip")

        let g = Fixture(Self.shortCooldown)
        g.memory(Self.warning, from: 0, through: 300, interval: Self.fast)
        g.memory(Self.normal, from: 302, through: 360, interval: Self.fast)
        g.memory(Self.normal, from: 384, through: 422, interval: Self.fast)
        g.memory(Self.warning, from: 424, through: 722, interval: Self.fast)
        XCTAssertEqual(g.kinds.count, 1, "Ready again at 422 despite the 24 s slip; the new wait started at 424")
        g.memory(Self.warning, at: 724, interval: Self.fast)
        XCTAssertEqual(g.kinds.count, 2)

        let h = Fixture(Self.shortCooldown)
        h.memory(Self.warning, from: 0, through: 300, interval: Self.fast)
        h.memory(Self.normal, from: 302, through: 360, interval: Self.fast)
        h.memory(Self.normal, from: 391, through: 509, interval: Self.fast)
        h.memory(Self.warning, from: 511, through: 1_200, interval: Self.fast)
        XCTAssertEqual(h.kinds.count, 1, "The 31 s gap restarted the recovery at 391; 391–509 is 118 s")
    }

    func testOtherRulesKeepTheirTwoIntervalGap() {
        let f = Fixture { $0.heat.enabled = true; $0.memoryPressure.enabled = true }
        func heat(_ t: Double) { f.engine.observe(.cpuTemperature(95), capturedAt: t, interval: Self.fast) }
        for t in stride(from: 0.0, through: 60, by: 2) { heat(t) }
        for t in stride(from: 70.0, through: 188, by: 2) { heat(t) }
        XCTAssertEqual(f.kinds, [], "Heat: a 10 s gap at a 2 s interval still restarts the wait")
        heat(190)
        XCTAssertEqual(f.kinds, [.heat])
    }

    // MARK: - Review r1 P3: switching the rule off and on keeps an episode consumed

    func testTurningTheRuleOffAndOnDuringRecoveryStaysDisarmed() {
        let f = Fixture(Self.shortCooldown)
        f.memory(Self.warning, from: 0, through: 300)
        f.memory(Self.normal, from: 310, through: 400)
        var settings = f.engine.settings
        settings.memoryPressure.enabled = false
        XCTAssertTrue(f.engine.apply(settings))
        settings.memoryPressure.enabled = true
        XCTAssertTrue(f.engine.apply(settings))
        f.memory(Self.warning, from: 410, through: 1_200)
        XCTAssertEqual(f.kinds.count, 1, "Toggling the rule does not skip the two minutes of Normal")
        f.memory(Self.normal, from: 1_210, through: 1_330)
        f.memory(Self.warning, from: 1_340, through: 1_640)
        XCTAssertEqual(f.kinds.count, 2, "Ready again after 120 s of Normal")
    }

    func testOlderOrRepeatedReadingsAreIgnored() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 200)
        f.memory(Self.normal, at: 50)
        f.memory(Self.normal, at: 200)
        f.memory(Self.warning, from: 210, through: 300)
        XCTAssertEqual(f.kinds, [.memoryPressure], "Old or repeated readings neither restart nor count")
    }

    func testWakeRestartsTheWaitAndDropsEarlierReadings() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 200)
        f.engine.wake(at: 205)
        f.memory(Self.warning, at: 204)
        f.memory(Self.warning, from: 206, through: 496)
        XCTAssertEqual(f.kinds, [], "Only readings after waking count")
        f.memory(Self.warning, at: 506)
        XCTAssertEqual(f.kinds, [.memoryPressure])
    }

    func testOffSendsNothing() {
        let f = Fixture { _ in }
        f.memory(Self.critical, from: 0, through: 3_600)
        XCTAssertEqual(f.kinds, [])
        XCTAssertNil(f.engine.last(.memoryPressure))
    }

    func testMemoryReadingsTouchNoOtherRule() {
        let f = Fixture { $0.heat.enabled = true; $0.busyApp.enabled = true; $0.lowBattery.enabled = true }
        f.memory(Self.critical, from: 0, through: 3_600)
        XCTAssertEqual(f.kinds, [], "The memory rule is off; others ignore memory readings")
        for kind in AlertKind.allCases { XCTAssertNil(f.engine.last(kind), "\(kind)") }

        let both = Fixture { $0.memoryPressure.enabled = true; $0.heat.enabled = true }
        both.memory(Self.critical, from: 0, through: 300)
        XCTAssertEqual(both.kinds, [.memoryPressure])
        XCTAssertNil(both.engine.last(.heat))
    }

    // MARK: - Once per episode, ready again after two minutes of Normal

    func testOneAlertPerEpisodeEvenAfterTheCooldown() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 300)
        XCTAssertEqual(f.kinds, [.memoryPressure])
        f.memory(Self.critical, from: 310, through: 5_000)
        XCTAssertEqual(f.kinds, [.memoryPressure], "Still under pressure is the same episode")
    }

    func testReadyAgainOnlyAfterTwoMinutesOfNormal() {
        let f = Fixture(Self.shortCooldown)
        f.memory(Self.warning, from: 0, through: 300)
        f.memory(Self.normal, from: 310, through: 420)
        f.memory(Self.warning, from: 430, through: 1_500)
        XCTAssertEqual(f.kinds.count, 1, "110 s of Normal is not two minutes")

        let g = Fixture(Self.shortCooldown)
        g.memory(Self.warning, from: 0, through: 300)
        g.memory(Self.normal, from: 310, through: 430)
        g.memory(Self.warning, from: 440, through: 730)
        XCTAssertEqual(g.kinds.count, 1, "Ready again after 120 s of Normal; the new wait started at 440")
        g.memory(Self.warning, at: 740)
        XCTAssertEqual(g.kinds.count, 2)
    }

    func testPressureDuringRecoveryRestartsTheTwoMinutes() {
        let f = Fixture(Self.shortCooldown)
        f.memory(Self.warning, from: 0, through: 300)
        f.memory(Self.normal, from: 310, through: 400)
        f.memory(Self.warning, at: 410)
        f.memory(Self.normal, from: 420, through: 530)
        f.memory(Self.warning, from: 540, through: 1_200)
        XCTAssertEqual(f.kinds.count, 1, "The Warning at 410 restarted the recovery; 420–530 is 110 s")

        let g = Fixture(Self.shortCooldown)
        g.memory(Self.warning, from: 0, through: 300)
        g.memory(Self.normal, from: 310, through: 400)
        g.memory(Self.warning, at: 410)
        g.memory(Self.normal, from: 420, through: 540)
        g.memory(Self.warning, from: 550, through: 850)
        XCTAssertEqual(g.kinds.count, 2, "420–540 is 120 s of Normal")
    }

    func testAMissingReadingGapOrWakeDuringRecoveryRestartsIt() {
        let cases: [(String, (Fixture) -> Void)] = [
            ("missing", { $0.memory(Self.normal, from: 310, through: 380); $0.memory(nil, at: 390); $0.memory(Self.normal, from: 400, through: 510) }),
            ("stale", { $0.memory(Self.normal, from: 310, through: 380); $0.memory(nil, at: 380); $0.memory(Self.normal, from: 390, through: 500) }),
            ("gap", { $0.memory(Self.normal, from: 310, through: 380); $0.memory(Self.normal, from: 420, through: 530) }),
            ("wake", { $0.memory(Self.normal, from: 310, through: 380); $0.engine.wake(at: 385); $0.memory(Self.normal, from: 390, through: 500) }),
        ]
        for (name, recovery) in cases {
            let f = Fixture(Self.shortCooldown)
            f.memory(Self.warning, from: 0, through: 300)
            recovery(f)
            f.memory(Self.warning, from: 530, through: 1_500)
            XCTAssertEqual(f.kinds.count, 1, "\(name): less than 120 s of Normal since the break")
        }
    }

    func testTheCooldownStillHoldsAfterRecovery() {
        let f = Fixture()
        f.memory(Self.warning, from: 0, through: 300)
        f.memory(Self.normal, from: 310, through: 430)
        f.memory(Self.warning, from: 440, through: 2_090)
        XCTAssertEqual(f.kinds.count, 1, "Ready again, but inside the 30-minute cooldown after 300")
        f.memory(Self.warning, at: 2_100)
        XCTAssertEqual(f.kinds.count, 2, "The cooldown has ended and the pressure has held for five minutes")
    }

    func testMutedOrUnpermittedConsumesTheEpisode() {
        let f = Fixture(Self.shortCooldown)
        f.engine.mute(until: f.date.addingTimeInterval(3_600))
        f.memory(Self.warning, from: 0, through: 300)
        XCTAssertEqual(f.kinds, [])
        XCTAssertEqual(f.engine.last(.memoryPressure)?.outcome, .muted)
        f.engine.unmute()
        f.memory(Self.warning, from: 310, through: 1_000)
        XCTAssertEqual(f.kinds, [], "No saved-up alert when muting ends")
        f.memory(Self.normal, from: 1_010, through: 1_130)
        f.memory(Self.warning, from: 1_140, through: 1_440)
        XCTAssertEqual(f.kinds, [.memoryPressure], "A new episode after recovery fires")

        // B10: handed out whatever the permission; nothing showed, so the record says so.
        let g = Fixture(Self.shortCooldown)
        g.engine.permission = .denied
        g.sink.report = .notPermitted
        g.memory(Self.warning, from: 0, through: 300)
        XCTAssertEqual(g.engine.last(.memoryPressure)?.outcome, .notPermitted)
        g.engine.permission = .authorized
        g.memory(Self.warning, from: 310, through: 1_000)
        XCTAssertEqual(g.kinds, [.memoryPressure], "Granting permission later releases no burst")
    }

    // MARK: - Swap growth

    func testTheValueIsHowMuchSwapGrewDuringTheWait() throws {
        let f = Fixture()
        f.memory(Self.warning, swap: 1_000_000_000, at: 0)
        f.memory(Self.warning, swap: 2_000_000_000, from: 10, through: 290)
        f.memory(Self.warning, swap: 3_400_000_000, at: 300)
        let event = try XCTUnwrap(f.sink.events.first)
        XCTAssertEqual(try XCTUnwrap(event.value), 2_400_000_000, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(f.engine.last(.memoryPressure)?.value), 2_400_000_000, accuracy: 0.5)
    }

    func testGrowthCountsFromTheReadingThatStartedThisWait() throws {
        let f = Fixture()
        f.memory(Self.warning, swap: 5_000_000_000, from: 0, through: 100)
        f.memory(nil, swap: 5_000_000_000, at: 110)
        f.memory(Self.warning, swap: 1_000_000_000, at: 120)
        f.memory(Self.warning, swap: 1_500_000_000, from: 130, through: 410)
        f.memory(Self.warning, swap: 2_000_000_000, at: 420)
        let event = try XCTUnwrap(f.sink.events.first)
        XCTAssertEqual(try XCTUnwrap(event.value), 1_000_000_000, accuracy: 0.5, "From 120, where the wait restarted")
    }

    func testUnknownSwapGivesNoGrowth() {
        let start = Fixture()
        start.memory(Self.warning, swap: nil, at: 0)
        start.memory(Self.warning, swap: 2_000_000_000, from: 10, through: 300)
        XCTAssertEqual(start.kinds, [.memoryPressure], "Unknown swap never stops the alert")
        XCTAssertNil(start.sink.events.first?.value, "Unknown at the start")

        let end = Fixture()
        end.memory(Self.warning, swap: 1_000_000_000, from: 0, through: 290)
        end.memory(Self.warning, swap: nil, at: 300)
        XCTAssertEqual(end.kinds, [.memoryPressure])
        XCTAssertNil(end.sink.events.first?.value, "Unknown at the alert")
    }

    func testSwapThatShrankCountsAsNoGrowth() {
        let f = Fixture()
        f.memory(Self.warning, swap: 3_000_000_000, at: 0)
        f.memory(Self.warning, swap: 1_000_000_000, from: 10, through: 300)
        XCTAssertEqual(f.kinds, [.memoryPressure])
        XCTAssertEqual(f.sink.events.first?.value, 0, "Negative growth is shown as none")
    }
}

import XCTest
@testable import BatteryBarCore

/// Issue #379: the Battery Warm While Charging rule. A fake clock, synthetic
/// battery temperatures and charging states, and a fake sink; nothing here
/// reads the Mac's sensors or battery, or posts a notification.
final class BatteryWarmAlertTests: XCTestCase {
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
        /// The sensors are read every 5 s.
        static let interval = 5.0
        init(_ configure: (inout AlertSettings) -> Void = { $0.batteryWarm.enabled = true }) {
            sink.engine = engine
            var settings = AlertSettings()
            configure(&settings)
            XCTAssertTrue(engine.apply(settings))
            engine.permission = .authorized
        }
        func warm(_ celsius: Double?, charging: Bool? = true, at time: Double, interval: Double = Fixture.interval) {
            engine.observe(.batteryWarm(celsius: celsius, charging: charging), capturedAt: time, interval: interval)
        }
        /// One reading every `interval` seconds (five by default) from `start` through `end`.
        func warm(_ celsius: Double?, charging: Bool? = true, from start: Double, through end: Double,
                  interval: Double = Fixture.interval) {
            for t in stride(from: start, through: end, by: interval) { warm(celsius, charging: charging, at: t, interval: interval) }
        }
        func toggle() {
            var settings = engine.settings
            settings.batteryWarm.enabled = false
            XCTAssertTrue(engine.apply(settings))
            settings.batteryWarm.enabled = true
            XCTAssertTrue(engine.apply(settings))
        }
        var kinds: [AlertKind] { sink.events.map(\.kind) }
    }
    /// A short cooldown, so re-arming can be seen apart from the cooldown.
    private static func shortCooldown(_ s: inout AlertSettings) { s.batteryWarm.enabled = true; s.cooldown = 60 }
    private static let hot = 41.0, cool = 37.0

    // MARK: - Settings

    func testTheRuleStartsOffAt40DegreesForTwoMinutesApartFromHeat() {
        let settings = AlertSettings()
        XCTAssertEqual(settings.batteryWarm, AlertRule(enabled: false, threshold: 40, reset: 38, dwell: 120))
        XCTAssertEqual(settings.heat, AlertRule(enabled: false, threshold: 90, reset: 85, dwell: 120), "The CPU rule is unchanged")
        XCTAssertTrue(settings.isValid)
        XCTAssertEqual(AlertKind.allCases.filter { settings[$0].enabled }, [.chargerConnected], "Only the glow-only charger rule starts on (B10)")
        XCTAssertEqual(AlertKind.batteryWarm.rawValue, "batteryWarm")
        XCTAssertEqual(AlertKind.allCases.firstIndex(of: .batteryWarm), 7, "Added after the first seven, so earlier orderings stay")
        XCTAssertEqual(AlertKind.allCases.last, .chargerConnected, "B10 added last")
        XCTAssertNotEqual(AlertKind.batteryWarm, .heat)
    }

    func testOnlyTheFixedValuesAreValid() {
        let invalid: [(String, (inout AlertRule) -> Void)] = [
            ("threshold 41", { $0.threshold = 41 }), ("threshold 39", { $0.threshold = 39 }), ("threshold 90", { $0.threshold = 90 }),
            ("reset 37", { $0.reset = 37 }), ("reset 39", { $0.reset = 39 }), ("reset 40", { $0.reset = 40 }),
            ("dwell 60", { $0.dwell = 60 }), ("dwell 300", { $0.dwell = 300 }), ("dwell 0", { $0.dwell = 0 }),
        ]
        for (name, change) in invalid {
            var settings = AlertSettings()
            change(&settings.batteryWarm)
            XCTAssertFalse(settings.isValid, name)
            settings.batteryWarm.enabled = true
            XCTAssertFalse(settings.isValid, "\(name), on")
        }
        var on = AlertSettings()
        on.batteryWarm.enabled = true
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
        old.lowBattery.enabled = true
        old.busyApp.enabled = true
        old.memoryPressure.enabled = true
        old.cooldown = 600
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "batteryWarm")
        let memory = Memory()
        memory.data = try JSONSerialization.data(withJSONObject: object)
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        XCTAssertEqual(store.settings.heat, old.heat, "The owner's heat rule is kept")
        XCTAssertTrue(store.settings.lowBattery.enabled)
        XCTAssertTrue(store.settings.busyApp.enabled)
        XCTAssertTrue(store.settings.memoryPressure.enabled)
        XCTAssertEqual(store.settings.cooldown, 600)
        XCTAssertEqual(store.settings.batteryWarm, AlertSettings().batteryWarm, "The new rule is added, off")
        XCTAssertFalse(store.readOnly)
    }

    func testTheRuleIsSavedAndReopened() throws {
        let memory = Memory()
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        var on = AlertSettings()
        on.batteryWarm.enabled = true
        try store.save(on)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(memory.data)) as? [String: Any])
        XCTAssertNotNil(object["batteryWarm"], "Written under its own key")
        let reopened = AlertSettingsStore(persistence: memory)
        reopened.open()
        XCTAssertTrue(reopened.settings.batteryWarm.enabled, "Still on after reopening")
        XCTAssertEqual(reopened.settings, on)
    }

    func testSavedValuesOtherThanTheFixedOnesAreNotUsed() throws {
        var saved = AlertSettings()
        saved.heat.enabled = true
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        // A hand-edited file with a limit the page never offers.
        object["batteryWarm"] = ["enabled": true, "threshold": 45.0, "reset": 38.0, "dwell": 120.0]
        let memory = Memory()
        memory.data = try JSONSerialization.data(withJSONObject: object)
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        XCTAssertEqual(store.settings, AlertSettings(), "Invalid saved settings start with every rule off, heat too")
    }

    // MARK: - Firing: strictly above 40 °C for two minutes while charging

    func testFiresAfterTwoMinutesAbove40WhileChargingButNotAt119Seconds() throws {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 115)
        f.warm(Self.hot, at: 119)
        XCTAssertEqual(f.kinds, [], "119 s is under two minutes")
        f.warm(42.5, at: 120)
        XCTAssertEqual(f.kinds, [.batteryWarm], "Above 40 °C while charging for the full 120 s")
        let event = try XCTUnwrap(f.sink.events.first)
        XCTAssertEqual(try XCTUnwrap(event.value), 42.5, accuracy: 1e-9, "The value is the battery temperature at the alert")
        XCTAssertNil(event.subject)
        XCTAssertEqual(event.rule, f.engine.settings.batteryWarm)
        XCTAssertEqual(f.engine.last(.batteryWarm)?.outcome, .sent)
        XCTAssertEqual(try XCTUnwrap(f.engine.last(.batteryWarm)?.value), 42.5, accuracy: 1e-9)
    }

    func testExactly40NeverFires() {
        let f = Fixture()
        f.warm(40, from: 0, through: 3_600)
        XCTAssertEqual(f.kinds, [], "Strictly above 40 °C")
        XCTAssertNil(f.engine.last(.batteryWarm))

        let g = Fixture()
        g.warm(40.01, from: 0, through: 120)
        XCTAssertEqual(g.kinds, [.batteryWarm], "Just above 40 °C counts")
    }

    func testAReadingAt40OrBelowRestartsTheWait() {
        for low in [40.0, 39.0, Self.cool] {
            let f = Fixture()
            f.warm(Self.hot, from: 0, through: 100)
            f.warm(low, at: 105)
            f.warm(Self.hot, from: 110, through: 225)
            XCTAssertEqual(f.kinds, [], "\(low): the wait counts again from 110")
            f.warm(Self.hot, at: 230)
            XCTAssertEqual(f.kinds, [.batteryWarm], "\(low)")
        }
    }

    // MARK: - Only while actually charging, with a real reading

    func testNotChargingOrUnknownChargingNeverCounts() {
        for charging in [false, nil] as [Bool?] {
            let f = Fixture()
            f.warm(Self.hot, charging: charging, from: 0, through: 3_600)
            XCTAssertEqual(f.kinds, [], "\(String(describing: charging)): only charging counts")
            XCTAssertNil(f.engine.last(.batteryWarm))
        }
    }

    func testChargingStoppingOrUnknownRestartsTheWait() {
        for charging in [false, nil] as [Bool?] {
            let f = Fixture()
            f.warm(Self.hot, from: 0, through: 115)
            f.warm(Self.hot, charging: charging, at: 119)
            f.warm(Self.hot, from: 120, through: 235)
            XCTAssertEqual(f.kinds, [], "\(String(describing: charging)): no alert at 120; the wait counts again from 120")
            f.warm(Self.hot, at: 240)
            XCTAssertEqual(f.kinds, [.batteryWarm], "\(String(describing: charging))")
        }
    }

    func testAMissingOrNonFiniteTemperatureRestartsTheWait() {
        for missing in [nil, .nan, .infinity] as [Double?] {
            let f = Fixture()
            f.warm(Self.hot, from: 0, through: 100)
            f.warm(missing, at: 105)
            f.warm(Self.hot, from: 110, through: 225)
            XCTAssertEqual(f.kinds, [], "\(String(describing: missing)): the wait counts again from 110")
            f.warm(Self.hot, at: 230)
            XCTAssertEqual(f.kinds, [.batteryWarm], "\(String(describing: missing))")
        }
    }

    func testAStaleRepeatRestartsTheWait() {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 100)
        f.warm(nil, at: 100)
        f.warm(Self.hot, from: 105, through: 220)
        XCTAssertEqual(f.kinds, [], "The reading at 100 went stale; the wait restarted at 105")
        f.warm(Self.hot, at: 225)
        XCTAssertEqual(f.kinds, [.batteryWarm])
    }

    func testAGapOverThirtySecondsRestartsTheWait() {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 100)
        f.warm(Self.hot, from: 131, through: 246)
        XCTAssertEqual(f.kinds, [], "31 s without a reading: the wait restarted at 131")
        f.warm(Self.hot, at: 251)
        XCTAssertEqual(f.kinds, [.batteryWarm])
    }

    func testSlippedReadingsKeepTheWait() {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 50)
        f.warm(Self.hot, from: 60, through: 90)
        f.warm(Self.hot, at: 115)
        XCTAssertEqual(f.kinds, [], "Under two minutes")
        f.warm(Self.hot, at: 120)
        XCTAssertEqual(f.kinds, [.batteryWarm], "A 10 s and a 25 s slip at a 5 s interval are not gaps")

        let exact = Fixture()
        exact.warm(Self.hot, from: 0, through: 50)
        exact.warm(Self.hot, from: 80, through: 120)
        XCTAssertEqual(exact.kinds, [.batteryWarm], "Readings 30 s apart still count as continuous")
    }

    func testOlderOrRepeatedReadingsAreIgnored() {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 100)
        f.warm(Self.cool, at: 50)
        f.warm(Self.cool, at: 100)
        f.warm(Self.hot, from: 105, through: 120)
        XCTAssertEqual(f.kinds, [.batteryWarm], "Old or repeated readings neither restart nor count")
    }

    func testWakeRestartsTheWaitAndDropsEarlierReadings() {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 100)
        f.engine.wake(at: 102)
        f.warm(Self.hot, at: 101)
        f.warm(Self.hot, from: 105, through: 220)
        XCTAssertEqual(f.kinds, [], "Only readings after waking count")
        f.warm(Self.hot, at: 225)
        XCTAssertEqual(f.kinds, [.batteryWarm])
    }

    func testOffSendsNothing() {
        let f = Fixture { _ in }
        f.warm(60, from: 0, through: 3_600)
        XCTAssertEqual(f.kinds, [])
        XCTAssertNil(f.engine.last(.batteryWarm))
    }

    // MARK: - Apart from the CPU heat rule

    func testItsReadingsFireOnlyItAndNotHeat() {
        let f = Fixture { $0.batteryWarm.enabled = true; $0.heat.enabled = true }
        f.warm(95, from: 0, through: 120)
        XCTAssertEqual(f.kinds, [.batteryWarm], "A 95 °C battery is not a hot CPU")
        XCTAssertNil(f.engine.last(.heat))
    }

    func testHeatReadingsNeverFireIt() {
        let f = Fixture { $0.batteryWarm.enabled = true; $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 600, by: 5) { f.engine.observe(.cpuTemperature(95), capturedAt: t, interval: 5) }
        XCTAssertEqual(f.kinds, [.heat], "A hot CPU is not a warm battery")
        XCTAssertNil(f.engine.last(.batteryWarm))
    }

    func testHeatReadingsDoNotBreakItsWait() {
        let f = Fixture { $0.batteryWarm.enabled = true; $0.heat.enabled = true }
        for t in stride(from: 0.0, through: 120, by: 5) {
            f.engine.observe(.cpuTemperature(50), capturedAt: t, interval: 5)
            f.warm(Self.hot, at: t)
        }
        XCTAssertEqual(f.kinds, [.batteryWarm], "Cool CPU readings at the same times leave the battery's wait alone")
    }

    // MARK: - Once per episode, ready again below 38 °C while charging

    func testOneAlertPerEpisodeEvenAfterTheCooldown() {
        let f = Fixture(Self.shortCooldown)
        f.warm(Self.hot, from: 0, through: 120)
        XCTAssertEqual(f.kinds, [.batteryWarm])
        f.warm(39, from: 125, through: 200)
        f.warm(Self.hot, from: 205, through: 5_000)
        XCTAssertEqual(f.kinds, [.batteryWarm], "Still warm, or only down to 39 °C, is the same episode")
    }

    func testReadyAgainOnlyBelow38() {
        let f = Fixture(Self.shortCooldown)
        f.warm(Self.hot, from: 0, through: 120)
        f.warm(38, at: 125)
        f.warm(Self.hot, from: 130, through: 1_000)
        XCTAssertEqual(f.kinds.count, 1, "Exactly 38 °C is not below the reset")

        let g = Fixture(Self.shortCooldown)
        g.warm(Self.hot, from: 0, through: 120)
        g.warm(37.9, at: 125)
        g.warm(Self.hot, from: 130, through: 245)
        XCTAssertEqual(g.kinds.count, 1, "Ready again at 125; the new wait started at 130")
        g.warm(Self.hot, at: 250)
        XCTAssertEqual(g.kinds.count, 2)
    }

    func testMissingDataOrNotChargingNeverReArms() {
        let breaks: [(String, Double?, Bool?)] = [
            ("cool, not charging", Self.cool, false), ("cool, charging unknown", Self.cool, nil),
            ("temperature unknown", nil, true), ("temperature not finite", .nan, true),
        ]
        for (name, celsius, charging) in breaks {
            let f = Fixture(Self.shortCooldown)
            f.warm(Self.hot, from: 0, through: 120)
            f.warm(celsius, charging: charging, from: 125, through: 300)
            f.warm(Self.hot, from: 305, through: 1_500)
            XCTAssertEqual(f.kinds.count, 1, "\(name): not a reading that re-arms")
        }
    }

    func testTheCooldownStillHoldsAfterReArming() {
        let f = Fixture()
        f.warm(Self.hot, from: 0, through: 120)
        f.warm(Self.cool, at: 125)
        f.warm(Self.hot, from: 130, through: 1_915)
        XCTAssertEqual(f.kinds.count, 1, "Ready again, but inside the 30-minute cooldown after 120")
        f.warm(Self.hot, at: 1_920)
        XCTAssertEqual(f.kinds.count, 2, "The cooldown has ended and the battery has stayed warm for two minutes")
    }

    func testTurningTheRuleOffAndOnSkipsNeitherTheResetNorTheCooldown() {
        let f = Fixture(Self.shortCooldown)
        f.warm(Self.hot, from: 0, through: 120)
        f.toggle()
        f.warm(Self.hot, from: 125, through: 1_000)
        XCTAssertEqual(f.kinds.count, 1, "Toggling the rule does not re-arm it")

        let g = Fixture()
        g.warm(Self.hot, from: 0, through: 120)
        g.warm(Self.cool, at: 125)
        g.toggle()
        g.warm(Self.hot, from: 130, through: 1_915)
        XCTAssertEqual(g.kinds.count, 1, "Toggling the rule does not end the cooldown")
        g.warm(Self.hot, at: 1_920)
        XCTAssertEqual(g.kinds.count, 2)
    }

    func testMutedOrUnpermittedConsumesTheEpisode() {
        let f = Fixture(Self.shortCooldown)
        f.engine.mute(until: f.date.addingTimeInterval(3_600))
        f.warm(Self.hot, from: 0, through: 120)
        XCTAssertEqual(f.kinds, [])
        XCTAssertEqual(f.engine.last(.batteryWarm)?.outcome, .muted)
        f.engine.unmute()
        f.warm(Self.hot, from: 125, through: 1_000)
        XCTAssertEqual(f.kinds, [], "No saved-up alert when muting ends")
        f.warm(Self.cool, at: 1_005)
        f.warm(Self.hot, from: 1_010, through: 1_130)
        XCTAssertEqual(f.kinds, [.batteryWarm], "A new episode after cooling down fires")

        // B10: handed out whatever the permission; nothing showed, so the record says so.
        let g = Fixture(Self.shortCooldown)
        g.engine.permission = .denied
        g.sink.report = .notPermitted
        g.warm(Self.hot, from: 0, through: 120)
        XCTAssertEqual(g.kinds, [.batteryWarm])
        XCTAssertEqual(g.engine.last(.batteryWarm)?.outcome, .notPermitted)
        g.engine.permission = .authorized
        g.warm(Self.hot, from: 125, through: 1_000)
        XCTAssertEqual(g.kinds, [.batteryWarm], "Granting permission later releases no burst")
    }
}

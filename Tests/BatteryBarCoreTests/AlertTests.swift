import XCTest
@testable import BatteryBarCore

/// US4 alert rules with a fake clock, fake readings and a fake notification sink.
/// Nothing here posts a real notification or reads live data.
final class AlertTests: XCTestCase {
    private final class Sink: AlertSink {
        var events: [AlertEvent] = []
        /// Reports each delivery as sent from inside `deliver`, as a synchronous sink would.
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
        static let interval = 100.0
        init(_ configure: (inout AlertSettings) -> Void = { _ in }) {
            sink.engine = engine
            var settings = AlertSettings()
            configure(&settings)
            XCTAssertTrue(engine.apply(settings))
            engine.permission = .authorized
        }
        var kinds: [AlertKind] { sink.events.map(\.kind) }
        func heat(_ value: Double?, at time: Double) { engine.observe(.cpuTemperature(value), capturedAt: time, interval: Self.interval) }
        func battery(_ percent: Double?, charger: Bool?, at time: Double) {
            engine.observe(.battery(percent: percent, onCharger: charger), capturedAt: time, interval: Self.interval)
        }
        func disk(_ bytes: Double?, at time: Double) { engine.observe(.freeSpace(bytes), capturedAt: time, interval: Self.interval) }
        func advance(_ seconds: Double) { date = date.addingTimeInterval(seconds) }
    }
    private static func heatOn(_ s: inout AlertSettings) { s.heat.enabled = true }
    private static func chargersOn(_ s: inout AlertSettings) { s.chargerDisconnected.enabled = true; s.chargerConnected.enabled = true }

    // MARK: - Criterion 1: a short crossing does not fire

    func testShortHeatCrossingDoesNotFireUntilTheWholeWaitPasses() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(95, at: 60)
        f.heat(80, at: 90)
        f.heat(95, at: 100); f.heat(95, at: 200)
        XCTAssertEqual(f.kinds, [], "The wait restarts when the value drops back; 100 s is less than 2 minutes")
        f.heat(95, at: 220)
        XCTAssertEqual(f.kinds, [.heat], "Above 90 °C for the full 2 minutes")
        XCTAssertEqual(f.sink.events.first?.value, 95)
        XCTAssertEqual(f.engine.last(.heat), AlertRecord(at: f.date, outcome: .sent, value: 95))
    }

    func testDiskAndBatteryFireOnlyStrictlyPastTheirThresholdForTheWait() {
        let f = Fixture { $0.diskSpace.enabled = true; $0.lowBattery.enabled = true }
        f.disk(10_000_000_000, at: 0); f.disk(10_000_000_000, at: 100)
        f.battery(20, charger: false, at: 0); f.battery(20, charger: false, at: 100)
        XCTAssertEqual(f.kinds, [], "Exactly 10 GB or 20% is not under the threshold")
        f.disk(9_000_000_000, at: 110); f.battery(19, charger: false, at: 110)
        f.disk(9_000_000_000, at: 150); f.battery(19, charger: false, at: 150)
        XCTAssertEqual(f.kinds, [], "40 s is shorter than the 60 s wait")
        f.disk(8_500_000_000, at: 170); f.battery(18, charger: false, at: 170)
        XCTAssertEqual(Set(f.kinds), [.diskSpace, .lowBattery])
        XCTAssertEqual(f.sink.events.first { $0.kind == .diskSpace }?.value, 8_500_000_000)
        XCTAssertEqual(f.sink.events.first { $0.kind == .lowBattery }?.value, 18)
    }

    func testChangingSettingsAfterAnAlertStillNeedsTheResetPoint() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(95, at: 120)
        var changed = f.engine.settings
        changed.heat.dwell = 60
        XCTAssertTrue(f.engine.apply(changed))
        changed.heat.enabled = false
        XCTAssertTrue(f.engine.apply(changed))
        changed.heat.enabled = true
        XCTAssertTrue(f.engine.apply(changed))
        for t in stride(from: 130.0, through: 2_500, by: 50) { f.heat(95, at: t) }
        XCTAssertEqual(f.kinds, [.heat], "Editing or toggling the rule does not skip the reset point")
        f.heat(84, at: 2_510); f.heat(95, at: 2_520); f.heat(95, at: 2_580)
        XCTAssertEqual(f.kinds, [.heat, .heat])
    }

    func testCooldownFollowsReadingTimeNotTheWallClock() {
        // Low Battery, since the charger rules have no cooldown (B10, FR-007a).
        let f = Fixture { $0.lowBattery.enabled = true }
        f.battery(10, charger: false, at: 0); f.battery(10, charger: false, at: 60)
        f.battery(30, charger: false, at: 70)
        f.advance(-86_400)
        f.battery(10, charger: false, at: 80); f.battery(10, charger: false, at: 140)
        XCTAssertEqual(f.kinds.count, 1, "Setting the clock back does not end the cooldown")
        f.advance(2 * 86_400)
        for t in stride(from: 200.0, through: 1_800, by: 100) { f.battery(10, charger: false, at: t) }
        XCTAssertEqual(f.kinds.count, 1, "Setting the clock forward does not end it either")
        f.battery(10, charger: false, at: 1_900)
        XCTAssertEqual(f.kinds.count, 2, "1,800 s of reading time after the first alert")
    }

    func testOnlyEnabledRulesFire() {
        let f = Fixture { $0.chargerDisconnected.enabled = true }
        f.battery(5, charger: true, at: 0); f.battery(5, charger: true, at: 500)
        f.heat(105, at: 0); f.heat(105, at: 500)
        f.disk(1, at: 0); f.disk(1, at: 500)
        XCTAssertEqual(f.kinds, [], "Battery, heat and disk rules are off")
        XCTAssertNil(f.engine.last(.lowBattery))
    }

    func testChangingARuleRestartsItsWait() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(95, at: 100)
        var changed = f.engine.settings
        changed.heat.threshold = 92
        XCTAssertTrue(f.engine.apply(changed))
        f.heat(95, at: 130)
        XCTAssertEqual(f.kinds, [], "Readings before the change no longer count")
        f.heat(95, at: 249)
        XCTAssertEqual(f.kinds, [])
        f.heat(95, at: 250)
        XCTAssertEqual(f.kinds, [.heat])
        XCTAssertEqual(f.sink.events.first?.rule.threshold, 92)
    }

    // MARK: - Criterion 2: no repeated alerts

    func testFiresOnceAndIsReadyAgainOnlyBelowTheResetPoint() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(95, at: 120)
        XCTAssertEqual(f.kinds, [.heat])
        for t in stride(from: 130.0, through: 2_100, by: 50) { f.heat(95, at: t) }
        XCTAssertEqual(f.kinds, [.heat], "Still hot is the same crossing, even after the cooldown")
        f.heat(87, at: 2_110)
        for t in stride(from: 2_120.0, through: 2_400, by: 10) { f.heat(95, at: t) }
        XCTAssertEqual(f.kinds, [.heat], "87 °C is below 90 but not below the 85 °C reset point")
        f.heat(84, at: 2_410)
        f.heat(95, at: 2_420); f.heat(95, at: 2_540)
        XCTAssertEqual(f.kinds, [.heat, .heat], "Ready again after dropping below 85 °C")
    }

    func testCooldownHoldsASecondAlertEvenAfterAReset() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(95, at: 120)
        f.heat(80, at: 130)
        for t in stride(from: 140.0, through: 1_900, by: 50) { f.heat(95, at: t) }
        XCTAssertEqual(f.kinds, [.heat], "Up to 1,780 s after the alert is inside the 30-minute cooldown")
        f.heat(95, at: 1_920)
        XCTAssertEqual(f.kinds, [.heat, .heat], "The cooldown has ended and the crossing is still held")
    }

    func testMutedSendsNothingAndSavesNothingForLater() {
        let f = Fixture { $0.heat.enabled = true; $0.lowBattery.enabled = true }
        f.engine.mute(until: f.date.addingTimeInterval(3_600))
        XCTAssertTrue(f.engine.isMuted)
        f.heat(95, at: 0); f.heat(95, at: 120)
        f.battery(10, charger: false, at: 0); f.battery(10, charger: false, at: 60)
        XCTAssertEqual(f.kinds, [], "Nothing fires while muted")
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .muted)
        XCTAssertEqual(f.engine.last(.lowBattery)?.outcome, .muted)
        f.advance(3_601)
        XCTAssertFalse(f.engine.isMuted, "Muting lasts until its end time")
        f.heat(95, at: 200); f.heat(95, at: 400)
        f.battery(10, charger: false, at: 200); f.battery(10, charger: false, at: 400)
        XCTAssertEqual(f.kinds, [], "No saved-up alerts arrive when muting ends")
        f.heat(80, at: 410); f.heat(95, at: 420); f.heat(95, at: 540)
        XCTAssertEqual(f.kinds, [.heat], "A new crossing after the mute fires normally")
    }

    func testUnmuteEndsMutingEarly() {
        let f = Fixture(Self.heatOn)
        f.engine.mute(until: f.date.addingTimeInterval(3_600))
        f.engine.unmute()
        XCTAssertFalse(f.engine.isMuted)
        XCTAssertNil(f.engine.mutedUntil)
        f.heat(95, at: 0); f.heat(95, at: 120)
        XCTAssertEqual(f.kinds, [.heat])
    }

    // MARK: - Criterion 3: no fabricated alerts

    func testAGapInReadingsRestartsTheWait() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(95, at: 100)
        f.heat(95, at: 350)
        XCTAssertEqual(f.kinds, [], "250 s without a reading is more than two intervals: the wait restarts")
        f.heat(95, at: 400)
        XCTAssertEqual(f.kinds, [])
        f.heat(95, at: 470)
        XCTAssertEqual(f.kinds, [.heat], "120 s of readings since the gap")
    }

    func testAStaleRepeatOfTheLastReadingRestartsTheWait() {
        let f = Fixture { $0.heat.enabled = true; $0.chargerDisconnected.enabled = true }
        f.heat(95, at: 0); f.heat(95, at: 100)
        f.heat(nil, at: 100)
        f.heat(95, at: 110); f.heat(95, at: 200)
        XCTAssertEqual(f.kinds, [], "The reading at 100 went stale; the wait restarted at 110")
        f.heat(95, at: 230)
        XCTAssertEqual(f.kinds, [.heat])
        f.battery(80, charger: true, at: 300); f.battery(nil, charger: nil, at: 300); f.battery(80, charger: false, at: 330)
        XCTAssertEqual(f.kinds, [.heat], "A stale charger reading is not a baseline")
    }

    func testAMissingReadingNeverCountsTowardTheWait() {
        let f = Fixture(Self.heatOn)
        f.heat(95, at: 0); f.heat(nil, at: 60)
        f.heat(95, at: 100); f.heat(95, at: 200)
        XCTAssertEqual(f.kinds, [], "The wait restarts after the missing reading")
        f.heat(95, at: 220)
        XCTAssertEqual(f.kinds, [.heat])
    }

    func testRepeatedOrOlderReadingsAreIgnored() {
        let f = Fixture { $0.lowBattery.enabled = true }
        f.battery(10, charger: false, at: 100)
        f.battery(50, charger: false, at: 30)
        f.battery(10, charger: false, at: 100)
        f.battery(10, charger: false, at: 160)
        XCTAssertEqual(f.kinds, [.lowBattery], "The older 50% reading did not restart the wait")
    }

    func testWakeDropsEarlierReadingsAndReleasesNoBurst() {
        let f = Fixture { $0.heat.enabled = true; $0.diskSpace.enabled = true; $0.lowBattery.enabled = true }
        f.heat(95, at: 0); f.disk(1_000_000_000, at: 0); f.battery(10, charger: false, at: 0)
        f.heat(95, at: 50); f.disk(1_000_000_000, at: 50); f.battery(10, charger: false, at: 50)
        // Uptime does not advance during sleep: readings either side look close.
        f.engine.wake(at: 55)
        f.heat(95, at: 54); f.disk(1_000_000_000, at: 54); f.battery(10, charger: false, at: 54)
        f.heat(95, at: 125); f.disk(1_000_000_000, at: 100); f.battery(10, charger: false, at: 100)
        XCTAssertEqual(f.kinds, [], "Readings from before the sleep do not count; each wait starts after waking")
        f.disk(1_000_000_000, at: 160); f.battery(10, charger: false, at: 160)
        XCTAssertEqual(Set(f.kinds), [.diskSpace, .lowBattery], "60 s of readings after waking")
        f.heat(95, at: 245)
        XCTAssertEqual(f.kinds.filter { $0 == .heat }.count, 1)
    }

    func testChargerAlertNeedsAnObservedDisconnect() {
        let f = Fixture { $0.chargerDisconnected.enabled = true; $0.chargerConnected.enabled = false }
        f.battery(80, charger: false, at: 0)
        XCTAssertEqual(f.kinds, [], "Already on battery when watching starts is not a disconnect")
        f.battery(80, charger: true, at: 30); f.battery(80, charger: false, at: 60)
        XCTAssertEqual(f.kinds, [.chargerDisconnected])
        XCTAssertNil(f.sink.events.first?.value)
        f.battery(80, charger: false, at: 90)
        XCTAssertEqual(f.kinds.count, 1, "Staying on battery is the same disconnect")

        f.battery(80, charger: true, at: 2_000); f.battery(80, charger: nil, at: 2_030); f.battery(80, charger: false, at: 2_060)
        XCTAssertEqual(f.kinds.count, 1, "A missing reading between charger and battery is not an observed disconnect")
        f.battery(80, charger: true, at: 2_090)
        f.engine.wake(at: 2_100)
        f.battery(80, charger: false, at: 2_110)
        XCTAssertEqual(f.kinds.count, 1, "Unplugged during sleep: the first reading after waking is only a baseline")
        f.battery(80, charger: true, at: 2_140); f.battery(80, charger: true, at: 2_300); f.battery(80, charger: false, at: 2_510)
        XCTAssertEqual(f.kinds.count, 1, "A gap of more than two reading intervals is not an observed disconnect")
        f.battery(80, charger: true, at: 2_530); f.battery(80, charger: false, at: 2_560)
        XCTAssertEqual(f.kinds.count, 2)
    }

    /// B10 owner decision Q5 (FR-007a): the charger rules fire only on a real switch, so no
    /// cooldown holds them; every other rule keeps it.
    func testChargerRulesIgnoreTheCooldownButOtherRulesKeepIt() {
        let f = Fixture(Self.chargersOn)
        for start in [0.0, 60, 120] { f.battery(80, charger: true, at: start); f.battery(80, charger: false, at: start + 30) }
        XCTAssertEqual(f.kinds.filter { $0 == .chargerDisconnected }.count, 3, "Every unplug a minute apart")
        XCTAssertEqual(f.kinds.filter { $0 == .chargerConnected }.count, 2, "Every plug after the first reading")

        let g = Fixture { $0.lowBattery.enabled = true }
        g.battery(10, charger: false, at: 0); g.battery(10, charger: false, at: 60)
        g.battery(30, charger: false, at: 90)
        g.battery(10, charger: false, at: 120); g.battery(10, charger: false, at: 200)
        XCTAssertEqual(g.kinds, [.lowBattery], "Low Battery still waits for its cooldown")
    }

    func testNoBatteryNeverFires() {
        let f = Fixture { $0.lowBattery.enabled = true; $0.chargerDisconnected.enabled = true }
        for t in stride(from: 0.0, through: 600, by: 30) { f.battery(nil, charger: nil, at: t) }
        XCTAssertEqual(f.kinds, [])
        XCTAssertNil(f.engine.last(.lowBattery))
        XCTAssertNil(f.engine.last(.chargerDisconnected))
    }

    // MARK: - B10: charger connected (glow only)

    func testChargerConnectedFiresOnAnObservedSwitchToTheCharger() {
        let f = Fixture { $0.chargerConnected.enabled = true }
        f.battery(80, charger: false, at: 0); f.battery(80, charger: true, at: 30)
        XCTAssertEqual(f.kinds, [.chargerConnected])
        XCTAssertNil(f.sink.events.first?.value)
        f.battery(80, charger: true, at: 60)
        XCTAssertEqual(f.kinds.count, 1, "Staying on the charger is the same connect")
    }

    func testChargerConnectedNeedsTwoContinuousReadings() {
        let f = Fixture { $0.chargerConnected.enabled = true }
        f.battery(80, charger: true, at: 0)
        XCTAssertEqual(f.kinds, [], "Already on the charger when watching starts is not a connect")
        f.battery(80, charger: false, at: 30); f.battery(80, charger: nil, at: 60); f.battery(80, charger: true, at: 90)
        XCTAssertEqual(f.kinds, [], "A missing reading between battery and charger is not an observed connect")
        f.battery(80, charger: false, at: 120); f.battery(80, charger: true, at: 330)
        XCTAssertEqual(f.kinds, [], "A gap of more than two reading intervals is not an observed connect")
        f.battery(80, charger: false, at: 360)
        f.engine.wake(at: 370)
        f.battery(80, charger: true, at: 380)
        XCTAssertEqual(f.kinds, [], "Plugged in during sleep: the first reading after waking is only a baseline")
        f.battery(80, charger: false, at: 400); f.battery(80, charger: true, at: 430)
        XCTAssertEqual(f.kinds, [.chargerConnected])
    }

    func testBothChargerRulesFireFromOneReadingEachOnItsOwnRecord() throws {
        let f = Fixture(Self.chargersOn)
        f.sink.report = nil
        f.battery(80, charger: false, at: 0); f.battery(80, charger: true, at: 30); f.battery(80, charger: false, at: 60)
        XCTAssertEqual(f.kinds, [.chargerConnected, .chargerDisconnected])
        XCTAssertEqual(f.engine.last(.chargerConnected)?.outcome, .sending)
        XCTAssertEqual(f.engine.last(.chargerDisconnected)?.outcome, .sending)
        let connected = try XCTUnwrap(f.sink.events.first)
        f.engine.report(connected.id, .failed)
        XCTAssertEqual(f.engine.last(.chargerConnected)?.outcome, .failed)
        XCTAssertEqual(f.engine.last(.chargerDisconnected)?.outcome, .sending, "Each kind keeps its own record")

        let g = Fixture { $0.chargerDisconnected.enabled = true; $0.chargerConnected.enabled = false }
        g.battery(80, charger: false, at: 0); g.battery(80, charger: true, at: 30); g.battery(80, charger: false, at: 60)
        XCTAssertEqual(g.kinds, [.chargerDisconnected], "A rule turned off never fires")
    }

    // MARK: - Criterion 4: permission

    /// B10: the app decides what can show (a glow needs no permission), so the engine
    /// hands the alert out whatever the permission; the reported result is what counts.
    func testWithoutPermissionTheAlertIsStillHandedOutAndTheResultDecides() throws {
        for permission in [NotificationPermission.denied, .notDetermined, .unavailable] {
            let f = Fixture(Self.heatOn)
            f.engine.permission = permission
            f.sink.report = nil
            f.heat(95, at: 0); f.heat(95, at: 120)
            XCTAssertEqual(f.kinds, [.heat], "\(permission): handed out for the glow")
            XCTAssertEqual(f.engine.last(.heat)?.outcome, .sending, "\(permission)")
            let event = try XCTUnwrap(f.sink.events.first)
            f.engine.report(event.id, .notPermitted)
            XCTAssertEqual(f.engine.last(.heat)?.outcome, .notPermitted, "\(permission): nothing showed")
            f.engine.permission = .authorized
            f.heat(95, at: 130); f.heat(95, at: 300)
            XCTAssertEqual(f.kinds, [.heat], "\(permission): granting permission later releases no burst")
        }
    }

    func testAShownAlertKeepsTheCooldownWithoutPermission() {
        let f = Fixture(Self.heatOn)
        f.engine.permission = .denied
        f.heat(95, at: 0); f.heat(95, at: 120)
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .sent, "The glow showed")
        f.heat(80, at: 130); f.heat(95, at: 140); f.heat(95, at: 300)
        XCTAssertEqual(f.kinds, [.heat], "Reported sent, so the cooldown holds as for a notification")
    }

    func testMutedOrWithoutASinkNothingIsHandedOut() {
        let f = Fixture(Self.heatOn)
        f.engine.permission = .denied
        f.engine.mute(until: f.date.addingTimeInterval(3_600))
        f.heat(95, at: 0); f.heat(95, at: 120)
        XCTAssertEqual(f.kinds, [])
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .muted)

        var sink: Sink? = Sink()
        let engine = AlertEngine(sink: sink!, now: { Date(timeIntervalSince1970: 0) })
        sink = nil
        var settings = AlertSettings(); settings.heat.enabled = true
        XCTAssertTrue(engine.apply(settings))
        engine.observe(.cpuTemperature(95), capturedAt: 0, interval: Fixture.interval)
        engine.observe(.cpuTemperature(95), capturedAt: 120, interval: Fixture.interval)
        XCTAssertEqual(engine.last(.heat)?.outcome, .notPermitted, "With nothing to show it, the record says so")
    }

    func testTheDeliveryResultIsWhatTheRecordSays() {
        let f = Fixture(Self.heatOn)
        f.sink.report = nil
        f.heat(95, at: 0); f.heat(95, at: 120)
        let first = try! XCTUnwrap(f.sink.events.first)
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .sending, "Not called sent before macOS accepts it")
        f.engine.report(first.id, .failed)
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .failed)
        f.engine.report(first.id, .sent)
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .failed, "One answer per alert")
        f.heat(80, at: 130); f.heat(95, at: 140); f.heat(95, at: 260)
        XCTAssertEqual(f.kinds, [.heat, .heat], "Nothing was sent, so no cooldown holds the next crossing")
        guard f.sink.events.count == 2 else { return }
        let second = f.sink.events[1]
        XCTAssertNotEqual(second.id, first.id)
        f.engine.report(second.id, .notPermitted)
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .notPermitted)
        f.engine.report(999, .sent)
        XCTAssertEqual(f.engine.last(.heat)?.outcome, .notPermitted, "An unknown alert changes nothing")
    }

    // MARK: - Settings

    func testDefaultsAreValidAndOnlyTheGlowOnlyChargerRuleStartsOn() {
        let defaults = AlertSettings()
        XCTAssertTrue(defaults.isValid)
        XCTAssertEqual(AlertKind.allCases.filter { defaults[$0].enabled }, [.chargerConnected], "B10: on by default, glow only")
        XCTAssertTrue(defaults.anyEnabled)
        XCTAssertEqual(defaults.chargerConnected, AlertRule(enabled: true, threshold: 0, reset: 0, dwell: 0))
        XCTAssertEqual(defaults.glow, GlowSettings(enabled: true, strength: .medium, everyDisplay: true))
        XCTAssertEqual(defaults.heat, AlertRule(enabled: false, threshold: 90, reset: 85, dwell: 120))
        XCTAssertEqual(defaults.diskSpace, AlertRule(enabled: false, threshold: 10_000_000_000, reset: 12_000_000_000, dwell: 60))
        XCTAssertEqual(defaults.lowBattery, AlertRule(enabled: false, threshold: 20, reset: 25, dwell: 60))
        XCTAssertEqual(defaults.cooldown, 1_800)
    }

    func testInvalidSettingsAreRefusedAndChangeNothing() {
        let invalid: [(String, (inout AlertSettings) -> Void)] = [
            ("heat reset not below threshold", { $0.heat.reset = 90 }),
            ("heat threshold too high", { $0.heat.threshold = 140; $0.heat.reset = 130 }),
            ("disk reset not above threshold", { $0.diskSpace.reset = 9_000_000_000 }),
            ("disk threshold zero", { $0.diskSpace.threshold = 0 }),
            ("battery threshold too high", { $0.lowBattery.threshold = 60; $0.lowBattery.reset = 70 }),
            ("battery reset above 100", { $0.lowBattery.reset = 101 }),
            ("negative wait", { $0.lowBattery.dwell = -1 }),
            ("wait not finite", { $0.heat.dwell = .nan }),
            ("wait over an hour", { $0.heat.dwell = 3_601 }),
            ("charger with a threshold", { $0.chargerDisconnected.threshold = 5 }),
            ("charger connected with a threshold", { $0.chargerConnected.threshold = 5 }),
            ("charger connected with a reset", { $0.chargerConnected.reset = 1 }),
            ("charger connected with a wait", { $0.chargerConnected.dwell = 10 }),
            ("no cooldown", { $0.cooldown = 0 }),
            ("cooldown not finite", { $0.cooldown = .infinity }),
            ("newer version", { $0.version = 2 }),
        ]
        for (name, change) in invalid {
            var settings = AlertSettings()
            change(&settings)
            XCTAssertFalse(settings.isValid, name)
            let f = Fixture(Self.heatOn)
            let before = f.engine.settings
            settings.heat.enabled = true
            XCTAssertFalse(f.engine.apply(settings), name)
            XCTAssertEqual(f.engine.settings, before, name)
        }
    }

    private final class Storage: AlertSettingsPersistence {
        var data: Data?
        var failSave = false
        var saves = 0
        func load() throws -> Data? { data }
        func save(_ data: Data) throws {
            if failSave { throw AlertSettingsFailure.persistence }
            self.data = data; saves += 1
        }
    }

    func testStoreSavesAndReopensSettings() throws {
        let storage = Storage()
        let store = AlertSettingsStore(persistence: storage)
        store.open()
        XCTAssertEqual(store.settings, AlertSettings())
        XCTAssertEqual(storage.saves, 0, "Opening never writes")
        var changed = AlertSettings()
        changed.lowBattery.enabled = true; changed.lowBattery.threshold = 15; changed.lowBattery.reset = 30
        try store.save(changed)
        XCTAssertEqual(store.settings, changed)
        let reopened = AlertSettingsStore(persistence: storage)
        reopened.open()
        XCTAssertEqual(reopened.settings, changed)
    }

    func testStoreStartsAllOffWhenSavedSettingsAreUnreadable() throws {
        var badValues = AlertSettings()
        badValues.heat.enabled = true; badValues.heat.reset = 99
        for bytes in [Data("not json".utf8), try JSONEncoder().encode(badValues)] {
            let storage = Storage(); storage.data = bytes
            let store = AlertSettingsStore(persistence: storage)
            store.open()
            XCTAssertEqual(store.settings, AlertSettings())
            XCTAssertFalse(store.readOnly)
            XCTAssertEqual(storage.data, bytes, "Opening never rewrites")
            var changed = AlertSettings(); changed.heat.enabled = true
            try store.save(changed)
            XCTAssertEqual(store.settings, changed, "A new choice replaces the unreadable one")
        }
    }

    func testStoreKeepsNewerSettingsUntouched() throws {
        let storage = Storage()
        storage.data = Data(#"{"version":2,"something":"new"}"#.utf8)
        let store = AlertSettingsStore(persistence: storage)
        store.open()
        XCTAssertTrue(store.readOnly)
        XCTAssertEqual(store.settings, AlertSettings(), "All rules stay off")
        var changed = AlertSettings(); changed.heat.enabled = true
        XCTAssertThrowsError(try store.save(changed)) { XCTAssertEqual($0 as? AlertSettingsFailure, .unsupported) }
        XCTAssertEqual(storage.data, Data(#"{"version":2,"something":"new"}"#.utf8))
        XCTAssertEqual(store.settings, AlertSettings())
    }

    func testStoreRefusesInvalidSettingsAndFailedWrites() {
        let storage = Storage()
        let store = AlertSettingsStore(persistence: storage)
        store.open()
        var invalid = AlertSettings(); invalid.heat.reset = 95
        XCTAssertThrowsError(try store.save(invalid)) { XCTAssertEqual($0 as? AlertSettingsFailure, .invalid) }
        XCTAssertEqual(storage.saves, 0)
        storage.failSave = true
        var changed = AlertSettings(); changed.heat.enabled = true
        XCTAssertThrowsError(try store.save(changed)) { XCTAssertEqual($0 as? AlertSettingsFailure, .persistence) }
        XCTAssertEqual(store.settings, AlertSettings(), "A failed write keeps the previous settings")
    }

    func testOlderSettingsGainChargerConnectedOnAndTheGlowAtItsDefaults() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AlertSettings())) as? [String: Any])
        json.removeValue(forKey: "glow"); json.removeValue(forKey: "chargerConnected")
        var heat = try XCTUnwrap(json["heat"] as? [String: Any]); heat["enabled"] = true; json["heat"] = heat
        let storage = Storage(); storage.data = try JSONSerialization.data(withJSONObject: json)
        let store = AlertSettingsStore(persistence: storage)
        store.open()
        XCTAssertTrue(store.settings.heat.enabled, "Every saved rule is kept")
        XCTAssertTrue(store.settings.chargerConnected.enabled)
        XCTAssertEqual(store.settings.glow, GlowSettings())
        XCTAssertEqual(storage.saves, 0, "Opening never writes")
    }

    func testTheGlowSettingsAndChargerConnectedAreSavedAndReopened() throws {
        var settings = AlertSettings()
        settings.glow = GlowSettings(enabled: false, strength: .bold, everyDisplay: false)
        settings.chargerConnected.enabled = false
        let storage = Storage()
        let store = AlertSettingsStore(persistence: storage)
        store.open()
        try store.save(settings)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        XCTAssertEqual(saved["glow"] as? [String: AnyHashable], ["enabled": false, "strength": "bold", "everyDisplay": false])
        let reopened = AlertSettingsStore(persistence: storage)
        reopened.open()
        XCTAssertEqual(reopened.settings, settings)
    }

    func testAnUnknownGlowStrengthMakesTheSettingsUnreadable() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AlertSettings())) as? [String: Any])
        var heat = try XCTUnwrap(json["heat"] as? [String: Any]); heat["enabled"] = true; json["heat"] = heat
        json["glow"] = ["enabled": true, "strength": "loud", "everyDisplay": true]
        let storage = Storage(); storage.data = try JSONSerialization.data(withJSONObject: json)
        let store = AlertSettingsStore(persistence: storage)
        store.open()
        XCTAssertEqual(store.settings, AlertSettings(), "Unreadable: every rule as at first")
    }
}

import XCTest
@testable import BatteryBarCore

/// Issue #222: the Busy App rule. A fake clock, synthetic process lists and a
/// fake sink; nothing here reads real processes or posts a notification.
final class BusyAppAlertTests: XCTestCase {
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
        static let interval = 60.0
        init(_ configure: (inout AlertSettings) -> Void = { $0.busyApp.enabled = true }) {
            sink.engine = engine
            var settings = AlertSettings()
            configure(&settings)
            XCTAssertTrue(engine.apply(settings))
            engine.permission = .authorized
        }
        func see(_ uses: [ProcessUse]?, at time: Double) {
            engine.observe(.processes(uses), capturedAt: time, interval: Self.interval)
        }
        /// One reading a minute from `start` to `end`, each with these processes.
        func see(_ uses: [ProcessUse], from start: Double, to end: Double) {
            for t in stride(from: start, through: end, by: Self.interval) { see(uses, at: t) }
        }
        var subjects: [String?] { sink.events.map(\.subject) }
    }
    private static func app(_ name: String, _ percent: Double, id: String? = nil) -> ProcessUse {
        ProcessUse(id: id ?? name, name: name, percent: percent)
    }

    // MARK: - Settings

    func testTheRuleStartsOffAt80PercentFor10Minutes() {
        let settings = AlertSettings()
        XCTAssertEqual(settings.busyApp, AlertRule(enabled: false, threshold: 80, reset: 50, dwell: 600))
        XCTAssertTrue(settings.isValid)
        XCTAssertTrue(AlertKind.allCases.contains(.busyApp))
        for (threshold, reset, valid) in [(50.0, 20.0, true), (200, 170, true), (400, 370, true), (49, 20, false), (401, 371, false),
                                          (80, 80, false), (80, -1, false), (80, 90, false)] {
            var s = AlertSettings()
            s.busyApp.threshold = threshold; s.busyApp.reset = reset
            XCTAssertEqual(s.isValid, valid, "\(threshold)/\(reset)")
        }
    }

    final class Memory: AlertSettingsPersistence {
        var data: Data?
        func load() throws -> Data? { data }
        func save(_ data: Data) throws { self.data = data }
    }

    func testSettingsSavedBeforeTheRuleExistedKeepEveryRule() throws {
        var old = AlertSettings()
        old.heat = AlertRule(enabled: true, threshold: 85, reset: 80, dwell: 300)
        old.lowBattery.enabled = true
        // What an earlier Haris saved: no busyApp key at all.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "busyApp")
        let memory = Memory()
        memory.data = try JSONSerialization.data(withJSONObject: object)
        let store = AlertSettingsStore(persistence: memory)
        store.open()
        XCTAssertEqual(store.settings.heat, old.heat, "The owner's heat rule is kept")
        XCTAssertTrue(store.settings.lowBattery.enabled)
        XCTAssertEqual(store.settings.busyApp, AlertSettings().busyApp, "The new rule is added, off")
        XCTAssertFalse(store.readOnly)
    }

    // MARK: - Criterion 4: one app at a time

    func testAnAppAboveTheLimitForTheWholeWaitIsNamed() throws {
        let f = Fixture()
        f.see([Self.app("Quiet", 3), Self.app("SampleApp", 95)], from: 0, to: 540)
        XCTAssertTrue(f.sink.events.isEmpty, "Nine minutes is not ten")
        f.see([Self.app("Quiet", 3), Self.app("SampleApp", 95)], at: 600)
        let event = try XCTUnwrap(f.sink.events.first)
        XCTAssertEqual(event.kind, .busyApp)
        XCTAssertEqual(event.subject, "SampleApp")
        XCTAssertEqual(event.value, 95)
        XCTAssertEqual(f.engine.last(.busyApp)?.subject, "SampleApp", "The page names it")
        XCTAssertEqual(f.engine.last(.busyApp)?.outcome, .sent)
    }

    func testAnAppThatCalmsDownStartsItsWaitAgain() {
        let f = Fixture()
        f.see([Self.app("SampleApp", 95)], from: 0, to: 300)
        f.see([Self.app("SampleApp", 40)], at: 360)
        f.see([Self.app("SampleApp", 95)], from: 420, to: 960)
        XCTAssertTrue(f.sink.events.isEmpty, "Ten minutes counted again from 420")
        f.see([Self.app("SampleApp", 95)], at: 1_020)
        XCTAssertEqual(f.subjects, ["SampleApp"])
    }

    func testAnAppMissingFromAReadingCountsAsQuiet() {
        let f = Fixture()
        f.see([Self.app("SampleApp", 95)], from: 0, to: 300)
        f.see([Self.app("Other", 10)], at: 360)
        f.see([Self.app("SampleApp", 95)], from: 420, to: 960)
        XCTAssertTrue(f.sink.events.isEmpty)
    }

    func testTwoAppsAreWatchedApart() {
        let f = Fixture()
        f.see([Self.app("A", 95)], from: 0, to: 240)
        f.see([Self.app("A", 95), Self.app("B", 150)], from: 300, to: 600)
        XCTAssertEqual(f.subjects, ["A"], "B has waited only five minutes")
        f.see([Self.app("A", 95), Self.app("B", 150)], from: 660, to: 900)
        XCTAssertEqual(f.subjects, ["A", "B"], "A cooling down never blocks B")
    }

    func testTheSameNameInTwoProcessesIsTwoApps() {
        let f = Fixture()
        f.see([Self.app("Helper", 95, id: "1")], from: 0, to: 300)
        f.see([Self.app("Helper", 95, id: "2")], from: 360, to: 600)
        XCTAssertTrue(f.sink.events.isEmpty, "A new process starts its own wait")
    }

    func testAnIdReusedByAnotherProgramIsANewApp() {
        let f = Fixture()
        f.see([Self.app("Old", 95, id: "7")], from: 0, to: 300)
        f.see([Self.app("New", 95, id: "7")], from: 360, to: 900)
        XCTAssertTrue(f.sink.events.isEmpty, "The new program waits its own ten minutes")
        f.see([Self.app("New", 95, id: "7")], at: 960)
        XCTAssertEqual(f.subjects, ["New"])
    }

    func testAfterAnAlertTheAppMustDropBelowResetAndWaitOutTheCooldown() {
        let f = Fixture()
        f.see([Self.app("SampleApp", 95)], from: 0, to: 600)
        XCTAssertEqual(f.subjects, ["SampleApp"])
        f.see([Self.app("SampleApp", 95)], from: 660, to: 3_000)
        XCTAssertEqual(f.subjects.count, 1, "Still busy: no second alert without dropping below 50%")
        f.see([Self.app("SampleApp", 60)], at: 3_060)
        f.see([Self.app("SampleApp", 95)], from: 3_120, to: 3_720)
        XCTAssertEqual(f.subjects.count, 1, "60% is not below the reset point")
        f.see([Self.app("SampleApp", 40)], at: 3_780)
        f.see([Self.app("SampleApp", 95)], from: 3_840, to: 4_440)
        XCTAssertEqual(f.subjects.count, 2, "Ready again after 50%, and the 30-minute cooldown has passed")
    }

    func testTheCooldownHoldsEvenAfterTheAppCalmsDown() {
        let f = Fixture()
        f.see([Self.app("SampleApp", 95)], from: 0, to: 600)
        f.see([Self.app("SampleApp", 10)], at: 660)
        f.see([Self.app("SampleApp", 95)], from: 720, to: 1_500)
        XCTAssertEqual(f.subjects.count, 1, "Thirty minutes after 600 is 2 400")
        f.see([Self.app("SampleApp", 95)], from: 1_560, to: 2_400)
        XCTAssertEqual(f.subjects.count, 2)
    }

    func testAGapOrSleepRestartsEveryWait() {
        let f = Fixture()
        f.see([Self.app("SampleApp", 95)], from: 0, to: 300)
        f.see([Self.app("SampleApp", 95)], from: 500, to: 1_040)
        XCTAssertTrue(f.sink.events.isEmpty, "Over two minutes without a reading: the wait starts at 500")
        f.see([Self.app("SampleApp", 95)], at: 1_100)
        XCTAssertEqual(f.subjects.count, 1)

        let g = Fixture()
        g.see([Self.app("SampleApp", 95)], from: 0, to: 300)
        g.engine.wake(at: 330)
        g.see([Self.app("SampleApp", 95)], from: 360, to: 900)
        XCTAssertTrue(g.sink.events.isEmpty, "Waking restarts the wait")
        g.see([Self.app("SampleApp", 95)], at: 960)
        XCTAssertEqual(g.subjects.count, 1)
    }

    func testAReadingThatFailedRestartsEveryWait() {
        let f = Fixture()
        f.see([Self.app("SampleApp", 95)], from: 0, to: 300)
        f.see(nil, at: 360)
        f.see([Self.app("SampleApp", 95)], from: 420, to: 960)
        XCTAssertTrue(f.sink.events.isEmpty)
    }

    func testMutedOrOffSendsNothing() {
        let f = Fixture()
        f.engine.mute(until: f.date.addingTimeInterval(3_600))
        f.see([Self.app("SampleApp", 95)], from: 0, to: 600)
        XCTAssertTrue(f.sink.events.isEmpty)
        XCTAssertEqual(f.engine.last(.busyApp)?.outcome, .muted)
        XCTAssertEqual(f.engine.last(.busyApp)?.subject, "SampleApp")

        let off = Fixture { _ in }
        off.see([Self.app("SampleApp", 400)], from: 0, to: 3_600)
        XCTAssertTrue(off.sink.events.isEmpty)
        XCTAssertNil(off.engine.last(.busyApp))
    }

    func testANotificationThatFailedDoesNotHoldTheCooldown() {
        let f = Fixture()
        f.sink.report = .failed
        f.see([Self.app("SampleApp", 95)], from: 0, to: 600)
        XCTAssertEqual(f.engine.last(.busyApp)?.outcome, .failed)
        f.sink.report = .sent
        f.see([Self.app("SampleApp", 40)], at: 660)
        f.see([Self.app("SampleApp", 95)], from: 720, to: 1_320)
        XCTAssertEqual(f.subjects.count, 2, "Not shown, so no cooldown")
    }

    func testAnOldFailedResultNeverFreesANewerAlertsCooldown() throws {
        let f = Fixture()
        f.sink.report = nil
        f.see([Self.app("Old", 95, id: "7")], from: 0, to: 600)
        f.see([Self.app("New", 95, id: "7")], from: 660, to: 1_260)
        XCTAssertEqual(f.subjects, ["Old", "New"])
        let first = try XCTUnwrap(f.sink.events.first?.id), second = try XCTUnwrap(f.sink.events.last?.id)
        f.engine.report(second, .sent)
        f.engine.report(first, .failed)
        XCTAssertEqual(f.engine.last(.busyApp)?.outcome, .sent, "The page keeps the newer result")
        f.see([Self.app("New", 10, id: "7")], at: 1_320)
        f.see([Self.app("New", 95, id: "7")], from: 1_380, to: 1_980)
        XCTAssertEqual(f.subjects.count, 2, "New's cooldown still holds")
    }

    func testOneAlertAtATimeTheBusiestFirst() {
        let f = Fixture()
        f.see([Self.app("A", 95), Self.app("B", 300)], from: 0, to: 600)
        XCTAssertEqual(f.subjects, ["B"], "One notification per reading")
        f.see([Self.app("A", 95), Self.app("B", 300)], at: 660)
        XCTAssertEqual(f.subjects, ["B", "A"], "The other one at the next reading")
    }

    func testOtherRulesAreUnchangedByProcesses() {
        let f = Fixture { $0.busyApp.enabled = true; $0.heat.enabled = true }
        f.see([Self.app("SampleApp", 95)], from: 0, to: 600)
        XCTAssertNil(f.engine.last(.heat))
        XCTAssertEqual(f.sink.events.map(\.kind), [.busyApp])
    }
}

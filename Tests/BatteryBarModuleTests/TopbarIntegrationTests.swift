import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Synthetic clocks, persistence and detailed sources; no native app/settings actions.
final class TopbarIntegrationTests: XCTestCase {
    private typealias Port = FakePreferencesStorage
    private typealias Source = FakeSource
    private typealias UI = ModuleUIRecorder
    private final class Fixture {
        var now: Double = 0
        var pulseStarts = 0, pulseStops = 0
        var projectionCount = 0
        var projectionHook: (() -> Void)?
        let sources = SourceID.allCases.map(Source.init)
        let port: Port
        let store: PreferencesStore
        var controllers: [ModuleController] = []
        var uis: [UI] = []
        lazy var service = MonitoringService(sources: sources, clock: { self.now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in
            self.pulseStarts += 1; return { self.pulseStops += 1 }
        }, clock: { self.now })
        lazy var directOwner = TopbarController(store: store, runtime: runtime, projectVisibility: { schema in
            self.projectionCount += 1
            self.project(schema); self.projectionHook?()
        })
        var app: AppDelegate?
        var commands: any TopbarCommands { app?.topbarCommands ?? directOwner }
        init(_ schema: PreferencesSchema = PreferencesSchema()) {
            port = Port(schema); port.writeBeforeCommitFailure = true; port.emptyRestoreIsNil = false; store = PreferencesStore(persistence: port)
            try! store.open()
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            runtime.configure(intervals: schema.intervals)
        }
        func source(_ id: SourceID) -> Source { sources.first { $0.source == id }! }
        func count(_ id: SourceID) -> Int { service.diagnostics(id).requests }
        func pulse(_ time: Double) { now = time; runtime.pulse() }
        func configure(_ source: SourceID, _ rate: Double) {
            var intervals = store.live!.intervals; intervals[source.rawValue] = rate
            XCTAssertTrue(runtime.configure(intervals: intervals))
        }
        func project(_ schema: PreferencesSchema) {
            for controller in controllers {
                let category = controller.module.category!
                controller.setShown(schema.visible.contains(category == .ram ? "memory" : category.rawValue))
            }
        }
        func makeControllers() {
            controllers = AppDelegate.makeModules(driver: runtime, identify: nil).map { module in
                let ui = UI(); uis.append(ui)
                return ModuleController(module: module, runtime: runtime, ui: ui.hooks)
            }
        }
        func startApp() {
            makeControllers(); app = AppDelegate(preferences: store, runtime: runtime, controllers: controllers)
            XCTAssertNoThrow(try app?.startMonitoring())
        }
        func cleanup() {
            directOwner.shutdown(); controllers.forEach { $0.shutdown() }; runtime.shutdown()
            for source in sources {
                for index in source.requests.indices where !source.finished.contains(index) { source.finish(index) }
            }
        }
    }
    /// Show or hide one item from a page, through the shared settings owner; a refusal changes nothing.
    private func toggle(_ f: Fixture, _ key: String) {
        guard let owner = f.app?.topbarCommands else { return XCTFail("No settings owner") }
        let current = owner.snapshot
        try? owner.setVisible(key, visible: !current.schema.visible.contains(key), expectedRevision: current.revision)
    }
    private func success(_ action: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        do { try action() } catch { XCTFail("Command must succeed: \(error)", file: file, line: line) }
    }
    private func refuses(_ expected: PreferencesFailure, _ action: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        do { try action(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? PreferencesFailure, expected, file: file, line: line) }
    }
    private func interval(_ f: Fixture, _ source: SourceID, _ rate: Double) {
        success { try f.commands.setInterval(source, requested: rate, expectedRevision: f.commands.snapshot.revision) }
    }

    func testI01MenuAndPageUseOneCommittedOwnerWithRAMMappingAndReopen() {
        var schema = PreferencesSchema(); schema.visible = ["cpu", "memory"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp()
        let owner = f.commands
        XCTAssertNotNil(f.app?.topbarCommands, "I01 installed shared interface")
        XCTAssertTrue(f.app?.topbarCommands === owner, "I01 menu and page identity")
        var observed: [TopbarSnapshot] = []
        _ = owner.observe { _, snapshot in observed.append(snapshot) }
        toggle(f, "memory")
        XCTAssertEqual(owner.snapshot.schema.visible, ["cpu"])
        success { try owner.setVisible("memory", visible: true, expectedRevision: owner.snapshot.revision) }
        interval(f, .cpuFast, 7)
        XCTAssertEqual(owner.snapshot.schema.visible, ["cpu", "memory"], "I01 page show projects")
        XCTAssertEqual(f.controllers.first { $0.module.category == .ram }?.isShown, true)
        XCTAssertEqual(f.count(.memoryFast), 1)
        XCTAssertEqual(owner.snapshot.rates[.cpuFast]?.requested, 7)
        XCTAssertEqual(observed.count, 4, "I01 initial plus three committed transactions")
        XCTAssertEqual(observed.last, owner.snapshot)
        let reopened = PreferencesStore(persistence: f.port); success { try reopened.open() }
        XCTAssertEqual(reopened.live, owner.snapshot.schema)
        XCTAssertEqual(reopened.live?.intervals["cpu.fast"], 7)
    }

    func testI02LastVisibleUnknownAndStaleRefusalsAreSideEffectFree() {
        var schema = PreferencesSchema(); schema.visible = ["cpu", "gpu"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp()
        let owner = f.commands
        var notifications = 0; _ = owner.observe { _,_ in notifications += 1 }
        toggle(f, "gpu")
        XCTAssertEqual(owner.snapshot.schema.visible, ["cpu"])
        let before = owner.snapshot, bytes = f.port.bytes, ui = f.uis.map(\.visibility), calls = f.port.calls.count
        let notified = notifications
        toggle(f, "cpu")
        refuses(.lastVisible) { try owner.setVisible("cpu", visible: false, expectedRevision: before.revision) }
        refuses(.unknownCategory) { try owner.setVisible("unknown", visible: true, expectedRevision: before.revision) }
        refuses(.staleRevision) { try owner.setVisible("cpu", visible: true, expectedRevision: before.revision - 1) }
        refuses(.staleRevision) { try owner.setInterval(.cpuFast, requested: before.rates[.cpuFast]!.requested, expectedRevision: before.revision - 1) }
        XCTAssertEqual(owner.snapshot, before); XCTAssertEqual(f.port.bytes, bytes)
        XCTAssertEqual(f.port.calls.count, calls); XCTAssertEqual(f.uis.map(\.visibility), ui)
        XCTAssertEqual(f.count(.cpuFast), 1); XCTAssertEqual(f.count(.gpuFast), 0)
        XCTAssertEqual(notifications, notified)
    }

    func testI04DirectRuntimeReplacesActiveCadenceWithoutCommandTimeStart() {
        var schema = PreferencesSchema(); schema.intervals["cpu.fast"] = 10
        let f = Fixture(schema); defer { f.cleanup() }
        _ = f.runtime.subscribe(category: .cpu) { _ in }; f.pulse(0); f.source(.cpuFast).finish(0); f.pulse(0)
        f.configure(.cpuFast, 4)
        XCTAssertEqual(f.source(.cpuFast).starts, [0]); XCTAssertEqual(f.service.diagnostics(.cpuFast).nextDeadline, 4)
        f.pulse(3.99); XCTAssertEqual(f.source(.cpuFast).starts, [0])
        f.pulse(4); XCTAssertEqual(f.source(.cpuFast).starts, [0,4], "I04 faster active demand must replace")
        f.source(.cpuFast).finish(1); f.pulse(4)
        f.configure(.cpuFast, 20)
        XCTAssertEqual(f.service.diagnostics(.cpuFast).nextDeadline, 24)
        f.pulse(23.99); XCTAssertEqual(f.source(.cpuFast).starts, [0,4])
        f.pulse(24); XCTAssertEqual(f.source(.cpuFast).starts, [0,4,24])
        XCTAssertEqual(f.count(.cpuFast), 1); XCTAssertEqual(f.source(.cpuFast).cancels, 0)
    }

    func testI04MinimumRateTableUsesActualStartsAndPersistsRequestedValues() {
        let rows: [(SourceID, ModuleCategory, Double)] = [(.networkFast,.network,1), (.sensors,.sensors,5), (.batteryCharge,.battery,30), (.diskCapacity,.disk,30), (.batteryHealth,.battery,86_400)]
        for (source, category, minimum) in rows {
            var schema = PreferencesSchema(); schema.intervals[source.rawValue] = minimum * 2
            let f = Fixture(schema); defer { f.cleanup() }
            _ = f.runtime.subscribe(category: category) { _ in }; f.pulse(0)
            // Finish family peers at t0 so slow-source fairness does not masquerade as cadence.
            for peer in f.sources { for index in peer.requests.indices { peer.finish(index) } }; f.pulse(0)
            for peer in f.sources { for index in peer.requests.indices where !peer.finished.contains(index) { peer.finish(index) } }; f.pulse(0)
            XCTAssertEqual(f.source(source).starts, [0], "I04 initial \(source)")
            interval(f, source, minimum / 2)
            // Independent runtime path reaches the missing replacement even when owner is inert.
            f.configure(source, minimum / 2)
            XCTAssertEqual(f.source(source).starts, [0])
            f.pulse(minimum - 0.01); XCTAssertEqual(f.source(source).starts, [0])
            for peer in f.sources where peer.source != source { for index in peer.requests.indices where !peer.finished.contains(index) { peer.finish(index) } }
            f.pulse(minimum)
            XCTAssertEqual(f.source(source).starts, [0,minimum], "I04 minimum effective start \(source)")
            XCTAssertEqual(f.commands.snapshot.rates[source]?.requested, minimum / 2)
            XCTAssertEqual(f.commands.snapshot.rates[source]?.effective, minimum)
            let reopened = PreferencesStore(persistence: f.port); success { try reopened.open() }
            XCTAssertEqual(reopened.live?.intervals[source.rawValue], minimum / 2)
        }
    }

    func testI04MalformedDirectConfigurationRejectsBeforeMutation() {
        let f = Fixture(); defer { f.cleanup() }
        for invalid in [0, -1, Double.nan, .infinity, -.infinity] {
            var values = f.store.live!.intervals; values["cpu.fast"] = invalid
            XCTAssertFalse(f.runtime.configure(intervals: values), "I04 finite positive validation")
            XCTAssertThrowsError(try f.commands.setInterval(.cpuFast, requested: invalid, expectedRevision: f.commands.snapshot.revision))
        }
        XCTAssertFalse(f.runtime.configure(intervals: [:]), "I04 requires complete dictionary")
        // Restore valid baseline before starting any consumer; invalid baseline demand is a known force-unwrap.
        f.runtime.configure(intervals: f.store.live!.intervals)
        XCTAssertEqual(f.pulseStarts, 0); XCTAssertEqual(f.port.calls, [])
    }

    func testI05HeldSharedAcquisitionSurvivesFasterThenSlowerReplacement() {
        var schema = PreferencesSchema(); schema.intervals["cpu.fast"] = 10
        let f = Fixture(schema); defer { f.cleanup() }
        var a: Set<UInt64> = [], b: Set<UInt64> = []
        _ = f.runtime.subscribe(category: .cpu) { frames in for frame in frames { a.insert(frame.acquisitionID) } }
        _ = f.runtime.subscribe(category: .cpu) { frames in for frame in frames { b.insert(frame.acquisitionID) } }
        f.pulse(0); f.configure(.cpuFast, 4); f.configure(.cpuFast, 20)
        XCTAssertEqual(f.service.diagnostics(.cpuFast).pending, 1); XCTAssertEqual(f.count(.cpuFast), 2)
        XCTAssertEqual(f.source(.cpuFast).starts, [0]); XCTAssertEqual(f.source(.cpuFast).cancels, 0)
        XCTAssertTrue(f.source(.cpuFast).finish(0)); f.pulse(0)
        XCTAssertEqual(a.count, 1); XCTAssertEqual(a, b)
        f.pulse(10); XCTAssertEqual(f.source(.cpuFast).starts, [0], "I05 slower replacement retains lastStart")
        f.pulse(20); XCTAssertEqual(f.source(.cpuFast).starts, [0,20])
        XCTAssertFalse(f.source(.cpuFast).finish(0)); XCTAssertEqual(a.count, 1); XCTAssertEqual(a, b)
        f.source(.cpuFast).finish(1); f.pulse(20)
        XCTAssertEqual(a.count, 2); XCTAssertEqual(a, b)
    }

    func testI05OverdueFasterChangeWaitsForPhysicalCompletionAndStartsOnlyOnce() {
        var schema = PreferencesSchema(); schema.intervals["cpu.fast"] = 10
        let f = Fixture(schema); defer { f.cleanup() }
        var ids: Set<UInt64> = []
        _ = f.runtime.subscribe(category: .cpu) { frames in frames.forEach { ids.insert($0.acquisitionID) } }
        f.pulse(0); f.now = 6; f.configure(.cpuFast, 4)
        f.pulse(6); f.pulse(6); XCTAssertEqual(f.source(.cpuFast).starts, [0])
        XCTAssertTrue(f.source(.cpuFast).finish(0)); f.pulse(6); f.pulse(6)
        XCTAssertEqual(f.source(.cpuFast).starts, [0,6], "I05 overdue exactly one start after completion")
        XCTAssertEqual(f.service.diagnostics(.cpuFast).pending, 1); XCTAssertEqual(ids.count, 1)
        XCTAssertEqual(f.source(.cpuFast).cancels, 0)
    }

    func testI06ActiveDetailReplacementRetainsSharedPendingIdentityAndMinima() {
        for (category, source, fast, minimum) in [(ModuleCategory.cpu, SourceID.processDetail, SourceID.cpuFast, 10.0), (.network,.networkDetail,.networkFast,10.0)] {
            var schema = PreferencesSchema(); schema.intervals[source.rawValue] = 40; schema.intervals[fast.rawValue] = 1000
            let f = Fixture(schema); defer { f.cleanup() }
            var idsA: Set<UInt64> = [], idsB: Set<UInt64> = []
            let a = f.runtime.subscribe(category: category) { frames in for frame in frames where frame.source == source { idsA.insert(frame.acquisitionID) } }!
            let b = f.runtime.subscribe(category: category) { frames in for frame in frames where frame.source == source { idsB.insert(frame.acquisitionID) } }!
            f.runtime.setMenuOpen(a, open: true); f.runtime.setMenuOpen(b, open: true)
            f.pulse(0)
            XCTAssertEqual(f.source(fast).starts.count + f.source(source).starts.count, 1, "I06 family physical exclusivity")
            f.source(fast).finish(0); f.pulse(0)
            XCTAssertEqual(f.source(source).starts, [0]); XCTAssertEqual(f.count(source), 2)
            f.configure(source, 1)
            XCTAssertEqual(f.service.diagnostics(source).pending, 1); XCTAssertEqual(f.source(source).cancels, 0)
            f.runtime.setMenuOpen(a, open: false)
            XCTAssertEqual(f.count(source), 1); XCTAssertEqual(f.source(source).cancels, 0)
            XCTAssertTrue(f.source(source).finish(0)); f.pulse(0)
            XCTAssertEqual(idsA.count, 0); XCTAssertEqual(idsB.count, 1)
            f.pulse(minimum - 0.01); XCTAssertEqual(f.source(source).starts, [0])
            f.pulse(minimum); XCTAssertEqual(f.source(source).starts, [0,minimum], "I06 existing detail demand replaced")
            XCTAssertEqual(f.count(source), 1); XCTAssertEqual(f.source(source).cancels, 0)
        }
    }

    func testI06ClosedDeferredAndNeverOpenedSourcesStayIdleThenUseLatestRate() {
        for (category, source, fast, minimum) in [(ModuleCategory.cpu, SourceID.processDetail, SourceID.cpuFast, 10.0), (.network,.networkDetail,.networkFast,10.0)] {
            var schema = PreferencesSchema(); schema.intervals[source.rawValue] = 40; schema.intervals[fast.rawValue] = 1000
            let f = Fixture(schema); defer { f.cleanup() }
            let token = f.runtime.subscribe(category: category) { _ in }!
            f.configure(source, 1)
            XCTAssertEqual(f.count(source), 0, "I06 interval does not open detail")
            // Establish a remembered 40-second cooldown through real acquisitions.
            f.configure(source, 40); f.runtime.setMenuOpen(token, open: true)
            f.pulse(0); f.source(fast).finish(0); f.pulse(0); f.source(source).finish(0); f.pulse(0)
            f.runtime.setMenuOpen(token, open: false); f.configure(source, 1)
            XCTAssertEqual(f.count(source), 0); XCTAssertEqual(f.source(source).starts, [0])
            f.runtime.setMenuOpen(token, open: true)
            XCTAssertEqual(f.count(source), 0, "I06 deferred request retains cooldown floor")
            f.configure(source, 2); XCTAssertEqual(f.count(source), 0)
            f.pulse(39.99); XCTAssertEqual(f.count(source), 0)
            f.pulse(40); XCTAssertEqual(f.source(source).starts, [0,40]); XCTAssertEqual(f.count(source), 1)
            f.source(source).finish(1); f.pulse(40)
            f.pulse(40 + minimum - 0.01); XCTAssertEqual(f.source(source).starts, [0,40])
            f.pulse(40 + minimum); XCTAssertEqual(f.source(source).starts, [0,40,40 + minimum])
        }
        let idle = Fixture(); defer { idle.cleanup() }
        idle.configure(.sensors, 1); idle.pulse(0)
        XCTAssertEqual(idle.count(.sensors), 0); XCTAssertEqual(idle.source(.sensors).starts, [])
        XCTAssertEqual(idle.pulseStarts, 0)
        _ = idle.runtime.subscribe(category: .sensors) { _ in }; idle.pulse(0)
        idle.source(.sensors).finish(0); idle.pulse(0); idle.pulse(5)
        XCTAssertEqual(idle.source(.sensors).starts, [0,5])
    }

    func testI07SuppressedHealthDoesNotReviveOnRateEditAndPresenceUsesLatestRate() {
        let f = Fixture(); defer { f.cleanup() }
        let charge = f.source(.batteryCharge), health = f.source(.batteryHealth)
        charge.presence = .absent
        _ = f.runtime.subscribe(category: .battery) { _ in }
        f.pulse(0); charge.finish(0); f.pulse(0); health.finish(0); f.pulse(0)
        f.pulse(30); charge.finish(1); f.pulse(30)
        XCTAssertEqual(f.count(.batteryHealth), 0)
        interval(f, .batteryHealth, 1200); f.configure(.batteryHealth, 1200)
        f.pulse(31)
        XCTAssertEqual(f.count(.batteryHealth), 0); XCTAssertEqual(health.starts, [0])
        charge.presence = .present; f.pulse(60); charge.finish(2); f.pulse(60)
        XCTAssertEqual(health.starts, [0,60]); XCTAssertEqual(f.count(.batteryHealth), 1)
        health.finish(1); f.pulse(60)
        XCTAssertEqual(f.service.diagnostics(.batteryHealth).nextDeadline, 86_460)
        XCTAssertEqual(f.count(.batteryCharge), 1)
        XCTAssertEqual(f.commands.snapshot.rates[.batteryHealth]?.requested, 1200)
    }

    func testI08MenuHideKeepsIndependentPageConsumerAndShowUsesLatestRate() {
        var schema = PreferencesSchema(); schema.visible = ["cpu", "gpu"]; schema.intervals["cpu.fast"] = 10
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp()
        var ids: Set<UInt64> = []
        _ = f.runtime.subscribe(category: .cpu) { frames in frames.forEach { ids.insert($0.acquisitionID) } }
        f.pulse(0); interval(f, .cpuFast, 4); f.configure(.cpuFast, 4)
        toggle(f, "cpu")
        XCTAssertEqual(f.count(.cpuFast), 1); XCTAssertEqual(f.source(.cpuFast).cancels, 0)
        f.source(.cpuFast).finish(0); f.pulse(0); XCTAssertEqual(ids.count, 1)
        f.pulse(4); XCTAssertEqual(f.source(.cpuFast).starts, [0,4], "I08 surviving page rate replaced")
        toggle(f, "cpu")
        XCTAssertEqual(f.count(.cpuFast), 2); XCTAssertEqual(f.pulseStarts, 1)
        XCTAssertEqual(f.source(.cpuFast).starts, [0,4], "I08 show does not start a duplicate physical read")
        XCTAssertEqual(f.commands.snapshot.rates[.cpuFast]?.requested, 4)
    }

    func testI09ObserversSeePersistedProjectedStateAndSafeRemovalDuringDelivery() {
        let f = Fixture(); defer { f.cleanup() }; f.makeControllers(); f.project(f.store.live!)
        let owner = f.commands
        var first: [TopbarSnapshot] = [], added = 0, selfRemoved = 0
        var sentinelCalls = 0, initial = true
        var sentinelA: UInt64?, sentinelB: UInt64?, addedToken: UInt64?
        _ = owner.observe { token, _ in
            selfRemoved += 1; owner.removeObserver(token)
        }
        _ = owner.observe { _, snapshot in
            first.append(snapshot)
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(try? JSONDecoder().decode(PreferencesSchema.self, from: f.port.bytes!), snapshot.schema)
            XCTAssertEqual(f.store.revision, snapshot.revision)
            XCTAssertEqual(f.controllers.first { $0.module.title == "GPU" }?.isShown, snapshot.schema.visible.contains("gpu"))
            if first.count == 2 { addedToken = owner.observe { _,_ in added += 1 } }
        }
        // Whichever sentinel is notified first removes the other. No callback order is assumed.
        sentinelA = owner.observe { _,_ in
            sentinelCalls += 1
            if !initial, let sentinelB { owner.removeObserver(sentinelB) }
        }
        sentinelB = owner.observe { _,_ in
            sentinelCalls += 1
            if !initial, let sentinelA { owner.removeObserver(sentinelA) }
        }
        initial = false
        XCTAssertEqual(first.count, 1, "I09 immediate initial callback reached")
        XCTAssertEqual(selfRemoved, 1); XCTAssertEqual(sentinelCalls, 2)
        success { try owner.setVisible("gpu", visible: false, expectedRevision: owner.snapshot.revision) }
        XCTAssertEqual(first.count, 2); XCTAssertEqual(sentinelCalls, 3, "I09 removed observer skipped")
        XCTAssertEqual(added, 1, "I09 added observer only gets its immediate snapshot")
        interval(f, .cpuFast, 3)
        XCTAssertEqual(first.count, 3); XCTAssertEqual(added, 2); XCTAssertEqual(selfRemoved, 1)
        // Identical values still represent one successful Store transaction.
        interval(f, .cpuFast, 3)
        XCTAssertEqual(first.count, 4); XCTAssertEqual(added, 3)
        XCTAssertEqual(first.last?.revision, f.store.revision)
        if let addedToken { owner.removeObserver(addedToken); owner.removeObserver(addedToken) }
    }

    func testI09NestedPersistenceProjectionAndObserverCommandsFailBusyWithoutWrites() {
        for location in ["persistence", "projection", "observer"] {
            let f = Fixture(); defer { f.cleanup() }; f.makeControllers(); f.project(f.store.live!)
            let owner = f.commands
            var reached = 0, nestedRefusals = 0, initial = true
            let nested = {
                guard reached == 0 else { return } // Bound a missing guard to an assertion, never recursion.
                reached += 1
                let calls = f.port.calls.count
                do { try owner.setInterval(.cpuFast, requested: 3, expectedRevision: owner.snapshot.revision) }
                catch { nestedRefusals += 1; XCTAssertEqual(error as? TopbarCommandFailure, .busy) }
                XCTAssertEqual(f.port.calls.count, calls, "I09 busy refuses before nested port access")
                XCTAssertEqual(owner.snapshot.revision, 1, "I09 snapshot remains prior completed transaction during projection")
            }
            if location == "persistence" { f.port.hook = { phase in if phase == .stage { nested() } } }
            if location == "projection" { f.projectionHook = nested }
            _ = owner.observe { _,_ in if !initial && location == "observer" {
                // Observation is after publication: revision 2 is visible here.
                guard reached == 0 else { return }
                reached += 1; let calls = f.port.calls.count
                do { try owner.setInterval(.cpuFast, requested: 3, expectedRevision: owner.snapshot.revision) }
                catch { nestedRefusals += 1; XCTAssertEqual(error as? TopbarCommandFailure, .busy) }
                XCTAssertEqual(f.port.calls.count, calls)
            } }
            initial = false
            success { try owner.setVisible("gpu", visible: false, expectedRevision: owner.snapshot.revision) }
            XCTAssertEqual(reached, 1, "I09 actual \(location) hook must be reached")
            XCTAssertEqual(nestedRefusals, 1); XCTAssertEqual(f.store.revision, 2)
            XCTAssertEqual(f.store.live?.intervals["cpu.fast"], 2)
            XCTAssertEqual(f.port.calls, [.capture,.stage,.validate,.commit])
            refuses(.staleRevision) { try owner.setInterval(.cpuFast, requested: 9, expectedRevision: 1) }
            XCTAssertEqual(f.store.revision, 2)
            f.port.hook = nil; f.projectionHook = nil
        }
    }

    func testI09RuntimeReceiveCanReplaceRatesWithoutReenteringOrLosingOtherConsumer() {
        var schema = PreferencesSchema(); schema.intervals["cpu.fast"] = 10
        let f = Fixture(schema); defer { f.cleanup() }
        var depth = 0, maximumDepth = 0, changed = false
        var a: Set<UInt64> = [], b: Set<UInt64> = []
        _ = f.runtime.subscribe(category: .cpu) { frames in
            depth += 1; maximumDepth = max(maximumDepth, depth)
            for frame in frames { a.insert(frame.acquisitionID) }
            if !changed {
                changed = true
                self.interval(f, .cpuFast, 4)
                f.configure(.cpuFast, 4) // Direct path keeps replacement assertions reachable while owner is inert.
            }
            depth -= 1
        }
        _ = f.runtime.subscribe(category: .cpu) { frames in frames.forEach { b.insert($0.acquisitionID) } }
        f.pulse(0); f.source(.cpuFast).finish(0); f.pulse(0)
        XCTAssertTrue(changed, "I09 receive hook actually reached")
        XCTAssertEqual(maximumDepth, 1); XCTAssertEqual(a.count, 1); XCTAssertEqual(a, b)
        XCTAssertEqual(f.service.diagnostics(.cpuFast).nextDeadline, 4)
        f.pulse(4); XCTAssertEqual(f.source(.cpuFast).starts, [0,4])
        f.source(.cpuFast).finish(1); f.pulse(4)
        XCTAssertEqual(a.count, 2); XCTAssertEqual(a, b)
    }

    func testI10StartupFailureRepeatStartAndRetainedInterfaceAfterShutdown() {
        let failed = Fixture(); defer { failed.cleanup() }; failed.makeControllers()
        failed.port.bytes = Data("{\"version\":99}".utf8)
        let badApp = AppDelegate(preferences: failed.store, runtime: failed.runtime, controllers: failed.controllers)
        XCTAssertThrowsError(try badApp.startMonitoring())
        XCTAssertNil(badApp.topbarCommands); XCTAssertEqual(failed.pulseStarts, 0)
        XCTAssertEqual(failed.sources.map { failed.count($0.source) }.reduce(0,+), 0)
        let f = Fixture(); defer { f.cleanup() }; f.startApp()
        let retained = f.commands; var snapshots = 0
        _ = retained.observe { _,_ in snapshots += 1 }
        let revision = f.store.revision, pulses = f.pulseStarts
        // Invalid backing bytes prove repeated startup does not reopen the installed Store.
        let bytes = f.port.bytes; f.port.bytes = Data("{\"version\":99}".utf8)
        success { try f.app?.startMonitoring() }
        XCTAssertTrue(f.app?.topbarCommands === retained, "I10 repeated start preserves owner identity")
        XCTAssertEqual(f.store.revision, revision); XCTAssertEqual(f.pulseStarts, pulses)
        f.port.bytes = bytes
        f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertNil(f.app?.topbarCommands); XCTAssertTrue(f.runtime.isStopped)
        let calls = f.port.calls.count
        XCTAssertThrowsError(try retained.setInterval(.cpuFast, requested: 6, expectedRevision: retained.snapshot.revision))
        XCTAssertThrowsError(try retained.setVisible("gpu", visible: false, expectedRevision: retained.snapshot.revision))
        XCTAssertNil(retained.observe { _,_ in XCTFail("I10 stopped owner cannot observe") })
        XCTAssertEqual(f.port.calls.count, calls); XCTAssertEqual(snapshots, 1)
        XCTAssertEqual(f.pulseStarts, pulses); XCTAssertEqual(f.pulseStops, 1)
    }


    // App lifecycle requests are synthetic delegate calls, never NSApp termination.
    private func lifecycleFixture() -> Fixture {
        var schema = PreferencesSchema(); schema.visible = ["cpu", "gpu"]
        schema.intervals["cpu.fast"] = 10
        let f = Fixture(schema); f.startApp(); f.pulse(0)
        XCTAssertEqual(f.count(.cpuFast), 1); XCTAssertEqual(f.count(.gpuFast), 1)
        XCTAssertEqual(f.pulseStarts, 1); XCTAssertEqual(f.pulseStops, 0)
        return f
    }
    private func lifecycleActive(_ f: Fixture, _ witness: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(f.runtime.isStopped, "I10 lifecycle \(witness): teardown waits for outer transaction", file: file, line: line)
        XCTAssertEqual(f.count(.cpuFast), 1, "I10 lifecycle \(witness): CPU demand retained", file: file, line: line)
        XCTAssertEqual(f.source(.cpuFast).cancels, 0, "I10 lifecycle \(witness): held acquisition retained", file: file, line: line)
        XCTAssertEqual(f.pulseStops, 0, "I10 lifecycle \(witness): pulse retained", file: file, line: line)
    }
    private func lifecycleRefused(_ f: Fixture, _ owner: any TopbarCommands,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let calls = f.port.calls.count
        XCTAssertThrowsError(try owner.setInterval(.cpuFast, requested: 6, expectedRevision: owner.snapshot.revision),
                             "I10 stopping rate command", file: file, line: line) {
            XCTAssertEqual($0 as? TopbarCommandFailure, .unavailable, file: file, line: line)
        }
        XCTAssertThrowsError(try owner.setVisible("gpu", visible: false, expectedRevision: owner.snapshot.revision),
                             "I10 stopping visibility command", file: file, line: line) {
            XCTAssertEqual($0 as? TopbarCommandFailure, .unavailable, file: file, line: line)
        }
        var callbacks = 0
        let token = owner.observe { token, _ in callbacks += 1; owner.removeObserver(token) }
        XCTAssertNil(token, "I10 stopping observation refused", file: file, line: line)
        XCTAssertEqual(callbacks, 0, "I10 stopping observation has no immediate callback", file: file, line: line)
        XCTAssertEqual(f.port.calls.count, calls, "I10 stopping commands never enter persistence", file: file, line: line)
    }
    private func lifecycleStopped(_ f: Fixture, _ owner: any TopbarCommands,
                                  file: StaticString = #filePath, line: UInt = #line) {
        f.port.hook = nil; f.uis.forEach { $0.onVisible = nil }
        XCTAssertNil(f.app?.topbarCommands, file: file, line: line)
        XCTAssertTrue(f.runtime.isStopped, file: file, line: line)
        XCTAssertEqual(f.count(.cpuFast), 0, file: file, line: line)
        XCTAssertEqual(f.count(.gpuFast), 0, file: file, line: line)
        XCTAssertEqual(f.source(.cpuFast).cancels, 1, file: file, line: line)
        XCTAssertEqual(f.source(.gpuFast).cancels, 1, file: file, line: line)
        lifecycleRefused(f, owner, file: file, line: line)
        let starts = f.sources.map(\.starts)
        f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        success({ try f.app?.startMonitoring() }, file: file, line: line)
        f.controllers.forEach { $0.start() }; f.pulse(100)
        XCTAssertNil(f.runtime.subscribe(category: .cpu) { _ in }, file: file, line: line)
        XCTAssertEqual(f.sources.map(\.starts), starts, "I10 lifecycle never restarts acquisition", file: file, line: line)
        XCTAssertEqual(f.pulseStarts, 1, file: file, line: line)
        XCTAssertEqual(f.pulseStops, 1, "I10 repeated shutdown cleans pulse once", file: file, line: line)
        XCTAssertEqual(f.source(.cpuFast).cancels, 1, file: file, line: line)
        XCTAssertEqual(f.source(.gpuFast).cancels, 1, file: file, line: line)
    }
    private func lifecycleCommand(_ owner: any TopbarCommands, rate: Bool) throws {
        if rate { try owner.setInterval(.cpuFast, requested: 4, expectedRevision: owner.snapshot.revision) }
        else { try owner.setVisible("gpu", visible: false, expectedRevision: owner.snapshot.revision) }
    }

    func testI10LifecyclePersistenceShutdownWaitsForRateAndVisibilityCommitProjection() {
        for rate in [true, false] {
            let f = lifecycleFixture(); defer { f.cleanup() }; let owner = f.commands
            let before = owner.snapshot
            var reached = 0, tail: [Port.Phase] = []
            f.port.hook = { phase in
                if phase == .stage && reached == 0 {
                    reached += 1
                    f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                    f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                    self.lifecycleActive(f, "stage \(rate)")
                    self.lifecycleRefused(f, owner)
                }
                if reached == 1 && (phase == .validate || phase == .commit) {
                    tail.append(phase); self.lifecycleActive(f, "\(phase) \(rate)")
                }
            }
            success { try lifecycleCommand(owner, rate: rate) }
            XCTAssertEqual(reached, 1, "I10 lifecycle actual persistence shutdown hook \(rate)")
            XCTAssertEqual(tail, [.validate, .commit], "I10 lifecycle persistence completes before teardown")
            XCTAssertEqual(f.port.calls, [.capture, .stage, .validate, .commit])
            XCTAssertEqual(f.store.revision, before.revision + 1)
            XCTAssertEqual(f.store.live?.intervals["cpu.fast"], rate ? 4 : 10)
            XCTAssertEqual(f.store.live?.visible.contains("gpu"), rate)
            XCTAssertEqual(try? JSONDecoder().decode(PreferencesSchema.self, from: f.port.bytes!), f.store.live)
            XCTAssertEqual(f.controllers.first { $0.module.title == "GPU" }?.isShown, rate,
                           "I10 lifecycle committed visibility projects before controller teardown")
            lifecycleStopped(f, owner)
        }
    }

    func testI10LifecycleProjectionShutdownWaitsForVisibilityProjectionToReturn() {
        let f = lifecycleFixture(); defer { f.cleanup() }; let owner = f.commands
        var reached = 0
        let gpu = f.controllers.firstIndex { $0.module.title == "GPU" }!
        f.uis[gpu].onVisible = {
            guard reached == 0 else { return }; reached += 1
            XCTAssertEqual(f.store.live?.visible.contains("gpu"), false, "I10 lifecycle projection follows persistence")
            f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            self.lifecycleActive(f, "visibility projection")
            self.lifecycleRefused(f, owner)
            self.lifecycleActive(f, "visibility projection after refusal")
        }
        success { try lifecycleCommand(owner, rate: false) }
        XCTAssertEqual(reached, 1, "I10 lifecycle actual UI projection shutdown hook")
        XCTAssertEqual(f.port.calls, [.capture, .stage, .validate, .commit])
        XCTAssertEqual(f.store.revision, 2); XCTAssertFalse(f.controllers[gpu].isShown)
        XCTAssertEqual(f.uis[gpu].visibility, [false])
        lifecycleStopped(f, owner)
    }

    func testI10LifecycleObserverShutdownWaitsForRateAndVisibilityCallbackToReturn() {
        for rate in [true, false] {
            let f = lifecycleFixture(); defer { f.cleanup() }; let owner = f.commands
            var initial = true, reached = 0
            _ = owner.observe { _, snapshot in
                guard !initial, reached == 0 else { return }; reached += 1
                XCTAssertEqual(snapshot.revision, 2)
                XCTAssertEqual(snapshot.schema, try? JSONDecoder().decode(PreferencesSchema.self, from: f.port.bytes!))
                XCTAssertEqual(snapshot.rates[.cpuFast]?.requested, rate ? 4 : 10)
                XCTAssertEqual(f.controllers.first { $0.module.title == "GPU" }?.isShown, rate)
                self.lifecycleActive(f, "before observer request \(rate)")
                f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                self.lifecycleActive(f, "success observer \(rate)")
                self.lifecycleRefused(f, owner)
                self.lifecycleActive(f, "success observer after refusal \(rate)")
            }
            initial = false
            success { try lifecycleCommand(owner, rate: rate) }
            XCTAssertEqual(reached, 1, "I10 lifecycle actual success-observer shutdown hook \(rate)")
            XCTAssertEqual(f.port.calls, [.capture, .stage, .validate, .commit])
            XCTAssertEqual(f.store.revision, 2)
            lifecycleStopped(f, owner)
        }
    }

    func testI10LifecyclePersistenceFailureRestoresBeforeDeferredShutdownForBothCommands() {
        for rate in [true, false] {
            let f = lifecycleFixture(); defer { f.cleanup() }; let owner = f.commands
            let before = owner.snapshot, bytes = f.port.bytes, visibility = f.uis.map(\.visibility)
            var reached = 0, restores = 0, notifications = 0
            _ = owner.observe { _,_ in notifications += 1 }
            f.port.fail = .commit
            f.port.hook = { phase in
                if phase == .stage && reached == 0 {
                    reached += 1
                    f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
                    self.lifecycleActive(f, "failing stage \(rate)")
                    var callbacks = 0
                    let token = owner.observe { token,_ in callbacks += 1; owner.removeObserver(token) }
                    XCTAssertNil(token); XCTAssertEqual(callbacks, 0, "I10 lifecycle stopping observation while unwinding")
                }
                if phase == .commit { self.lifecycleActive(f, "failing commit \(rate)") }
                if phase == .restore {
                    restores += 1; self.lifecycleActive(f, "restore unwind \(rate)")
                }
            }
            refuses(.persistence) { try lifecycleCommand(owner, rate: rate) }
            XCTAssertEqual(reached, 1, "I10 lifecycle actual failed persistence shutdown hook \(rate)")
            XCTAssertEqual(restores, 1, "I10 lifecycle actual restore hook \(rate)")
            XCTAssertEqual(f.port.calls, [.capture, .stage, .validate, .commit, .restore])
            XCTAssertEqual(f.port.bytes, bytes); XCTAssertEqual(f.store.live, before.schema)
            XCTAssertEqual(f.store.revision, before.revision); XCTAssertEqual(owner.snapshot, before)
            XCTAssertEqual(f.uis.map(\.visibility), visibility, "I10 failed command never projects")
            XCTAssertEqual(notifications, 1, "I10 failed command has only initial observation")
            f.port.fail = nil
            lifecycleStopped(f, owner)
        }
    }

    func testI10LifecycleAlreadyStoppedRuntimeRefusesBothCommandsBeforePersistence() {
        let f = lifecycleFixture(); defer { f.cleanup() }; let owner = f.commands
        let before = owner.snapshot, bytes = f.port.bytes, visibility = f.uis.map(\.visibility)
        f.runtime.shutdown()
        XCTAssertTrue(f.runtime.isStopped)
        lifecycleRefused(f, owner)
        XCTAssertEqual(f.port.calls, [])
        XCTAssertEqual(f.port.bytes, bytes); XCTAssertEqual(f.store.live, before.schema)
        XCTAssertEqual(f.store.revision, before.revision); XCTAssertEqual(owner.snapshot, before)
        XCTAssertEqual(f.uis.map(\.visibility), visibility)
        f.app?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        lifecycleStopped(f, owner)
    }
}

extension TopbarIntegrationTests {
    private func temperatureController(_ f: Fixture) -> ModuleController {
        f.controllers.first { $0.module.category == .sensors }!
    }
    private func temperatureUI(_ f: Fixture) -> UI { f.uis[f.controllers.firstIndex { $0.module.category == .sensors }!] }
    private func finishTemperature(_ f: Fixture, value: Double = 65.25) {
        let source = f.source(.sensors)
        XCTAssertFalse(source.requests.isEmpty, "Independent fixture readiness: Sensors invocation exists")
        if let index = source.requests.indices.last {
            let t = f.now, wall = Date(timeIntervalSince1970: 1234)
            let payload = SensorsDetail(hidCapability: .available, cpuMaximum: FiniteNumber(value), cpuAverage: FiniteNumber(60), ssd: FiniteNumber(40.5), battery: FiniteNumber(30), fans: [])!
            let metric = MetricSample(id: MetricCatalog.standard.resolve("sensors.temperature")!, unit: .celsius, state: .available(FiniteNumber(value)!), capturedAt: t, displayTime: wall)!
            let detail = DetailSample(kind: .sensors, state: .available(.sensors(payload)), capturedAt: t, displayTime: wall, completeness: .complete)!
            source.finished.insert(index)
            XCTAssertTrue(source.terminals[index](MonitoringResult(samples: [metric, MetricSample(id: MetricCatalog.standard.resolve("sensors.fan-speed")!, unit: .count, state: .available(FiniteNumber(0)!), capturedAt: t, displayTime: wall)!], details: [detail])!))
            f.runtime.pulse()
        }
    }
    /// A unit chosen on a page, through the shared settings owner.
    private func choose(_ f: Fixture, _ unit: TemperatureUnit) {
        success { try f.commands.setTemperatureUnit(unit, expectedRevision: f.commands.snapshot.revision) }
    }
    func testTemperatureStoredFahrenheitStartupReachesStatus() {
        var schema = PreferencesSchema(); schema.temperature = "fahrenheit"; schema.visible = ["sensors"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp(); f.pulse(0); finishTemperature(f)
        XCTAssertNotNil(temperatureUI(f).snapshots.last, "Independent accepted-frame UI readiness")
        XCTAssertEqual(temperatureUI(f).snapshots.last?.barText,"149°F")
        XCTAssertTrue(temperatureUI(f).snapshots.last?.menuRows.contains("CPU (max)\t149 °F") == true)
        XCTAssertEqual(f.commands.snapshot.temperatureUnit,.fahrenheit)
    }
    func testTemperatureChoiceCommitsSharedOwnerSecondObserverAndRevertsDurably() {
        var schema = PreferencesSchema(); schema.visible = ["sensors"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp(); f.pulse(0); finishTemperature(f)
        let owner = f.commands
        var receipts: [TopbarSnapshot] = []
        let token = owner.observe { _, snapshot in receipts.append(snapshot) }
        defer { if let token { owner.removeObserver(token) } }
        let revision = owner.snapshot.revision
        choose(f, .fahrenheit)
        XCTAssertEqual(owner.snapshot.revision,revision + 1); XCTAssertEqual(f.store.live?.temperature,"fahrenheit")
        XCTAssertEqual(receipts.count,2); XCTAssertEqual(receipts.last?.temperatureUnit,.fahrenheit)
        XCTAssertEqual(temperatureUI(f).snapshots.last?.barText,"149°F")
        XCTAssertEqual(f.commands.snapshot.temperatureUnit,.fahrenheit)
        XCTAssertEqual(try? JSONDecoder().decode(PreferencesSchema.self, from: f.port.bytes!),f.store.live)
        let reopened = PreferencesStore(persistence: f.port); XCTAssertNoThrow(try reopened.open())
        XCTAssertEqual(reopened.live?.temperature,"fahrenheit")
        if let restored = reopened.live {
            let fresh = Fixture(restored); defer { fresh.cleanup() }
            fresh.startApp(); fresh.pulse(0); finishTemperature(fresh)
            XCTAssertEqual(temperatureUI(fresh).snapshots.last?.barText,"149°F","Fresh composition uses durable Fahrenheit")
            XCTAssertEqual(fresh.commands.snapshot.temperatureUnit,.fahrenheit)
        }
        choose(f, .celsius)
        XCTAssertEqual(f.store.live?.temperature,"celsius"); XCTAssertEqual(owner.snapshot.revision,revision + 2)
        XCTAssertEqual(temperatureUI(f).snapshots.last?.barText,"65°C")
        let reopenedC = PreferencesStore(persistence: f.port); XCTAssertNoThrow(try reopenedC.open())
        XCTAssertEqual(reopenedC.live?.temperature,"celsius")
    }
    func testTemperatureCachedModuleReformatDoesNotAcquireOrChangeDemandAndNextDeliveryStaysF() {
        var schema = PreferencesSchema(); schema.visible = ["sensors"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp(); f.pulse(0); finishTemperature(f)
        let starts = f.sources.map { $0.starts }, cancels = f.sources.map { $0.cancels }
        let pulse = f.pulseStarts, stops = f.pulseStops, projections = f.projectionCount
        let rates = f.commands.snapshot.rates
        success { try f.commands.setTemperatureUnit(.fahrenheit, expectedRevision: f.commands.snapshot.revision) }
        XCTAssertEqual(temperatureUI(f).snapshots.last?.barText,"149°F")
        XCTAssertEqual(f.sources.map { $0.starts },starts); XCTAssertEqual(f.sources.map { $0.cancels },cancels)
        XCTAssertEqual(f.pulseStarts,pulse); XCTAssertEqual(f.pulseStops,stops)
        XCTAssertEqual(f.projectionCount,projections); XCTAssertEqual(f.commands.snapshot.rates,rates)
        f.pulse(5); finishTemperature(f,value: 100)
        XCTAssertEqual(temperatureUI(f).snapshots.last?.barText,"212°F")
        let count = temperatureUI(f).applied
        success { try f.commands.setInterval(.cpuFast,requested: 3,expectedRevision: f.commands.snapshot.revision) }
        XCTAssertEqual(temperatureUI(f).applied,count,"Unrelated committed revisions do not reformat temperature")
        temperatureController(f).setShown(false)
        success { try f.commands.setTemperatureUnit(.celsius,expectedRevision: f.commands.snapshot.revision) }
        XCTAssertEqual(f.commands.snapshot.temperatureUnit,.celsius)
        temperatureController(f).setShown(true); f.pulse(10); finishTemperature(f,value: 0)
        XCTAssertEqual(temperatureUI(f).snapshots.last?.barText,"0°C")
    }
}

extension TopbarIntegrationTests {
    private final class TemperatureReplayOwner: TopbarCommands {
        var snapshot: TopbarSnapshot
        var callbacks: [UInt64:(UInt64,TopbarSnapshot)->Void] = [:]
        var removed: [UInt64] = []; var next: UInt64 = 0
        init(_ unit: String) { var s = PreferencesSchema(); s.temperature = unit; snapshot = .init(schema: s,revision: 0,rates: [:]) }
        func observe(_ receive: @escaping (UInt64,TopbarSnapshot)->Void) -> UInt64? { next += 1; callbacks[next] = receive; receive(next,snapshot); return next }
        func removeObserver(_ token: UInt64) { removed.append(token) }
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        var networkRequests: [(NetworkUnit,UInt64)] = []
        var networkFailure: TopbarCommandFailure?
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {
            networkRequests.append((unit,expectedRevision))
            if let networkFailure { throw networkFailure }
        }
        func emitNetwork(_ unit: String, temperature: String = "celsius", revision: UInt64) {
            var s = snapshot.schema; s.networkUnit = unit; s.temperature = temperature
            snapshot = .init(schema: s,revision: revision,rates: [:])
            callbacks.forEach { token,callback in callback(token,snapshot) }
        }
        func emit(_ unit: String, revision: UInt64) {
            var s = snapshot.schema; s.temperature = unit
            snapshot = .init(schema: s,revision: revision,rates: [:])
            callbacks.forEach { token,callback in callback(token,snapshot) }
        }
    }
    func testTemperatureModuleBindingRevisionZeroRebindReplayAndShutdownCleanup() {
        var schema = PreferencesSchema(); schema.visible = ["sensors"]
        let f = Fixture(schema); defer { f.cleanup() }; f.makeControllers(); f.project(schema); f.pulse(0); finishTemperature(f)
        let controller = temperatureController(f), ui = temperatureUI(f)
        let first = TemperatureReplayOwner("fahrenheit"), second = TemperatureReplayOwner("celsius")
        controller.bindTopbarCommands(first)
        XCTAssertEqual(first.callbacks.count,1)
        XCTAssertEqual(ui.snapshots.last?.barText,"149°F","Revision zero initial snapshot must apply synchronously")
        let count = ui.applied
        first.emit("fahrenheit",revision: 1)
        XCTAssertEqual(ui.applied,count,"Same unit at new revision must not redraw")
        first.emit("celsius",revision: 1)
        XCTAssertEqual(ui.applied,count,"Equal revision cannot redraw or replace current unit")
        controller.bindTopbarCommands(second)
        XCTAssertEqual(first.removed.count,1); XCTAssertEqual(second.callbacks.count,1)
        XCTAssertEqual(ui.snapshots.last?.barText,"65°C")
        first.emit("fahrenheit",revision: 100)
        XCTAssertEqual(ui.snapshots.last?.barText,"65°C","Replaced owner callback must be rejected")
        second.emit("fahrenheit",revision: 3)
        XCTAssertEqual(ui.snapshots.last?.barText,"149°F")
        second.emit("celsius",revision: 2)
        XCTAssertEqual(ui.snapshots.last?.barText,"149°F","Older revision cannot override newer committed presentation")
        controller.shutdown(); XCTAssertEqual(second.removed.count,1)
        let stopped = ui.applied; second.emit("celsius",revision: 4)
        XCTAssertEqual(ui.applied,stopped,"Shutdown rejects formerly registered callbacks")
    }
}

// Issue48 prospective owner and real-menu contracts. Transaction inner hooks require real setter wiring.
extension TopbarIntegrationTests {
    private func networkController(_ f: Fixture) -> ModuleController {
        f.controllers.first { $0.module.category == .network }!
    }
    private func networkUI(_ f: Fixture) -> UI { f.uis[f.controllers.firstIndex { $0.module.category == .network }!] }
    private func finishNetwork(_ f: Fixture, value: Double = 1250) {
        let source = f.source(.networkFast)
        XCTAssertFalse(source.requests.isEmpty,"Independent fixture readiness: Network invocation exists")
        if let index = source.requests.indices.last {
            let t = f.now, wall = Date(timeIntervalSince1970: 1234)
            let payload = NetworkTrafficDetail(downRate: FiniteNumber(value),upRate: FiniteNumber(125000),totalIn: 1_000_000,totalOut: 2_000_000,coverage: .complete)!
            let samples = [("network.download-rate",value),("network.upload-rate",125000.0)].map {
                MetricSample(id: MetricCatalog.standard.resolve($0.0)!,unit: .bytesPerSecond,state: .available(FiniteNumber($0.1)!),capturedAt: t,displayTime: wall)!
            }
            let detail = DetailSample(kind: .networkTraffic,state: .available(.networkTraffic(payload)),capturedAt: t,displayTime: wall,completeness: .complete)!
            source.finished.insert(index)
            XCTAssertTrue(source.terminals[index](MonitoringResult(samples: samples,details: [detail])!))
            f.runtime.pulse()
        }
    }
    /// A unit chosen on a page, through the shared settings owner.
    private func choose(_ f: Fixture, _ unit: NetworkUnit) {
        success { try f.commands.setNetworkUnit(unit, expectedRevision: f.commands.snapshot.revision) }
    }
    func testNetworkStoredBitsStartupReachesStatus() {
        var schema = PreferencesSchema(); schema.networkUnit = "bits"; schema.visible = ["network"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp(); f.pulse(0); finishNetwork(f)
        XCTAssertNotNil(networkUI(f).snapshots.last, "Independent accepted-frame UI readiness")
        XCTAssertEqual(networkUI(f).snapshots.last?.barText,"↓ 10 Kb/s ↑ 1.0 Mb/s")
        XCTAssertTrue(networkUI(f).snapshots.last?.menuRows.contains("Download\t10 Kb/s") == true)
        XCTAssertEqual(f.commands.snapshot.networkUnit,.bits)
    }
    func testNetworkChoiceCommitsSharedOwnerSecondObserverAndRevertsDurably() {
        var schema = PreferencesSchema(); schema.visible = ["network"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp(); f.pulse(0); finishNetwork(f)
        let owner = f.commands
        var receipts: [TopbarSnapshot] = []
        let token = owner.observe { _, snapshot in receipts.append(snapshot) }
        defer { if let token { owner.removeObserver(token) } }
        let revision = owner.snapshot.revision
        choose(f, .bits)
        XCTAssertEqual(owner.snapshot.revision,revision + 1); XCTAssertEqual(f.store.live?.networkUnit,"bits")
        XCTAssertEqual(receipts.count,2); XCTAssertEqual(receipts.last?.networkUnit,.bits)
        XCTAssertEqual(networkUI(f).snapshots.last?.barText,"↓ 10 Kb/s ↑ 1.0 Mb/s")
        XCTAssertEqual(f.commands.snapshot.networkUnit,.bits)
        XCTAssertEqual(try? JSONDecoder().decode(PreferencesSchema.self, from: f.port.bytes!),f.store.live)
        let reopened = PreferencesStore(persistence: f.port); XCTAssertNoThrow(try reopened.open())
        XCTAssertEqual(reopened.live?.networkUnit,"bits")
        if let restored = reopened.live {
            let fresh = Fixture(restored); defer { fresh.cleanup() }
            fresh.startApp(); fresh.pulse(0); finishNetwork(fresh)
            XCTAssertEqual(networkUI(fresh).snapshots.last?.barText,"↓ 10 Kb/s ↑ 1.0 Mb/s","Fresh composition uses durable Bits")
            XCTAssertEqual(fresh.commands.snapshot.networkUnit,.bits)
        }
        choose(f, .bytes)
        XCTAssertEqual(f.store.live?.networkUnit,"bytes"); XCTAssertEqual(owner.snapshot.revision,revision + 2)
        XCTAssertEqual(networkUI(f).snapshots.last?.barText,"↓ 1 KB/s ↑ 0.1 MB/s")
        let reopenedC = PreferencesStore(persistence: f.port); XCTAssertNoThrow(try reopenedC.open())
        XCTAssertEqual(reopenedC.live?.networkUnit,"bytes")
    }
    func testNetworkCachedModuleReformatDoesNotAcquireOrChangeDemandAndNextDeliveryStaysBits() {
        var schema = PreferencesSchema(); schema.visible = ["network"]
        let f = Fixture(schema); defer { f.cleanup() }; f.startApp(); f.pulse(0); finishNetwork(f)
        let starts = f.sources.map { $0.starts }, cancels = f.sources.map { $0.cancels }
        let pulse = f.pulseStarts, stops = f.pulseStops, projections = f.projectionCount
        let rates = f.commands.snapshot.rates
        success { try f.commands.setNetworkUnit(.bits, expectedRevision: f.commands.snapshot.revision) }
        XCTAssertEqual(networkUI(f).snapshots.last?.barText,"↓ 10 Kb/s ↑ 1.0 Mb/s")
        XCTAssertEqual(f.sources.map { $0.starts },starts); XCTAssertEqual(f.sources.map { $0.cancels },cancels)
        XCTAssertEqual(f.pulseStarts,pulse); XCTAssertEqual(f.pulseStops,stops)
        XCTAssertEqual(f.projectionCount,projections); XCTAssertEqual(f.commands.snapshot.rates,rates)
        f.pulse(5); finishNetwork(f,value: 2500)
        XCTAssertEqual(networkUI(f).snapshots.last?.barText,"↓ 20 Kb/s ↑ 1.0 Mb/s")
        let count = networkUI(f).applied
        success { try f.commands.setInterval(.cpuFast,requested: 3,expectedRevision: f.commands.snapshot.revision) }
        XCTAssertEqual(networkUI(f).applied,count,"Unrelated committed revisions do not reformat network")
        networkController(f).setShown(false)
        success { try f.commands.setNetworkUnit(.bytes,expectedRevision: f.commands.snapshot.revision) }
        XCTAssertEqual(f.commands.snapshot.networkUnit,.bytes)
        networkController(f).setShown(true); f.pulse(10); finishNetwork(f,value: 0)
        XCTAssertEqual(networkUI(f).snapshots.last?.barText,"↓ 0 B/s ↑ 0.1 MB/s")
    }
}

extension TopbarIntegrationTests {
    func testNetworkFakeCommittedCacheCrossUnitRevisionRebindHiddenAndLateCallbacks() {
        var schema = PreferencesSchema(); schema.visible = ["network","sensors"]
        let f = Fixture(schema); defer { f.cleanup() }; f.makeControllers(); f.project(schema); f.pulse(0)
        finishNetwork(f); finishTemperature(f)
        let controller = networkController(f), ui = networkUI(f), sensor = temperatureController(f), sensorUI = temperatureUI(f)
        let first = TemperatureReplayOwner("celsius"), second = TemperatureReplayOwner("celsius")
        first.emitNetwork("bits",revision: 0)
        controller.bindTopbarCommands(first); sensor.bindTopbarCommands(first)
        XCTAssertEqual(first.callbacks.count,2,"One observer per consumer, shared preference owner")
        XCTAssertEqual(ui.snapshots.last?.barLines,["↓ 10 Kb/s","↑ 1.0 Mb/s"],"Revision zero committed-shaped fake bypasses inert setter")
        let networkCount = ui.applied
        first.emitNetwork("bits",temperature: "fahrenheit",revision: 1)
        XCTAssertEqual(ui.applied,networkCount,"Temperature-only changes cannot redraw Network")
        XCTAssertEqual(sensorUI.snapshots.last?.barText,"149°F")
        let sensorCount = sensorUI.applied
        first.emitNetwork("bytes",temperature: "fahrenheit",revision: 2)
        XCTAssertEqual(ui.snapshots.last?.barLines,["↓ 1 KB/s","↑ 0.1 MB/s"])
        XCTAssertEqual(sensorUI.applied,sensorCount,"Network-only change cannot redraw Sensors")
        let count = ui.applied
        first.emitNetwork("bits",revision: 2); first.emitNetwork("bits",revision: 1)
        XCTAssertEqual(ui.applied,count,"Equal and older snapshots are rejected")
        let starts = f.sources.map { $0.starts }, cancels = f.sources.map { $0.cancels }
        first.emitNetwork("bits",temperature: "fahrenheit",revision: 3)
        XCTAssertEqual(ui.snapshots.last?.barLines,["↓ 10 Kb/s","↑ 1.0 Mb/s"])
        XCTAssertEqual(f.sources.map { $0.starts },starts); XCTAssertEqual(f.sources.map { $0.cancels },cancels)
        controller.bindTopbarCommands(second)
        XCTAssertEqual(first.removed.count,1); XCTAssertEqual(second.callbacks.count,1)
        XCTAssertEqual(ui.snapshots.last?.barLines,["↓ 1 KB/s","↑ 0.1 MB/s"])
        first.emitNetwork("bits",revision: 100)
        XCTAssertEqual(ui.snapshots.last?.barLines,["↓ 1 KB/s","↑ 0.1 MB/s"],"Late removed binding cannot win")
        controller.setShown(false); let hiddenCount = ui.applied, hiddenStarts = f.sources.map { $0.starts }
        second.emitNetwork("bits",revision: 1)
        XCTAssertEqual(ui.applied,hiddenCount,"Hidden cache is cleared; unit edit causes no numeric apply")
        XCTAssertEqual(f.sources.map { $0.starts },hiddenStarts)
        controller.setShown(true); f.pulse(5); finishNetwork(f,value: 2500)
        XCTAssertEqual(ui.snapshots.last?.barLines,["↓ 20 Kb/s","↑ 1.0 Mb/s"])
        controller.shutdown(); XCTAssertEqual(second.removed.count,1)
        let stopped = ui.applied; second.emitNetwork("bytes",revision: 50)
        XCTAssertEqual(ui.applied,stopped)
    }
    func testNetworkSnapshotDefensiveDecodeIsIndependentOfCommand() {
        var schema = PreferencesSchema()
        for (raw,expected) in [("bytes",NetworkUnit.bytes),("bits",.bits),("future",.bytes)] {
            schema.networkUnit = raw
            XCTAssertEqual(TopbarSnapshot(schema: schema,revision: 0,rates: [:]).networkUnit,expected)
        }
    }
}

extension TopbarIntegrationTests {
}

extension TopbarIntegrationTests {
    // MARK: - Every owner command (Issue59 PR 3–4)

    /// One valid change per owner command; `projects` marks commands that re-project visibility.
    private struct OwnerCommand {
        let name: String
        let projects: Bool
        /// Re-applies the value the default schema already has.
        let current: (TopbarController, UInt64) throws -> Void
        let run: (TopbarController, UInt64) throws -> Void
    }
    private var ownerCommands: [OwnerCommand] {
        let minimum = SourceCapability.forSource(.cpuFast).minimumInterval
        return [
            OwnerCommand(name: "setVisible", projects: true,
                         current: { try $0.setVisible("gpu", visible: true, expectedRevision: $1) }) { try $0.setVisible("gpu", visible: false, expectedRevision: $1) },
            OwnerCommand(name: "setInterval", projects: false,
                         current: { try $0.setInterval(.cpuFast, requested: minimum, expectedRevision: $1) }) { try $0.setInterval(.cpuFast, requested: 4, expectedRevision: $1) },
            OwnerCommand(name: "setTemperatureUnit", projects: false,
                         current: { try $0.setTemperatureUnit(.celsius, expectedRevision: $1) }) { try $0.setTemperatureUnit(.fahrenheit, expectedRevision: $1) },
            OwnerCommand(name: "setNetworkUnit", projects: false,
                         current: { try $0.setNetworkUnit(.bytes, expectedRevision: $1) }) { try $0.setNetworkUnit(.bits, expectedRevision: $1) },
            OwnerCommand(name: "setMode", projects: true,
                         current: { try $0.setMode(.separate, expectedRevision: $1) }) { try $0.setMode(.combined, expectedRevision: $1) },
            OwnerCommand(name: "setCombinedOrder", projects: true,
                         current: { try $0.setCombinedOrder(PreferencesSchema.categories, expectedRevision: $1) }) { try $0.setCombinedOrder(["battery", "cpu"], expectedRevision: $1) }]
    }
    /// Decoded saved settings; raw bytes aren't compared because dictionary encoding order may vary.
    private func saved(_ port: Port) -> PreferencesSchema? {
        port.bytes.flatMap { try? JSONDecoder().decode(PreferencesSchema.self, from: $0) }
    }

    func testOwnerCommandsRollBackEachStorageFailureAndRetryMatchesCleanRun() {
        let order: [Port.Phase] = [.capture, .stage, .validate, .commit]
        for command in ownerCommands {
            for phase in order {
                let f = Fixture(); defer { f.cleanup() }; f.makeControllers(); f.project(f.store.live!)
                let token = f.runtime.subscribe(category: .cpu) { _ in }
                f.pulse(0); f.source(.cpuFast).finish(0); f.pulse(0)
                let owner = f.directOwner, id = "\(command.name) \(phase)"
                let frames = token.map { f.runtime.frames(for: $0) } ?? []
                XCTAssertFalse(frames.isEmpty, "\(id): accepted frame prerequisite reached")
                let before = owner.snapshot, bytes = f.port.bytes, projections = f.projectionCount
                let ui = f.uis.map(\.visibility), applied = f.uis.map(\.applied)
                let starts = f.sources.map(\.starts), cancels = f.sources.map(\.cancels)
                let deadline = f.service.diagnostics(.cpuFast).nextDeadline
                var receipts = 0, projectedBeforePublish = true
                var first: [TopbarSnapshot] = [], second: [TopbarSnapshot] = []
                _ = owner.observe { _, snapshot in
                    receipts += 1; first.append(snapshot)
                    if snapshot.revision > before.revision { projectedBeforePublish = f.projectionCount == projections + 1 }
                }
                _ = owner.observe { _, snapshot in second.append(snapshot) }
                f.port.fail = phase
                refuses(.persistence) { try command.run(owner, before.revision) }
                XCTAssertEqual(f.port.calls, Array(order.prefix(through: order.firstIndex(of: phase)!)) + (phase == .capture ? [] : [.restore]),
                               "\(id): failing phase reached, then rolled back")
                XCTAssertEqual(owner.snapshot, before, id); XCTAssertEqual(f.store.live, before.schema, id)
                XCTAssertEqual(f.store.revision, before.revision, id); XCTAssertEqual(f.port.bytes, bytes, id)
                XCTAssertEqual(f.projectionCount, projections, "\(id): nothing projected")
                XCTAssertEqual(receipts, 1, "\(id): nothing published")
                XCTAssertEqual(f.sources.map(\.starts), starts, id); XCTAssertEqual(f.sources.map(\.cancels), cancels, id)
                XCTAssertEqual(f.service.diagnostics(.cpuFast).nextDeadline, deadline, id)
                XCTAssertEqual(f.uis.map(\.visibility), ui, id); XCTAssertEqual(f.uis.map(\.applied), applied, id)
                if let token { XCTAssertEqual(f.runtime.frames(for: token), frames, id); f.runtime.unsubscribe(token) }

                f.port.fail = nil
                success { try command.run(owner, owner.snapshot.revision) }
                let clean = Fixture(); defer { clean.cleanup() }
                success { try command.run(clean.directOwner, clean.directOwner.snapshot.revision) }
                XCTAssertEqual(owner.snapshot, clean.directOwner.snapshot, "\(id): retry matches a clean run")
                XCTAssertEqual(owner.snapshot.revision, before.revision + 1, "\(id): retry commits once")
                XCTAssertEqual(f.store.live, clean.store.live, id); XCTAssertEqual(saved(f.port), saved(clean.port), id)
                let reopened = PreferencesStore(persistence: f.port)
                XCTAssertNoThrow(try reopened.open()); XCTAssertEqual(reopened.live, owner.snapshot.schema, "\(id): saved durably")
                XCTAssertEqual(f.projectionCount, projections + (command.projects ? 1 : 0), id); XCTAssertEqual(receipts, 2, id)
                XCTAssertTrue(projectedBeforePublish || !command.projects, "\(id): projection completes before publication")
                XCTAssertEqual(f.sources.map(\.starts), starts, "\(id): a successful command never starts a read itself")
                XCTAssertEqual(first, second, "\(id): every observer sees the same snapshots")
                XCTAssertEqual(first.map(\.revision), [before.revision, before.revision + 1], id)
                XCTAssertEqual(first.last, owner.snapshot, id)
            }
        }
    }

    func testOwnerCommandsRefuseStaleNestedAndStoppedWithoutSideEffects() {
        for command in ownerCommands {
            let f = Fixture(); defer { f.cleanup() }
            let owner = f.directOwner, before = owner.snapshot, calls = f.port.calls, bytes = f.port.bytes
            var receipts = 0; _ = owner.observe { _, _ in receipts += 1 }
            refuses(.staleRevision) { try command.run(owner, before.revision + 1) }
            XCTAssertEqual(owner.snapshot, before, command.name); XCTAssertEqual(f.store.live, before.schema, command.name)
            XCTAssertEqual(f.port.calls, calls, command.name); XCTAssertEqual(f.port.bytes, bytes, command.name)
            XCTAssertEqual(f.projectionCount, 0, command.name); XCTAssertEqual(receipts, 1, command.name)

            for hook in ["persistence", "projection", "publication"] where hook != "projection" || command.projects {
                let g = Fixture(); defer { g.cleanup() }
                let nestedOwner = g.directOwner, start = nestedOwner.snapshot.revision, id = "\(command.name) during \(hook)"
                var nested: Error?, reached = 0, receipts = 0
                var sideEffectFree = false
                let nestedCall = {
                    // Enter once: without the busy guard this would otherwise recurse forever.
                    guard reached == 0 else { return }
                    reached += 1
                    let snapshot = nestedOwner.snapshot, live = g.store.live, revision = g.store.revision
                    let bytes = g.port.bytes, calls = g.port.calls, projections = g.projectionCount, published = receipts
                    do { try command.run(nestedOwner, nestedOwner.snapshot.revision) } catch { nested = error }
                    sideEffectFree = nestedOwner.snapshot == snapshot && g.store.live == live && g.store.revision == revision
                        && g.port.bytes == bytes && g.port.calls == calls && g.projectionCount == projections && receipts == published
                }
                _ = nestedOwner.observe { _, snapshot in
                    receipts += 1
                    if hook == "publication" && snapshot.revision > start { nestedCall() }
                }
                if hook == "persistence" { g.port.hook = { if $0 == .stage { nestedCall() } } }
                if hook == "projection" { g.projectionHook = nestedCall }
                success { try command.run(nestedOwner, start) }
                XCTAssertEqual(reached, 1, "\(id): hook reached")
                XCTAssertEqual(nested as? TopbarCommandFailure, .busy, id)
                XCTAssertTrue(sideEffectFree, "\(id): refused nested command changed nothing")
                XCTAssertEqual(g.port.calls.filter { $0 == .commit }.count, 1, "\(id): only the outer command saved")
                XCTAssertEqual(nestedOwner.snapshot.revision, start + 1, id)
            }

            // Re-applying the current value still runs a full transaction and still refuses a nested call.
            let same = Fixture(); defer { same.cleanup() }
            let sameOwner = same.directOwner, sameBefore = sameOwner.snapshot
            var sameReached = false, sameNested: Error?
            same.port.hook = { phase in
                guard phase == .stage, !sameReached else { return }
                sameReached = true
                do { try command.current(sameOwner, sameOwner.snapshot.revision) } catch { sameNested = error }
            }
            success { try command.current(sameOwner, sameBefore.revision) }
            XCTAssertTrue(sameReached, "\(command.name) current value: stage reached")
            XCTAssertEqual(sameNested as? TopbarCommandFailure, .busy, "\(command.name) current value")
            XCTAssertEqual(saved(same.port), sameBefore.schema, "\(command.name) current value: saved settings unchanged")
            XCTAssertEqual(same.store.live, sameBefore.schema, command.name)

            let stopped = Fixture(); defer { stopped.cleanup() }
            let stoppedOwner = stopped.directOwner, stoppedBefore = stoppedOwner.snapshot
            stoppedOwner.shutdown()
            XCTAssertThrowsError(try command.run(stoppedOwner, stoppedOwner.snapshot.revision)) {
                XCTAssertEqual($0 as? TopbarCommandFailure, .unavailable, "\(command.name) after shutdown")
            }
            let halted = Fixture(); defer { halted.cleanup() }
            let haltedOwner = halted.directOwner, haltedBefore = haltedOwner.snapshot
            var haltedReceipts = 0; _ = haltedOwner.observe { _, _ in haltedReceipts += 1 }
            halted.runtime.shutdown()
            XCTAssertThrowsError(try command.run(haltedOwner, haltedOwner.snapshot.revision)) {
                XCTAssertEqual($0 as? TopbarCommandFailure, .unavailable, "\(command.name) on stopped runtime")
            }
            for (fixture, snapshot, owner) in [(stopped, stoppedBefore, stoppedOwner), (halted, haltedBefore, haltedOwner)] {
                XCTAssertEqual(fixture.port.calls, [], command.name); XCTAssertEqual(owner.snapshot, snapshot, command.name)
                XCTAssertEqual(fixture.store.live, snapshot.schema, command.name); XCTAssertEqual(fixture.projectionCount, 0, command.name)
            }
            XCTAssertEqual(haltedReceipts, 1, "\(command.name): nothing published on a stopped runtime")
        }
    }

    func testOwnerCommandRestoreFailureLocksEveryFurtherEdit() {
        for command in ownerCommands {
            let f = Fixture(); defer { f.cleanup() }; f.makeControllers(); f.project(f.store.live!)
            let owner = f.directOwner, before = owner.snapshot, ui = f.uis.map(\.visibility)
            var receipts = 0; _ = owner.observe { _, _ in receipts += 1 }
            f.port.fail = .commit; f.port.failRestore = true
            refuses(.recoveryRequired) { try command.run(owner, before.revision) }
            XCTAssertTrue(f.port.calls.contains(.restore), "\(command.name): restore attempted")
            XCTAssertTrue(f.store.recoveryRequired, command.name); XCTAssertNotNil(f.store.recoverySnapshot, command.name)
            XCTAssertEqual(f.store.live, before.schema, command.name)
            XCTAssertEqual(owner.snapshot, before, command.name); XCTAssertEqual(receipts, 1, command.name)
            XCTAssertEqual(f.uis.map(\.visibility), ui, command.name); XCTAssertEqual(f.count(.gpuFast), 1, command.name)
            f.port.fail = nil; f.port.failRestore = false
            let calls = f.port.calls
            for other in ownerCommands {
                refuses(.recoveryRequired) { try other.run(owner, before.revision) }
            }
            XCTAssertEqual(f.port.calls, calls, command.name); XCTAssertEqual(f.projectionCount, 0, command.name)
            XCTAssertEqual(owner.snapshot, before, command.name); XCTAssertEqual(receipts, 1, command.name)
        }
    }

    /// Through the real app composition: a failed unit change keeps the status text,
    /// rolls back the partial write, and a retry shows the new unit.
    func testUnitCommandStorageFailureKeepsDisplayThenRetryShowsNewUnit() {
        struct UnitCase {
            let name: String, changedText: String
            let finish: (Fixture) -> Void, ui: (Fixture) -> UI
            let change: (any TopbarCommands, UInt64) throws -> Void, stored: (PreferencesSchema?) -> String?, target: String
        }
        let cases = [
            UnitCase(name: "temperature", changedText: "149°F",
                     finish: { self.finishTemperature($0) }, ui: { self.temperatureUI($0) },
                     change: { try $0.setTemperatureUnit(.fahrenheit, expectedRevision: $1) }, stored: { $0?.temperature }, target: "fahrenheit"),
            UnitCase(name: "network", changedText: "↓ 10 Kb/s ↑ 1.0 Mb/s",
                     finish: { self.finishNetwork($0) }, ui: { self.networkUI($0) },
                     change: { try $0.setNetworkUnit(.bits, expectedRevision: $1) }, stored: { $0?.networkUnit }, target: "bits")]
        for unit in cases {
            for phase in [Port.Phase.stage, .validate, .commit] {
                let f = Fixture(); defer { f.cleanup() }; f.startApp(); f.pulse(0); unit.finish(f)
                let id = "\(unit.name) \(phase)", bytes = f.port.bytes, snapshot = f.commands.snapshot
                let output = unit.ui(f).snapshots.last?.barText
                var receipts = 0; _ = f.commands.observe { _, _ in receipts += 1 }
                f.port.fail = phase; f.port.calls.removeAll()
                refuses(.persistence) { try unit.change(f.commands, snapshot.revision) }
                XCTAssertTrue(f.port.calls.contains(phase), "\(id): failing phase reached")
                XCTAssertTrue(f.port.calls.contains(.restore), "\(id): partial write rolled back")
                XCTAssertEqual(f.port.bytes, bytes, id); XCTAssertEqual(f.commands.snapshot, snapshot, id)
                XCTAssertEqual(f.store.live, snapshot.schema, id); XCTAssertEqual(receipts, 1, id)
                XCTAssertEqual(unit.ui(f).snapshots.last?.barText, output, "\(id): status text unchanged")
                f.port.fail = nil
                success { try unit.change(f.commands, snapshot.revision) }
                XCTAssertEqual(f.commands.snapshot.revision, snapshot.revision + 1, id)
                XCTAssertEqual(unit.stored(f.store.live), unit.target, id); XCTAssertEqual(receipts, 2, id)
                XCTAssertEqual(unit.ui(f).snapshots.last?.barText, unit.changedText, "\(id): retry shows the new unit")
            }
        }
    }

    /// Commands outside the I10 lifecycle tests: a shutdown requested mid-persistence waits for the
    /// command (commit or rollback) and only then stops the runtime.
    func testShutdownDuringPersistenceWaitsForUnitAndModeCommands() {
        for command in ownerCommands where !["setVisible", "setInterval"].contains(command.name) {
            for fails in [false, true] {
                let f = Fixture(); defer { f.cleanup() }
                let owner = f.directOwner, before = owner.snapshot, id = "\(command.name) fails=\(fails)"
                var entered = false, restored = false, nested: Error?
                f.port.fail = fails ? .commit : nil
                f.port.hook = { phase in
                    if phase == .restore { restored = true }
                    guard phase == .stage, !entered else { return }
                    entered = true
                    do { try command.run(owner, before.revision) } catch { nested = error }
                    owner.shutdown(afterCommands: { f.runtime.shutdown() })
                    XCTAssertFalse(f.runtime.isStopped, "\(id): persistence finishes before deferred shutdown")
                }
                if fails { refuses(.persistence) { try command.run(owner, before.revision) } }
                else { success { try command.run(owner, before.revision) } }
                let clean = Fixture(); defer { clean.cleanup() }
                success { try command.run(clean.directOwner, clean.directOwner.snapshot.revision) }
                XCTAssertTrue(entered, "\(id): stage reached"); XCTAssertEqual(nested as? TopbarCommandFailure, .busy, id)
                XCTAssertEqual(restored, fails, "\(id): rollback runs only on failure")
                XCTAssertEqual(f.store.live, fails ? before.schema : clean.store.live, id)
                XCTAssertEqual(owner.snapshot.revision, before.revision + (fails ? 0 : 1), id)
                XCTAssertTrue(f.runtime.isStopped, "\(id): deferred shutdown completes after the command")
            }
        }
    }

    /// No direct runtime configuration here: only the owner's command may change the cadence.
    func testSetIntervalAloneChangesTheNextReadTime() {
        let f = Fixture(); defer { f.cleanup() }
        f.makeControllers(); f.project(f.store.live!)
        let minimum = SourceCapability.forSource(.cpuFast).minimumInterval
        f.pulse(0)
        for source in f.sources { for index in source.requests.indices where !source.finished.contains(index) { source.finish(index) } }
        f.pulse(0)
        XCTAssertEqual(f.source(.cpuFast).starts, [0])
        success { try f.directOwner.setInterval(.cpuFast, requested: minimum * 4, expectedRevision: f.directOwner.snapshot.revision) }
        f.pulse(minimum * 2)
        XCTAssertEqual(f.source(.cpuFast).starts, [0], "The old rate would have read again here")
        f.pulse(minimum * 4)
        XCTAssertEqual(f.source(.cpuFast).starts, [0, minimum * 4], "The new rate reads here")
    }
}

private extension FakeSource {
    /// Topbar fixture readings: every metric is 25; only battery charge carries a detail.
    var starts: [Double] { startTimes }
    @discardableResult func finish(_ index: Int, at: Double? = nil) -> Bool {
        guard requests.indices.contains(index) else { return false }
        finished.insert(index)
        let request = requests[index], time = at ?? now(), wall = Date(timeIntervalSince1970: 1234)
        let samples = request.metrics.map {
            MetricSample(id: $0, unit: Self.unit($0), state: .available(FiniteNumber(25)!), capturedAt: time, displayTime: wall)!
        }
        let details = request.details.map { kind -> DetailSample in
            let state: DetailState<ModuleDetail>
            if kind == .batteryCharge {
                state = .available(.batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: FiniteNumber(50)!, charging: false)!))
            } else { state = .unavailable(.failed) }
            return DetailSample(kind: kind, state: state, capturedAt: time, displayTime: wall, completeness: .complete)!
        }
        return terminals[index](MonitoringResult(samples: samples, details: details)!)
    }
}

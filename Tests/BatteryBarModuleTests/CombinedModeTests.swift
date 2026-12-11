import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue51 combined menu-bar mode, driven through the shared owner as the pages do.
/// Synthetic persistence and sources only; no status items or native settings.
final class CombinedModeTests: XCTestCase {
    private typealias Port = FakePreferencesStorage
    private typealias Source = FakeSource
    private typealias SeparateUI = ModuleUIRecorder
    private final class CombinedUI {
        var visibility: [Bool] = []
        var blocks: [[CombinedBlock]] = []
        var hooks: CombinedStatusItemUI {
            .init(setVisible: { self.visibility.append($0) }, apply: { blocks, _ in self.blocks.append(blocks) })
        }
        var shown: Bool { visibility.last ?? false }
        var categories: [ModuleCategory]? { blocks.last?.map(\.category) }
        func lines(_ category: ModuleCategory) -> [String]? { blocks.last?.first { $0.category == category }?.lines }
    }
    private final class Fixture {
        var now: Double = 0
        let sources = SourceID.allCases.map { id -> Source in let s = Source(id); s.cancelRecording = .ignored; return s }
        let port: Port
        let store: PreferencesStore
        let combinedUI = CombinedUI()
        var controllers: [ModuleController] = []
        var uis: [String: SeparateUI] = [:]
        var combined: CombinedStatusItemController!
        var app: AppDelegate!
        lazy var service = MonitoringService(sources: sources, clock: { self.now })
        /// Runs once at the runtime's next clock read; used to finish a read mid-switch.
        var onNextClock: (() -> Void)?
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in {} }, clock: {
            if let hook = self.onNextClock { self.onNextClock = nil; hook() }
            return self.now
        })
        init(_ schema: PreferencesSchema = PreferencesSchema(), port existing: Port? = nil) {
            port = existing ?? { let p = Port(schema); p.emptyRestoreIsNil = false; return p }(); store = PreferencesStore(persistence: port)
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            let modules = AppDelegate.makeModules(driver: runtime, identify: nil)
            controllers = modules.map { module in
                let ui = SeparateUI(); uis[module.title] = ui
                return ModuleController(module: module, runtime: runtime, ui: ui.hooks)
            }
            combined = CombinedStatusItemController(modules: modules, runtime: runtime, ui: combinedUI.hooks,
                actions: .init(openMainWindow: {}, refreshAll: {}, quit: {}))
            app = AppDelegate(preferences: store, runtime: runtime, controllers: controllers, combined: combined)
            XCTAssertNoThrow(try app.startMonitoring())
        }
        var owner: any TopbarCommands { app.topbarCommands! }
        var schema: PreferencesSchema { owner.snapshot.schema }
        func separate(_ title: String) -> ModuleController { controllers.first { $0.module.title == title }! }
        /// A change made on a page, through the shared settings owner.
        func change(file: StaticString = #filePath, line: UInt = #line, _ edit: (MenuBarModeCommands, UInt64) throws -> Void) {
            guard let commands = owner as? MenuBarModeCommands else { return XCTFail("No mode owner", file: file, line: line) }
            XCTAssertNoThrow(try edit(commands, owner.snapshot.revision), file: file, line: line)
        }
        func switchTo(_ mode: MenuBarMode) { change { try $0.setMode(mode, expectedRevision: $1) } }
        func combine(_ keys: [String]) { change { try $0.setCombinedOrder(keys, expectedRevision: $1) } }
        func shown(_ title: String) -> Bool { uis[title]?.visibility.last ?? true }
        /// Physical reads started by the fake sources, not registered demands.
        var reads: [Int] { sources.map(\.requests.count) }
        func reads(_ id: SourceID) -> Int { sources.first { $0.source == id }!.requests.count }
        /// Start due acquisitions, complete them, then deliver accepted frames.
        func deliver(at time: Double) {
            now = time; runtime.pulse()
            sources.forEach { $0.finishPending() }
            runtime.pulse()
        }
        func cleanup() {
            (owner as? TopbarController)?.shutdown()
            controllers.forEach { $0.shutdown() }; combined.shutdown(); runtime.shutdown()
            sources.forEach { $0.finishPending() }
        }
    }

    /// Guards against comparing two placeholders: a real reading contains digits.
    private func reading(_ lines: [String]?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(lines?.joined().contains(where: \.isNumber) ?? false, "Expected a real reading, got \(String(describing: lines))", file: file, line: line)
    }

    func testSwitchingToCombinedShowsSelectedInOrderAndSeparateRestoresEarlierItems() {
        var schema = PreferencesSchema()
        schema.visible = ["cpu", "network"]
        schema.combinedOrder = ["battery", "cpu", "memory"]
        let f = Fixture(schema); defer { f.cleanup() }
        XCTAssertFalse(f.combinedUI.shown, "Combined item stays hidden in separate mode")
        XCTAssertTrue(f.shown("CPU")); XCTAssertFalse(f.shown("GPU"))

        f.switchTo(.combined)
        XCTAssertEqual(f.owner.snapshot.mode, .combined)
        XCTAssertTrue(f.combinedUI.shown)
        XCTAssertEqual(f.combinedUI.categories, [.battery, .cpu, .ram])
        XCTAssertTrue(f.controllers.allSatisfy { !f.shown($0.module.title) }, "Separate items hide")

        f.switchTo(.separate)
        XCTAssertEqual(f.owner.snapshot.mode, .separate)
        XCTAssertFalse(f.combinedUI.shown)
        XCTAssertEqual(f.controllers.filter { f.shown($0.module.title) }.map(\.module.title), ["CPU", "Network"])
        XCTAssertEqual(f.schema.visible, ["cpu", "network"], "Separate settings unchanged")
        XCTAssertEqual(f.schema.separateOrder, PreferencesSchema.categories)
        XCTAssertEqual(f.schema.combinedOrder, ["battery", "cpu", "memory"], "Combined choice kept for next switch")
    }

    /// B9: the battery block is the charge icon; its line is the tooltip text.
    func testTheBatteryBlockCarriesTheChargeIcon() {
        var schema = PreferencesSchema()
        schema.mode = "combined"; schema.combinedOrder = ["battery", "cpu"]
        let f = Fixture(schema); defer { f.cleanup() }
        f.deliver(at: 1)
        let blocks = f.combinedUI.blocks.last ?? []
        XCTAssertEqual(blocks.first { $0.category == .battery }?.glyph, BarGlyph(fill: nil, tone: .normal, noBattery: false),
                       "No charge reading yet: an empty outline")
        XCTAssertEqual(f.combinedUI.lines(.battery), ["Charge –"])
        XCTAssertNil(blocks.first { $0.category == .cpu }?.glyph, "Other blocks stay text")
    }

    func testCombinedItemsAndOrderFollowTheSavedChoiceWithoutTouchingSeparateSettings() {
        var schema = PreferencesSchema()
        schema.visible = ["gpu"]; schema.mode = "combined"; schema.combinedOrder = ["cpu", "network"]
        let f = Fixture(schema); defer { f.cleanup() }
        XCTAssertEqual(f.combinedUI.categories, [.cpu, .network])

        f.combine(["cpu", "network", "battery"])
        XCTAssertEqual(f.combinedUI.categories, [.cpu, .network, .battery], "An included item appears")
        f.combine(["battery", "cpu", "network"])
        XCTAssertEqual(f.combinedUI.categories, [.battery, .cpu, .network], "The new order is shown")
        f.combine(["battery", "network"])
        XCTAssertEqual(f.combinedUI.categories, [.battery, .network], "An excluded item leaves")
        XCTAssertEqual(f.schema.visible, ["gpu"]); XCTAssertEqual(f.schema.separateOrder, PreferencesSchema.categories)
    }

    func testLastCombinedCategoryCannotBeRemoved() {
        var schema = PreferencesSchema()
        schema.mode = "combined"; schema.combinedOrder = ["sensors"]
        let f = Fixture(schema); defer { f.cleanup() }
        let commands = f.owner as? MenuBarModeCommands
        XCTAssertNotNil(commands)
        XCTAssertThrowsError(try commands?.setCombinedOrder([], expectedRevision: f.owner.snapshot.revision))
        XCTAssertThrowsError(try commands?.setCombinedOrder(["cpu", "cpu"], expectedRevision: f.owner.snapshot.revision))
        XCTAssertThrowsError(try commands?.setCombinedOrder(["unknown"], expectedRevision: f.owner.snapshot.revision))
        XCTAssertEqual(f.schema.combinedOrder, ["sensors"])
        XCTAssertEqual(f.combinedUI.categories, [.sensors])
    }

    func testCombinedShowsSameReadingsWithoutExtraAcquisition() {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(at: 0)
        let separateCPU = f.uis["CPU"]?.snapshots.last?.barLines
        let separateBattery = f.uis["Battery"]?.snapshots.last?.barLines
        reading(separateCPU); XCTAssertNotNil(separateBattery)
        let before = f.reads

        f.switchTo(.combined)
        f.runtime.pulse()
        XCTAssertEqual(f.reads, before, "Switching to combined starts no new reads")
        XCTAssertEqual(f.combinedUI.lines(.cpu), separateCPU, "Combined reuses the current reading at once")
        XCTAssertEqual(f.combinedUI.lines(.battery), separateBattery)

        f.sources.forEach { $0.value = 40 }
        let updates = f.combinedUI.blocks.count
        f.deliver(at: 60)
        XCTAssertGreaterThan(f.combinedUI.blocks.count, updates, "Later deliveries update the combined item")
        XCTAssertNotEqual(f.combinedUI.lines(.cpu), separateCPU)
        let combinedCPU = f.combinedUI.lines(.cpu)

        let afterCombined = f.reads
        f.switchTo(.separate)
        f.runtime.pulse()
        XCTAssertEqual(f.reads, afterCombined, "Switching back starts no new reads")
        XCTAssertEqual(f.uis["CPU"]?.snapshots.last?.barLines, combinedCPU,
                       "Separate items show the current reading at once, not an older one")
    }

    func testReadingInProgressDuringSwitchReachesTheNewPresentation() {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(at: 0)
        f.now = 60; f.runtime.pulse()
        let started = f.reads
        XCTAssertGreaterThan(started[SourceID.allCases.firstIndex(of: .cpuFast)!], 1, "A CPU read is in progress")

        f.switchTo(.combined)
        f.sources.forEach { $0.value = 40; $0.finishPending() }
        f.runtime.pulse()
        let combinedCPU = f.combinedUI.lines(.cpu)
        reading(combinedCPU)
        XCTAssertTrue(combinedCPU?.joined().contains("40") ?? false, "Combined receives the read that was in progress: \(String(describing: combinedCPU))")

        f.now = 120; f.runtime.pulse()
        f.switchTo(.separate)
        f.sources.forEach { $0.value = 55; $0.finishPending() }
        f.runtime.pulse()
        let separateCPU = f.uis["CPU"]?.snapshots.last?.barLines
        XCTAssertTrue(separateCPU?.joined().contains("55") ?? false, "Separate receives the read that was in progress: \(String(describing: separateCPU))")
    }

    func testCombinedUsesSavedNetworkAndTemperatureUnits() {
        var schema = PreferencesSchema()
        schema.visible = ["network", "sensors"]; schema.combinedOrder = ["network", "sensors"]
        let f = Fixture(schema); defer { f.cleanup() }
        f.deliver(at: 0)
        f.change { try $0.setNetworkUnit(.bits, expectedRevision: $1) }
        f.change { try $0.setTemperatureUnit(.fahrenheit, expectedRevision: $1) }
        let separateNetwork = f.uis["Network"]?.snapshots.last?.barLines
        let separateSensors = f.uis["Sensors"]?.snapshots.last?.barLines
        reading(separateNetwork); reading(separateSensors)

        f.switchTo(.combined)
        XCTAssertEqual(f.combinedUI.lines(.network), separateNetwork)
        XCTAssertEqual(f.combinedUI.lines(.sensors), separateSensors)

        let commands = f.owner, before = f.reads
        XCTAssertNoThrow(try commands.setNetworkUnit(.bytes, expectedRevision: commands.snapshot.revision))
        f.runtime.pulse()
        XCTAssertNotEqual(f.combinedUI.lines(.network), separateNetwork, "Unit change reformats the combined item")
        XCTAssertEqual(f.reads, before, "A unit change starts no new reads")
    }

    func testReadFinishingInsideTheSwitchStillReachesTheNewPresentation() {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(at: 0)
        f.now = 60; f.runtime.pulse()
        let started = f.reads(.cpuFast)
        // Finish the in-flight read after the incoming item subscribed, before it joins.
        f.sources.forEach { $0.value = 40 }
        f.onNextClock = { f.sources.forEach { $0.finishPending() } }
        f.switchTo(.combined)
        XCTAssertNil(f.onNextClock, "Hook reached during the switch")
        f.runtime.pulse()
        XCTAssertEqual(f.combinedUI.lines(.cpu), ["40%"], "Combined shows the read that finished mid-switch")
        XCTAssertEqual(f.reads(.cpuFast), started, "No new CPU read")

        f.now = 120; f.runtime.pulse()
        let restarted = f.reads(.cpuFast)
        f.sources.forEach { $0.value = 55 }
        f.onNextClock = { f.sources.forEach { $0.finishPending() } }
        f.switchTo(.separate)
        XCTAssertNil(f.onNextClock, "Hook reached during the switch back")
        f.runtime.pulse()
        XCTAssertEqual(f.uis["CPU"]?.snapshots.last?.barLines, ["55%"], "Separate shows the read that finished mid-switch")
        XCTAssertEqual(f.reads(.cpuFast), restarted, "No new CPU read")
    }

    func testReadFailingInsideTheSwitchClearsTheOldValueBothWays() {
        let f = Fixture(); defer { f.cleanup() }
        f.sources.forEach { $0.value = 40 }
        f.deliver(at: 0)
        XCTAssertEqual(f.uis["CPU"]?.snapshots.last?.barLines, ["40%"])
        f.now = 60; f.runtime.pulse()
        let started = f.reads(.cpuFast)
        // Fail the in-flight read after the incoming item subscribed, before it joins.
        f.onNextClock = { f.sources.forEach { $0.failPending() } }
        f.switchTo(.combined)
        XCTAssertNil(f.onNextClock, "Hook reached during the switch")
        f.runtime.pulse()
        let combined = f.combinedUI.lines(.cpu)
        XCTAssertNotNil(combined)
        XCTAssertFalse(combined?.joined().contains(where: \.isNumber) ?? true,
                       "Combined drops the old value after a read failed mid-switch, got \(String(describing: combined))")
        XCTAssertEqual(f.reads(.cpuFast), started, "No new CPU read")

        f.sources.forEach { $0.value = 55 }
        f.deliver(at: 120)
        XCTAssertEqual(f.combinedUI.lines(.cpu), ["55%"])
        f.now = 180; f.runtime.pulse()
        let restarted = f.reads(.cpuFast)
        f.onNextClock = { f.sources.forEach { $0.failPending() } }
        f.switchTo(.separate)
        XCTAssertNil(f.onNextClock, "Hook reached during the switch back")
        f.runtime.pulse()
        let separate = f.uis["CPU"]?.snapshots.last?.barLines
        XCTAssertNotNil(separate)
        XCTAssertFalse(separate?.joined().contains(where: \.isNumber) ?? true,
                       "Separate drops the old value after a read failed mid-switch, got \(String(describing: separate))")
        XCTAssertEqual(f.reads(.cpuFast), restarted, "No new CPU read")
    }

    /// The runtime hand-off itself: what the joining presentation shows and keeps as fallback.
    func testHandOffKeepsSuccessAndMeasuringButAFailureDropsTheFallback() {
        let f = Fixture(); defer { f.cleanup() }
        func cpu(_ frames: [MonitoringDelivery]) -> SampleState? { frames.first { $0.source == .cpuFast }?.samples.first?.state }
        func join(at time: Double, finish: () -> Void) -> UInt64? {
            f.now = time; f.runtime.pulse()
            let token = f.runtime.subscribe(category: .cpu) { _ in }
            finish()
            token.map(f.runtime.joinInFlight)
            return token
        }
        f.sources.forEach { $0.value = 40 }
        f.deliver(at: 0)

        f.sources.forEach { $0.value = 55 }
        let succeeded = join(at: 60) { f.sources.forEach { $0.finishPending() } }!
        XCTAssertEqual(cpu(f.runtime.frames(for: succeeded)), .available(FiniteNumber(55)!))
        XCTAssertEqual(cpu(f.runtime.retainedFrames(for: succeeded)), .available(FiniteNumber(55)!), "Success is kept as fallback")
        f.runtime.unsubscribe(succeeded)

        let measuring = join(at: 120) { f.sources.forEach { $0.measurePending() } }!
        XCTAssertTrue([.available(FiniteNumber(55)!), .stale(FiniteNumber(55)!)].contains(cpu(f.runtime.frames(for: measuring))),
                      "Measuring keeps the shown value")
        f.runtime.unsubscribe(measuring)

        f.sources.forEach { $0.value = 70 }
        f.deliver(at: 180)
        let failed = join(at: 240) { f.sources.forEach { $0.failPending() } }!
        XCTAssertEqual(cpu(f.runtime.frames(for: failed)), .unavailable(.failed))
        XCTAssertNil(cpu(f.runtime.retainedFrames(for: failed)), "A failure also drops the old fallback")
        f.runtime.unsubscribe(failed)
    }

    func testModeSelectionAndOrderSurviveRestart() {
        var schema = PreferencesSchema(); schema.visible = ["cpu"]
        let first = Fixture(schema)
        first.switchTo(.combined)
        first.combine(["cpu", "memory", "disk", "network", "battery", "sensors"])
        let saved = first.schema
        first.cleanup()

        let second = Fixture(port: first.port); defer { second.cleanup() }
        XCTAssertEqual(second.schema, saved)
        XCTAssertEqual(second.schema.mode, "combined")
        XCTAssertTrue(second.combinedUI.shown, "App starts in the saved mode")
        XCTAssertEqual(second.combinedUI.categories,
                       [.cpu, .ram, .disk, .network, .battery, .sensors])
        XCTAssertTrue(second.controllers.allSatisfy { !second.shown($0.module.title) })
    }

    func testFailedSaveKeepsPreviousStateAndShownItems() {
        var schema = PreferencesSchema(); schema.visible = ["cpu"]
        let f = Fixture(schema); defer { f.cleanup() }
        let commands = f.owner as! MenuBarModeCommands
        let before = f.owner.snapshot
        f.port.failCommit = true

        XCTAssertThrowsError(try commands.setMode(.combined, expectedRevision: before.revision), "The failure is reported")
        XCTAssertEqual(f.owner.snapshot, before)
        XCTAssertFalse(f.combinedUI.shown); XCTAssertTrue(f.shown("CPU"))

        f.port.failCommit = false
        f.switchTo(.combined)
        f.port.failCommit = true
        XCTAssertThrowsError(try commands.setCombinedOrder(["battery"], expectedRevision: f.owner.snapshot.revision))
        XCTAssertEqual(f.schema.combinedOrder, PreferencesSchema.categories)
        XCTAssertTrue(f.combinedUI.shown)
    }

    func testBlocksKeepOrderFullWidthAndDoNotOverlap() {
        final class NoReads: ModuleDriving {
            func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] { [] }
            func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] { [] }
        }
        let widths = AppDelegate.makeModules(driver: NoReads(), identify: nil).map { WidgetStyle.width(for: $0.widget) }
        let layout = CombinedStatusItemController.layout(widths: widths)
        XCTAssertEqual(layout.frames.count, widths.count, "No selected block is dropped")
        XCTAssertEqual(layout.frames.map(\.width), widths, "Blocks are never squeezed")
        for (left, right) in zip(layout.frames, layout.frames.dropFirst()) {
            XCTAssertLessThan(left.minX, right.minX, "Order is left to right")
            XCTAssertLessThanOrEqual(left.maxX, right.minX, "Blocks do not overlap")
        }
        XCTAssertGreaterThanOrEqual(layout.width, layout.frames.last?.maxX ?? .infinity, "Item fits every block")
    }
}

private extension FakeSource {
    /// Complete every pending read with `value`; CPU, Network and Sensors carry real readings.
    func finishPending() {
        for index in requests.indices where !finished.contains(index) { finish(index) }
    }
    /// Complete every pending read as a failure: every metric and detail unavailable.
    func failPending() { completePending(.unavailable(.failed), .unavailable(.failed)) }
    /// Complete every pending read still measuring: no value yet, and no failure.
    func measurePending() { completePending(.measuring, .measuring) }
    private func completePending(_ sample: SampleState, _ detail: DetailState<ModuleDetail>) {
        for index in requests.indices where !finished.contains(index) {
            finished.insert(index)
            let request = requests[index], time = now(), wall = Date(timeIntervalSince1970: 1234)
            let samples = request.metrics.map {
                MetricSample(id: $0, unit: Self.unit($0), state: sample, capturedAt: time, displayTime: wall)!
            }
            let details = request.details.map {
                DetailSample(kind: $0, state: detail, capturedAt: time, displayTime: wall, completeness: .complete)!
            }
            _ = terminals[index](MonitoringResult(samples: samples, details: details)!)
        }
    }
    @discardableResult func finish(_ index: Int) -> Bool {
        finished.insert(index)
        let request = requests[index], time = now(), wall = Date(timeIntervalSince1970: 1234)
        let samples = request.metrics.map {
            MetricSample(id: $0, unit: Self.unit($0), state: .available(FiniteNumber(value)!), capturedAt: time, displayTime: wall)!
        }
        let details = request.details.map { kind -> DetailSample in
            let state: DetailState<ModuleDetail>
            switch kind {
            case .cpu:
                state = .available(.cpu(CPUDetail(userPercent: FiniteNumber(value)!, systemPercent: FiniteNumber(0)!,
                    idlePercent: FiniteNumber(100 - value)!, loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!))
            case .networkTraffic:
                state = .available(.networkTraffic(NetworkTrafficDetail(downRate: FiniteNumber(value * 1000), upRate: FiniteNumber(125000),
                    totalIn: 1_000_000, totalOut: 2_000_000, coverage: .complete)!))
            case .sensors:
                state = .available(.sensors(SensorsDetail(hidCapability: .available, cpuMaximum: FiniteNumber(value + 40),
                    cpuAverage: FiniteNumber(60), ssd: nil, battery: nil, fans: [])!))
            default: state = .unavailable(.failed)
            }
            return DetailSample(kind: kind, state: state, capturedAt: time, displayTime: wall, completeness: .complete)!
        }
        return terminals[index](MonitoringResult(samples: samples, details: details)!)
    }
}

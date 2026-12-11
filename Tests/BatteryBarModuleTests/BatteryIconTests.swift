import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// B9 US1/US3: one Mac-like battery icon in the menu bar, filled by the charge, green on the
/// charger and red when low (owner, 2026-10-26). Synthetic readings and settings only.
final class BatteryIconTests: XCTestCase {
    private final class NoReads: ModuleDriving {
        func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] { [] }
        func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] { [] }
    }
    private static let wall = Date(timeIntervalSince1970: 1_000)

    static func charge(_ percent: Double?, _ source: PowerSourceState? = .battery, charging: Bool? = false,
                       presence: BatteryPresence = .present) -> ModuleDetail {
        .batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: percent.flatMap(FiniteNumber.init),
                                           charging: presence == .absent ? nil : charging, powerSource: source)!)
    }
    static func health(_ capacity: String? = "98%", cycles: UInt32? = 42) -> ModuleDetail {
        .batteryHealth(BatteryHealthDetail(presence: .present, cycles: cycles, rawCondition: "Good", rawMaximumCapacity: capacity,
                                           capacitySource: capacity == nil ? nil : .macOS)!)
    }
    private func frame(_ source: SourceID, _ detail: ModuleDetail, id: UInt64) -> MonitoringDelivery {
        let kind: DetailKind = source == .batteryCharge ? .batteryCharge : .batteryHealth
        let sample = DetailSample(kind: kind, state: .available(detail), capturedAt: 10, displayTime: Self.wall, completeness: .complete)!
        return MonitoringDelivery(source: source, acquisitionID: id, generation: 0, samples: [], details: [sample])!
    }
    private func render(_ charge: ModuleDetail?, _ health: ModuleDetail? = BatteryIconTests.health()) -> ModuleSnapshot {
        var frames: [MonitoringDelivery] = []
        if let charge { frames.append(frame(.batteryCharge, charge, id: 1)) }
        if let health { frames.append(frame(.batteryHealth, health, id: 2)) }
        return BatteryModule(driver: NoReads()).render(frames)
    }

    // MARK: - The icon follows the charge

    func testTheIconShowsTheChargeAndTheTooltipCarriesHealthAndCycles() throws {
        let snapshot = render(Self.charge(86))
        let glyph = try XCTUnwrap(snapshot.barGlyph)
        XCTAssertEqual(try XCTUnwrap(glyph.fill), 0.86, accuracy: 1e-9)
        XCTAssertEqual(glyph.tone, .normal)
        XCTAssertFalse(glyph.noBattery)
        XCTAssertEqual(snapshot.barText, "Charge 86% · Health 98% · 42 cycles")
        XCTAssertEqual(snapshot.barLines, [snapshot.barText])
        XCTAssertEqual(render(Self.charge(86), Self.health(nil)).barText, "Charge 86% · Health – · 42 cycles")
        XCTAssertEqual(render(Self.charge(86), nil).barText, "Charge 86% · Health – · – cycles", "Health not read yet, or withdrawn")
        XCTAssertEqual(render(nil).barText, "Charge – · Health 98% · 42 cycles")
    }

    func testRedAtTwentyPercentOrLessOnBatteryAndGreenOnTheChargerAtAnyCharge() {
        XCTAssertEqual(render(Self.charge(20)).barGlyph?.tone, .low)
        XCTAssertEqual(render(Self.charge(21)).barGlyph?.tone, .normal)
        XCTAssertEqual(render(Self.charge(15, .adapter, charging: true)).barGlyph?.tone, .onCharger, "Charging, even when low")
        XCTAssertEqual(render(Self.charge(100, .adapter, charging: false)).barGlyph?.tone, .onCharger, "Full and plugged in")
        XCTAssertEqual(render(Self.charge(15, .adapter, charging: false)).barGlyph?.tone, .onCharger, "Plugged in but not charging")
        XCTAssertEqual(render(Self.charge(15, nil)).barGlyph?.tone, .normal, "Red only when macOS says the Mac is on battery")
    }

    func testNoReadingYetDrawsAnEmptyOutlineAndNoBatteryDrawsASlash() {
        let nothing = render(nil, nil)
        XCTAssertEqual(nothing.barGlyph, BarGlyph(fill: nil, tone: .normal, noBattery: false))
        XCTAssertEqual(nothing.barText, "Charge –")
        let absent = render(Self.charge(nil, nil, presence: .absent), nil)
        XCTAssertEqual(absent.barGlyph?.noBattery, true)
        XCTAssertNil(absent.barGlyph?.fill)
        XCTAssertEqual(absent.barText, "No battery")
    }

    func testTheIconIsOneNarrowItem() {
        guard case .glyph = BatteryModule(driver: NoReads()).widget else { return XCTFail("Battery is drawn as the icon") }
        XCTAssertEqual(WidgetStyle.width(for: .glyph), 30)
        let old = WidgetStyle.width(for: .labeledColumns([(label: "CAP", template: "100%"), (label: "CYC", template: "999")]))
        XCTAssertLessThanOrEqual(WidgetStyle.width(for: .glyph), old / 2, "SC-001: at most half the old CAP · CYC item")
    }

    // MARK: - Drawing (sampled pixels, not image equality)

    private func draw(_ glyph: BarGlyph?) -> NSBitmapImageRep {
        let view = BarWidgetView(widget: .glyph)
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(x: 0, y: 0, width: WidgetStyle.width(for: .glyph), height: 22)
        view.glyph = glyph
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
    /// The colour at a point given in view coordinates (origin bottom-left).
    private func color(_ rep: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let scale = CGFloat(rep.pixelsWide) / WidgetStyle.width(for: .glyph)
        let c = rep.colorAt(x: Int(x * scale), y: rep.pixelsHigh - 1 - Int(y * scale))!.usingColorSpace(.sRGB)!
        return (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }
    /// Inside the fill near its left edge, and the body's centre where the slash crosses.
    private let fillPoint: (CGFloat, CGFloat) = (6.5, 11), centre: (CGFloat, CGFloat) = (14, 11)

    func testTheFillIsGreenOnTheChargerRedWhenLowAndAbsentWhenUnknown() {
        let green = color(draw(BarGlyph(fill: 0.5, tone: .onCharger, noBattery: false)), fillPoint.0, fillPoint.1)
        XCTAssertGreaterThan(green.a, 0.5); XCTAssertGreaterThan(green.g, green.r + 0.2); XCTAssertGreaterThan(green.g, green.b + 0.1)
        let red = color(draw(BarGlyph(fill: 0.15, tone: .low, noBattery: false)), fillPoint.0, fillPoint.1)
        XCTAssertGreaterThan(red.a, 0.5); XCTAssertGreaterThan(red.r, red.g + 0.3)
        let normal = color(draw(BarGlyph(fill: 0.86, tone: .normal, noBattery: false)), fillPoint.0, fillPoint.1)
        XCTAssertGreaterThan(normal.a, 0.5); XCTAssertLessThan(max(normal.r, normal.g, normal.b), 0.3, "The label colour on a light bar")
        let unknown = draw(BarGlyph(fill: nil, tone: .normal, noBattery: false))
        XCTAssertLessThan(color(unknown, fillPoint.0, fillPoint.1).a, 0.1, "No fill before the first reading")
        XCTAssertLessThan(color(unknown, centre.0, centre.1).a, 0.1)
        XCTAssertGreaterThan(color(draw(BarGlyph(fill: nil, tone: .normal, noBattery: true)), centre.0, centre.1).a, 0.3,
                             "A slash crosses the body when there is no battery")
    }

    // MARK: - In the running app

    private final class Fixture {
        var now: Double = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        let port: FakePreferencesStorage
        let ui = ModuleUIRecorder()
        var configured: [(title: String, autosave: String, width: CGFloat)] = []
        var blocks: [[CombinedBlock]] = []
        var battery: ModuleController!
        var combined: CombinedStatusItemController!
        var app: AppDelegate!
        init(_ schema: PreferencesSchema = PreferencesSchema()) {
            port = FakePreferencesStorage(schema); port.emptyRestoreIsNil = false
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            let modules = AppDelegate.makeModules(driver: runtime, identify: nil)
            var hooks = ui.hooks
            hooks.configure = { [unowned self] in self.configured.append(($0, $1, $2)) }
            battery = ModuleController(module: modules.first { $0.title == "Battery" }!, runtime: runtime, ui: hooks)
            combined = CombinedStatusItemController(modules: modules, runtime: runtime,
                ui: .init(setVisible: { _ in }, apply: { [unowned self] blocks, _ in self.blocks.append(blocks) }),
                actions: .init(openMainWindow: {}, refreshAll: {}, quit: {}))
            app = AppDelegate(preferences: PreferencesStore(persistence: port), runtime: runtime, controllers: [battery], combined: combined)
            XCTAssertNoThrow(try app.startMonitoring())
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        /// Finish every pending read of `id` with `detail`, then deliver.
        func complete(_ id: SourceID, _ detail: ModuleDetail) {
            let fake = source(id)
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index]
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: BatteryIconTests.wall)!
                }
                let details = request.details.map {
                    DetailSample(kind: $0, state: .available(detail), capturedAt: now, displayTime: BatteryIconTests.wall, completeness: .complete)!
                }
                _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
            }
            runtime.pulse()
        }
        func deliver(charge: ModuleDetail, health: ModuleDetail = BatteryIconTests.health()) {
            runtime.pulse()
            complete(.batteryCharge, charge); complete(.batteryHealth, health)
        }
        var applied: ModuleSnapshot? { ui.snapshots.last }
        func cleanup() {
            (app.topbarCommands as? TopbarController)?.shutdown()
            battery.shutdown(); combined.shutdown(); runtime.shutdown()
        }
    }

    func testTheAppliedSnapshotCarriesTheIconAndTheTooltip() {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(charge: Self.charge(86))
        XCTAssertEqual(f.applied?.barGlyph?.tone, .normal)
        XCTAssertEqual(f.applied?.barText, "Charge 86% · Health 98% · 42 cycles", "What the item offers as its tooltip")
    }

    /// FR-005a: macOS's power-source signal re-reads the charge at once, and the icon follows.
    func testPluggingInTurnsTheIconGreenWithoutWaitingForTheNextRead() {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(charge: Self.charge(50))
        XCTAssertEqual(f.applied?.barGlyph?.tone, .normal)
        let reads = f.source(.batteryCharge).requests.count
        f.now = 3  // long before the next 30 s read
        f.app.powerSourceChanged()
        XCTAssertEqual(f.source(.batteryCharge).requests.count, reads + 1, "A charge read starts at once")
        f.complete(.batteryCharge, Self.charge(50, .adapter, charging: true))
        XCTAssertEqual(f.applied?.barGlyph?.tone, .onCharger)
    }

    // MARK: - US3: saved menu-bar choices carry over

    func testSavedChoicesKeepTheirMeaningWithoutAWriteOrANewKey() throws {
        var hidden = PreferencesSchema(); hidden.visible = PreferencesSchema.categories.filter { $0 != "battery" }
        var first = PreferencesSchema(); first.mode = "combined"; first.combinedOrder = ["battery", "cpu", "memory"]
        var left = first; left.combinedOrder = ["cpu", "memory"]

        let off = Fixture(hidden); defer { off.cleanup() }
        XCTAssertEqual(off.ui.visibility.last, false, "A hidden Battery item stays hidden")
        let on = Fixture(); defer { on.cleanup() }
        // A shown item is never told to hide; it starts shown, so no visibility call may be recorded at all.
        XCTAssertFalse(on.ui.visibility.contains(false), "A shown Battery item stays shown")
        let combined = Fixture(first); defer { combined.cleanup() }
        combined.deliver(charge: Self.charge(70))
        XCTAssertEqual(combined.blocks.last?.map(\.category), [.battery, .cpu, .ram], "The icon keeps its place first")
        XCTAssertEqual(combined.blocks.last?.first?.glyph?.tone, .normal, "The combined item draws the icon")
        let without = Fixture(left); defer { without.cleanup() }
        XCTAssertEqual(without.blocks.last?.contains { $0.category == .battery }, false)

        for f in [off, on, combined, without] {
            XCTAssertEqual(f.port.commits, 0, "Start-up writes nothing")
            XCTAssertTrue(Set(f.port.calls).isDisjoint(with: [.stage, .commit, .restore]), "No write phase runs: \(f.port.calls)")
            XCTAssertEqual(f.app.topbarCommands?.snapshot.schema.version, 1)
            XCTAssertEqual(f.configured.first?.autosave, "Haris.Battery", "macOS keeps the item where the user put it")
        }
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(PreferencesSchema())) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["version", "visible", "legacyHidden", "temperature", "networkUnit", "memoryUnit", "capacityUnit",
                                   "loginPreference", "appearance", "mode", "separateOrder", "combinedOrder", "intervals"],
                       "No preference key is added")
    }
}

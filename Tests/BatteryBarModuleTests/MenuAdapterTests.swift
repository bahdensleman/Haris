import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Prospective T021 behavior. All data, clocks, pulse and UI effects are synthetic.
final class MenuAdapterTests: XCTestCase {
    private typealias Source = FakeSource
    private final class NoLegacy: ModuleDriving {
        var calls: [String] = []
        func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] { calls.append("read:\(category)"); return [] }
        func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] { calls.append("menu:\(category)"); return [] }
    }
    private final class UI {
        var configurations: [(String,String,CGFloat)] = []
        var visibility: [Bool] = []
        var applied: [(ModuleSnapshot,Bool,Bool)] = []
        var hooks: ModuleControllerUI { .init(configure: { self.configurations.append(($0,$1,$2)) }, setVisible: { self.visibility.append($0) }, apply: { self.applied.append(($0,$1,Thread.isMainThread)) }) }
    }
    private final class Fixture {
        var now: Double = 0
        var pulseStarts = 0, pulseStops = 0
        var tick: (() -> Void)?
        var invalidated: [SourceID] = [], gaps: [SourceID] = []
        let sources = SourceID.allCases.map { id -> Source in let s = Source(id); s.cancelRecording = .weak; return s }
        let legacy = NoLegacy()
        var invalidationObserver: (MenuMonitoringRuntime.InvalidationBoundary) -> Void = { _ in }
        lazy var service = MonitoringService(sources: sources, clock: { self.now }, invalidateBaseline: { self.invalidated.append($0) }, recordGap: { self.gaps.append($0) })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { tick in
            self.pulseStarts += 1; self.tick = tick
            return { self.pulseStops += 1 }
        }, observeInvalidation: { self.invalidationObserver($0) }, clock: { self.now })
        func source(_ id: SourceID) -> Source { sources.first { $0.source == id }! }
        func controller(_ category: ModuleCategory) -> (ModuleController, UI) {
            let module = AppDelegate.makeModules(driver: legacy, identify: nil)[ModuleCategory.allCases.firstIndex(of: category)!]
            let ui = UI()
            return (ModuleController(module: module, runtime: runtime, ui: ui.hooks),ui)
        }
        func count(_ id: SourceID) -> Int { service.diagnostics(id).requests }
        func pulse(_ at: Double) { now = at; runtime.pulse() }
    }
    private func drainMain() {
        let done = expectation(description: "main delivery barrier")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testStartIsIdempotentAndTwoControllersShareOnePulseAndAcquisition() {
        let f = Fixture(); let (a,_) = f.controller(.cpu); let (b,_) = f.controller(.cpu)
        a.start(); a.start(); b.start(); f.pulse(0)
        XCTAssertEqual(f.pulseStarts,1,"One runtime pulse, never controller timers")
        XCTAssertEqual(f.count(.cpuFast),2,"Independent consumers share the source")
        XCTAssertEqual(f.source(.cpuFast).requests.count,1)
        XCTAssertEqual(f.count(.processDetail),0)
        XCTAssertEqual(f.legacy.calls,[])
        a.shutdown(); b.shutdown(); f.runtime.shutdown()
    }

    func testAllCategoriesUseSharedRuntimeAndKeepConservativeCadences() {
        let f = Fixture(); let controllers = ModuleCategory.allCases.map { f.controller($0).0 }
        controllers.forEach { $0.start() }; f.pulse(0)
        for source in [SourceID.cpuFast,.gpuFast,.memoryFast,.diskFast,.networkFast,.sensors,.batteryCharge] {
            XCTAssertEqual(f.count(source),1,"visible demand \(source)")
            XCTAssertEqual(f.source(source).requests.count,1,"first read \(source)")
        }
        XCTAssertEqual(f.source(.processDetail).requests.count,0,"CPU processes only on explicit open")
        XCTAssertEqual(f.pulseStarts,1); XCTAssertEqual(f.legacy.calls,[])
        // Accepted terminal results release slots; ordinary future pulses must respect minima.
        for s in f.sources where !s.requests.isEmpty { _ = s.finish() }
        f.pulse(0.99)
        XCTAssertEqual(f.source(.networkFast).requests.count,1)
        f.pulse(1)
        XCTAssertEqual(f.source(.networkFast).requests.count,2)
        XCTAssertEqual(f.source(.cpuFast).requests.count,1)
        f.pulse(2)
        XCTAssertEqual(f.source(.cpuFast).requests.count,2)
        XCTAssertEqual(f.source(.sensors).requests.count,1)
        controllers.forEach { $0.shutdown() }; f.runtime.shutdown()
    }

    func testHideCancelsOnlyItsConsumerAndReshowRejectsOldIncarnation() {
        let f = Fixture(); let (a,ua) = f.controller(.cpu); let (b,ub) = f.controller(.cpu)
        a.start(); b.start(); f.pulse(0); a.setShown(false)
        XCTAssertEqual(f.count(.cpuFast),1)
        XCTAssertEqual(f.source(.cpuFast).cancellations,0,"Other consumer still owns physical work")
        a.setShown(true); _ = f.source(.cpuFast).finish(); f.pulse(0); drainMain()
        XCTAssertEqual(ua.applied.count,0,"Resubscription must not inherit an old invocation")
        XCTAssertEqual(ub.applied.last?.0.barText,"20%")
        f.pulse(2); _ = f.source(.cpuFast).finish(1,at:2,cpu:31); f.pulse(2); drainMain()
        XCTAssertEqual(ua.applied.last?.0.barText,"31%")
        XCTAssertEqual(f.legacy.calls,[])
        a.shutdown(); b.shutdown(); f.runtime.shutdown()
    }

    func testHidingLastConsumerCancelsPendingAndLateCallbackCannotRender() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu)
        c.start(); f.pulse(0); c.setShown(false)
        XCTAssertEqual(f.count(.cpuFast),0); XCTAssertEqual(f.source(.cpuFast).cancellations,1)
        XCTAssertFalse(f.source(.cpuFast).finish())
        f.pulse(50); drainMain()
        XCTAssertEqual(ui.applied.count,0); XCTAssertEqual(f.source(.cpuFast).requests.count,1)
        XCTAssertEqual(ui.visibility.last,false)
        c.shutdown(); f.runtime.shutdown()
    }

    func testMenuOpenHasOneDetailTokenCloseKeepsFastDemandAndRejectsLateDetails() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu); let menu = NSMenu()
        c.start(); f.pulse(0); _ = f.source(.cpuFast).finish(); f.pulse(0); drainMain()
        c.menuWillOpen(menu); c.menuWillOpen(menu); f.pulse(0)
        XCTAssertEqual(f.count(.processDetail),1); XCTAssertEqual(f.source(.processDetail).requests.count,1)
        XCTAssertEqual(f.source(.processDetail).requests.first?.metrics,[])
        XCTAssertEqual(f.source(.processDetail).requests.first?.details,[.processes])
        c.menuDidClose(menu)
        XCTAssertEqual(f.count(.processDetail),0); XCTAssertEqual(f.count(.cpuFast),1)
        XCTAssertEqual(f.source(.processDetail).cancellations,1)
        let before = ui.applied.count
        XCTAssertFalse(f.source(.processDetail).finish()); f.pulse(0); drainMain()
        XCTAssertEqual(ui.applied.count,before,"Closed detail cannot replace current UI")
        XCTAssertEqual(f.legacy.calls,[])
        c.shutdown(); f.runtime.shutdown()
    }

    func testOpenMenuDetailUsesTenSecondMinimumAndNeverAddsCPURead() {
        let f = Fixture(); let (c,_) = f.controller(.cpu); let menu = NSMenu()
        c.start(); f.pulse(0); _ = f.source(.cpuFast).finish(); f.pulse(0)
        c.menuWillOpen(menu); f.pulse(0); _ = f.source(.processDetail).finish(); f.pulse(0)
        f.pulse(9.99)
        XCTAssertEqual(f.source(.processDetail).requests.count,1)
        _ = f.source(.cpuFast).finish(1,at:9.99)
        f.pulse(10)
        XCTAssertEqual(f.source(.processDetail).requests.count,2)
        XCTAssertEqual(f.source(.cpuFast).requests.count,2,"Menu demand never forces duplicate fast reads")
        c.menuDidClose(menu); c.shutdown(); f.runtime.shutdown()
    }

    func testNetworkMenuDetailIsIndependentOfOneSecondTrafficDemand() {
        let f = Fixture(); let (c,_) = f.controller(.network); let menu = NSMenu()
        c.start(); f.pulse(0); _ = f.source(.networkFast).finish(); f.pulse(0)
        c.menuWillOpen(menu); c.menuWillOpen(menu); f.pulse(0)
        XCTAssertEqual(f.count(.networkDetail),1)
        XCTAssertEqual(f.source(.networkDetail).requests.first?.metrics,[])
        XCTAssertEqual(f.source(.networkDetail).requests.first?.details,[.networkInterface])
        _ = f.source(.networkDetail).finish(); f.pulse(1)
        XCTAssertEqual(f.source(.networkFast).requests.count,2)
        XCTAssertEqual(f.source(.networkDetail).requests.count,1)
        c.menuDidClose(menu)
        XCTAssertEqual(f.count(.networkDetail),0); XCTAssertEqual(f.count(.networkFast),1)
        c.shutdown(); f.runtime.shutdown()
    }

    func testAcceptedBackgroundCompletionRendersOnMainWithoutLegacyRead() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu)
        c.start(); f.pulse(0)
        let done = expectation(description:"synthetic worker terminal")
        // Construct result on the test thread; only Core's terminal executes in the worker.
        if let terminal = f.source(.cpuFast).terminals.first {
            let result = f.source(.cpuFast).result(0,at:0,cpu:42)
            DispatchQueue.global().async { _ = terminal(result); done.fulfill() }
        } else { done.fulfill() }
        wait(for:[done],timeout:2); f.pulse(0); drainMain()
        XCTAssertEqual(ui.applied.count,1)
        XCTAssertEqual(ui.applied.last?.0.barText,"42%")
        XCTAssertEqual(ui.applied.last?.0.menuRows,["CPU:","Total\t42.0%","User\t42.0%","System\t0.0%","Idle\t58.0%"])
        XCTAssertEqual(ui.applied.last?.2,true)
        XCTAssertEqual(f.legacy.calls,[])
        c.shutdown(); f.runtime.shutdown()
    }

    func testForceCoalescesOutstandingAndRejectsItsOldGeneration() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu)
        c.start(); f.pulse(0); c.refresh(force:true); c.refresh(force:true); f.pulse(0)
        XCTAssertEqual(f.source(.cpuFast).requests.count,1)
        XCTAssertTrue(f.service.diagnostics(.cpuFast).forceQueued)
        XCTAssertFalse(f.source(.cpuFast).finish()); f.pulse(0)
        XCTAssertEqual(f.source(.cpuFast).requests.count,2)
        _ = f.source(.cpuFast).finish(1,cpu:33); f.pulse(0); drainMain()
        XCTAssertEqual(ui.applied.map { $0.0.barText },["33%"])
        XCTAssertEqual(f.source(.processDetail).requests.count,0)
        XCTAssertEqual(f.legacy.calls,[])
        c.shutdown(); f.runtime.shutdown()
    }

    func testWakeDeduplicatesEpochAndRefreshesDemandedSourcesOnly() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu)
        c.start(); f.pulse(0); _ = f.source(.cpuFast).finish(); f.pulse(0); drainMain()
        f.invalidated = []; f.gaps = []
        f.runtime.wake(epoch:7); f.runtime.wake(epoch:7); f.runtime.wake(epoch:6); f.pulse(0)
        XCTAssertEqual(f.gaps,[.cpuFast]); XCTAssertEqual(f.invalidated,[.cpuFast])
        XCTAssertEqual(f.source(.cpuFast).requests.count,2)
        XCTAssertEqual(f.source(.gpuFast).requests.count,0)
        _ = f.source(.cpuFast).finish(1,cpu:17); f.pulse(0); drainMain()
        XCTAssertEqual(ui.applied.last?.0.barText,"17%")
        c.shutdown(); f.runtime.shutdown()
    }

    func testShutdownCancelsAllDemandAndPulseAndPreventsRestartOrLateRendering() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu); let menu = NSMenu()
        c.start(); c.menuWillOpen(menu); f.pulse(0)
        f.runtime.shutdown(); f.runtime.shutdown(); c.shutdown(); c.start(); c.setShown(true)
        XCTAssertEqual(f.pulseStops,1)
        XCTAssertEqual(f.count(.cpuFast),0); XCTAssertEqual(f.count(.processDetail),0)
        XCTAssertEqual(f.source(.cpuFast).cancellations,1)
        _ = f.source(.cpuFast).finish(); f.tick?(); f.pulse(100); drainMain()
        XCTAssertEqual(ui.applied.count,0); XCTAssertEqual(f.source(.cpuFast).requests.count,1)
        XCTAssertEqual(f.legacy.calls,[])
    }

    func testCompositionKeepsSevenNamesFixedWidthsBatteryColumnsAndPureDriverInjection() {
        let f = Fixture(); let modules = AppDelegate.makeModules(driver: f.legacy, identify: nil)
        XCTAssertEqual(modules.map(\.title),["CPU","GPU","RAM","Disk","Network","Sensors","Battery"])
        let controllers = ModuleCategory.allCases.map { f.controller($0) }
        for ((c,ui),module) in zip(controllers,modules) {
            XCTAssertEqual(ui.configurations.first?.0,module.title)
            XCTAssertEqual(ui.configurations.first?.1,"Haris.\(module.title)")
            XCTAssertEqual(ui.configurations.first?.2,WidgetStyle.width(for:module.widget))
            c.shutdown()
        }
        if case .glyph = modules.last!.widget {} else { XCTFail("Battery is one charge icon (B9)") }
        for module in modules { _ = module.refresh(force:false); _ = module.menuWillOpen() }
        XCTAssertEqual(f.legacy.calls.filter{$0.hasPrefix("read:")}.count,7)
        XCTAssertEqual(f.legacy.calls.filter{$0.hasPrefix("menu:")}.count,2)
        XCTAssertEqual(Fmt.sanitized("a\t\n\u{202E}b"),"ab")
        f.runtime.shutdown()
    }
}


extension MenuAdapterTests {
    private typealias MemoryPersistence = FakePreferencesStorage
    /// Show or hide one item through the shared settings owner, as the Topbar page does.
    private func toggle(_ app: AppDelegate, _ key: String) {
        guard let commands = app.topbarCommands else { return XCTFail("No settings owner") }
        let current = commands.snapshot
        try? commands.setVisible(key, visible: !current.schema.visible.contains(key), expectedRevision: current.revision)
    }

    func testAppCompositionMigratesHiddenChoicesAndStartsOnlyVisibleConsumers() throws {
        let f = Fixture(); let persistence = MemoryPersistence(); persistence.hidden = ["CPU","RAM","Future"]
        let store = PreferencesStore(persistence:persistence)
        let pairs = ModuleCategory.allCases.map { f.controller($0) }
        let app = AppDelegate(preferences:store,runtime:f.runtime,controllers:pairs.map { $0.0 })
        try app.startMonitoring(); f.pulse(0)
        XCTAssertEqual(store.live?.visible,["gpu","disk","network","sensors","battery"])
        XCTAssertEqual(persistence.commits,1)
        XCTAssertEqual(pairs.map { $0.0.isShown },[false,true,false,true,true,true,true])
        XCTAssertEqual(f.count(.cpuFast),0); XCTAssertEqual(f.count(.memoryFast),0)
        XCTAssertEqual(f.count(.gpuFast),1)
        toggle(app,"cpu")
        XCTAssertTrue(store.live?.visible.contains("cpu") == true)
        XCTAssertEqual(f.count(.cpuFast),1)
        XCTAssertEqual(store.live?.legacyHidden,["CPU","RAM","Future"])
        f.runtime.shutdown()
    }

    func testAppVisibilityFailureAndLastVisibleLeavePersistenceDemandAndUIUnchanged() throws {
        let f = Fixture(); let persistence = MemoryPersistence()
        var schema = PreferencesSchema(); schema.visible = ["cpu","gpu"]
        persistence.envelope = try JSONEncoder().encode(schema)
        let store = PreferencesStore(persistence:persistence)
        let pairs = ModuleCategory.allCases.map { f.controller($0) }
        let app = AppDelegate(preferences:store,runtime:f.runtime,controllers:pairs.map { $0.0 })
        try app.startMonitoring()
        let before = persistence.envelope; let visible = pairs.map { $0.1.visibility }
        persistence.failCommit = true; toggle(app,"cpu")
        XCTAssertEqual(persistence.envelope,before); XCTAssertEqual(store.live?.visible,["cpu","gpu"])
        XCTAssertEqual(f.count(.cpuFast),1); XCTAssertEqual(pairs.map { $0.1.visibility },visible)
        persistence.failCommit = false; toggle(app,"gpu")
        XCTAssertEqual(store.live?.visible,["cpu"]); XCTAssertEqual(f.count(.gpuFast),0)
        let last = persistence.envelope; let calls = pairs.map { $0.1.visibility }
        toggle(app,"cpu")
        XCTAssertEqual(store.live?.visible,["cpu"]); XCTAssertEqual(persistence.envelope,last)
        XCTAssertEqual(f.count(.cpuFast),1); XCTAssertEqual(pairs.map { $0.1.visibility },calls)
        f.runtime.shutdown()
    }

    func testAppUnsupportedSchemaDoesNotStartMonitoringOrChangeBytes() throws {
        let f = Fixture(); let persistence = MemoryPersistence(); persistence.envelope = Data("{\"version\":99}".utf8)
        let original = persistence.envelope
        let app = AppDelegate(preferences:PreferencesStore(persistence:persistence),runtime:f.runtime,controllers:[f.controller(.cpu).0])
        XCTAssertThrowsError(try app.startMonitoring())
        XCTAssertEqual(persistence.envelope,original); XCTAssertEqual(persistence.commits,0)
        XCTAssertEqual(f.pulseStarts,0); XCTAssertEqual(f.count(.cpuFast),0)
        f.runtime.shutdown()
    }

    func testBatteryTwoAcceptedAbsencesSuppressHealthEvenForceThenPresenceRefreshesOnce() {
        let f = Fixture(); let (c,_) = f.controller(.battery); let charge = f.source(.batteryCharge); let health = f.source(.batteryHealth)
        c.start(); f.pulse(0); charge.presence = .absent; _ = charge.finish(); f.pulse(0); _ = health.finish(); f.pulse(0)
        XCTAssertEqual(health.requests.count,1)
        f.pulse(30); _ = charge.finish(1,at:30); f.pulse(30)
        c.refresh(force:true); f.pulse(31); _ = charge.finish(2,at:31); f.pulse(31)
        XCTAssertEqual(health.requests.count,1,"Absent means no expensive health even on force")
        XCTAssertEqual(f.count(.batteryHealth),0)
        charge.presence = .present; f.pulse(61); _ = charge.finish(3,at:61); f.pulse(61)
        XCTAssertEqual(health.requests.count,2,"Exactly one recovery read")
        _ = health.finish(1,at:61); f.pulse(61); f.pulse(91)
        XCTAssertEqual(health.requests.count,2); XCTAssertEqual(f.count(.batteryHealth),1)
        c.shutdown(); f.runtime.shutdown()
    }

    func testUnknownBatteryPresenceDoesNotSuppressHealthForce() {
        let f = Fixture(); let (c,_) = f.controller(.battery); let charge = f.source(.batteryCharge); let health = f.source(.batteryHealth)
        charge.presence = .unknown
        c.start(); f.pulse(0); _ = charge.finish(); f.pulse(0); _ = health.finish(); f.pulse(0)
        f.pulse(30); _ = charge.finish(1,at:30); f.pulse(30)
        c.refresh(force:true); f.pulse(31); _ = charge.finish(2,at:31); f.pulse(31)
        XCTAssertEqual(health.requests.count,2,"Unknown is not accepted absence evidence")
        XCTAssertEqual(f.count(.batteryHealth),1)
        c.shutdown(); f.runtime.shutdown()
    }
}


extension MenuAdapterTests {
    func testDuplicateOldTerminalCannotReleaseNewPendingOrRenderAgain() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu)
        c.start(); f.pulse(0); _ = f.source(.cpuFast).finish(); f.pulse(0); drainMain()
        f.pulse(2)
        XCTAssertEqual(f.service.diagnostics(.cpuFast).pending,1)
        XCTAssertFalse(f.source(.cpuFast).finish(0,cpu:99))
        f.pulse(4); drainMain()
        XCTAssertEqual(f.source(.cpuFast).requests.count,2,"Old terminal cannot free a newer physical slot")
        XCTAssertEqual(f.service.diagnostics(.cpuFast).pending,1)
        XCTAssertEqual(ui.applied.map { $0.0.barText },["20%"])
        _ = f.source(.cpuFast).finish(1,at:4,cpu:25); f.pulse(4); drainMain()
        XCTAssertEqual(ui.applied.last?.0.barText,"25%")
        c.shutdown(); f.runtime.shutdown()
    }

    func testFailedChargeDoesNotCountAsSecondAcceptedAbsence() {
        let f = Fixture(); let (c,_) = f.controller(.battery); let charge = f.source(.batteryCharge); let health = f.source(.batteryHealth)
        charge.presence = .absent
        c.start(); f.pulse(0); _ = charge.finish(); f.pulse(0); _ = health.finish(); f.pulse(0)
        charge.failedCharge = true
        f.pulse(30); _ = charge.finish(1,at:30); f.pulse(30)
        c.refresh(force:true); f.pulse(31); _ = charge.finish(2,at:31); f.pulse(31)
        XCTAssertEqual(health.requests.count,2,"Failed charge does not prove another absence")
        XCTAssertEqual(f.count(.batteryHealth),1)
        c.shutdown(); f.runtime.shutdown()
    }
}


// D037 prospective regressions: synthetic terminals execute at the actual external
// mailbox/refresh boundaries; the default observer has no production behavior.
extension MenuAdapterTests {
    func testRepairUnrelatedAcceptedChargeBetweenHarvestAndDiscardKeepsDisplayAndAbsence() {
        let f = Fixture(); let (cpu,_) = f.controller(.cpu); let (battery,ui) = f.controller(.battery)
        let charge = f.source(.batteryCharge); let health = f.source(.batteryHealth)
        charge.presence = .absent
        cpu.start(); battery.start(); f.pulse(0)
        XCTAssertTrue(charge.finish()); f.pulse(0)
        XCTAssertTrue(health.finish()); f.pulse(0); drainMain()
        XCTAssertEqual(f.count(.batteryHealth),1,"One absence alone keeps health demand")
        f.pulse(30)
        XCTAssertEqual(charge.requests.count,2)
        let before = ui.applied.count
        var reached = 0; var accepted = false
        f.invalidationObserver = { boundary in
            if case .afterHarvest = boundary {
                reached += 1; accepted = charge.finish(1,at:30)
            }
        }
        cpu.refresh(force:true); f.invalidationObserver = { _ in }
        f.pulse(30); drainMain()
        XCTAssertEqual(reached,1,"The result arrives after harvest, before the destructive pull")
        XCTAssertTrue(accepted,"Real Core callback accepted the unrelated second absence")
        XCTAssertEqual(ui.applied.count,before+1,"Accepted unrelated charge reaches the display")
        XCTAssertEqual(f.count(.batteryHealth),0,"Second accepted absence revokes expensive health")
        battery.shutdown(); cpu.shutdown(); f.runtime.shutdown()
    }

    func testRepairFirstCPUCompletionAfterFinalPullCannotRenderAfterForce() {
        let f = Fixture(); let (c,ui) = f.controller(.cpu)
        c.start(); f.pulse(0)
        XCTAssertEqual(f.source(.cpuFast).requests.count,1)
        var reached = 0; var accepted = false
        f.invalidationObserver = { boundary in
            if case .beforeRefresh = boundary {
                reached += 1; accepted = f.source(.cpuFast).finish(cpu:91)
            }
        }
        c.refresh(force:true); f.invalidationObserver = { _ in }
        XCTAssertEqual(reached,1,"First completion arrives after all mailbox pulls, before Core refresh")
        XCTAssertTrue(accepted,"Old generation was accepted before force; this is not a canceled callback")
        f.pulse(0); drainMain()
        XCTAssertEqual(ui.applied.count,0,"Force must prevent the accepted pre-force generation from rendering")
        XCTAssertEqual(f.source(.cpuFast).requests.count,2,"Force still starts a fresh acquisition")
        XCTAssertTrue(f.source(.cpuFast).finish(1,cpu:33)); f.pulse(0); drainMain()
        XCTAssertEqual(ui.applied.map { $0.0.barText },["33%"],"Only the new generation may publish")
        c.shutdown(); f.runtime.shutdown()
    }

    private func assertRepairCompletedDetailCloseReopenCadence(_ category: ModuleCategory, source: SourceID, minimum: Double, file: StaticString = #filePath, line: UInt = #line) {
        let f = Fixture(); var received: [[MonitoringDelivery]] = []
        let token = f.runtime.subscribe(category:category) { received.append($0) }!
        let fast: SourceID = category == .cpu ? .cpuFast : .networkFast
        f.pulse(0); XCTAssertTrue(f.source(fast).finish(),file:file,line:line); f.pulse(0)
        f.runtime.setMenuOpen(token,open:true); f.pulse(0)
        XCTAssertTrue(f.source(source).finish(),file:file,line:line); f.pulse(0)
        XCTAssertEqual(f.source(source).requests.count,1,file:file,line:line)
        XCTAssertTrue(f.runtime.frames(for:token).contains { $0.source == source },file:file,line:line)
        f.runtime.setMenuOpen(token,open:false)
        XCTAssertEqual(f.count(source),0,"Closed subscription immediately revokes demand",file:file,line:line)
        XCTAssertFalse(f.runtime.frames(for:token).contains { $0.source == source },"Closed detail loses publication rights",file:file,line:line)
        let before = received.count
        XCTAssertFalse(f.source(source).finish(),"Closed invocation cannot publish again",file:file,line:line)
        f.runtime.setMenuOpen(token,open:true)
        XCTAssertFalse(f.runtime.frames(for:token).contains { $0.source == source },"Reopen cannot inherit closed frame",file:file,line:line)
        f.pulse(0)
        XCTAssertEqual(received.count,before,"Closed terminal cannot republish into reopened consumer",file:file,line:line)
        XCTAssertEqual(f.source(source).requests.count,1,"Immediate reopen must preserve minimum interval",file:file,line:line)
        // Release a prohibited early detail so it cannot mask the due-time check.
        if f.source(source).requests.count > 1 { _ = f.source(source).finish(1,at:0); f.pulse(0) }
        f.pulse(minimum-0.01)
        // Complete the ordinary fast read: its shared family slot must not mask
        // whether detail is due at the exact minimum.
        XCTAssertTrue(f.source(fast).finish(1,at:minimum-0.01),file:file,line:line)
        f.pulse(minimum-0.01)
        XCTAssertEqual(f.source(source).requests.count,1,"Detail remains ineligible just before minimum",file:file,line:line)
        f.pulse(minimum)
        XCTAssertEqual(f.source(source).requests.count,2,"Next detail is eligible at its minimum interval",file:file,line:line)
        f.runtime.unsubscribe(token); f.runtime.shutdown()
    }

    func testRepairCompletedCPUDetailCloseReopenKeepsTenSecondMinimum() {
        assertRepairCompletedDetailCloseReopenCadence(.cpu,source:.processDetail,minimum:10)
    }
    func testRepairCompletedNetworkDetailCloseReopenKeepsTenSecondMinimum() {
        assertRepairCompletedDetailCloseReopenCadence(.network,source:.networkDetail,minimum:10)
    }
}

private extension FakeSource {
    /// Menu fixture readings: every metric is `cpu`; CPU and battery charge carry details.
    var cancellations: Int { cancels }
    func result(_ index: Int, at: Double, cpu: Double = 20) -> MonitoringResult {
        let request = requests[index]
        let wall = Date(timeIntervalSince1970: 1234)
        let samples = request.metrics.map { id in MetricSample(id: id, unit: Self.unit(id), state: .available(FiniteNumber(cpu)!), capturedAt: at, displayTime: wall)! }
        let details = request.details.map { kind -> DetailSample in
            let state: DetailState<ModuleDetail>
            if kind == .cpu {
                state = .available(.cpu(CPUDetail(userPercent: FiniteNumber(cpu)!, systemPercent: FiniteNumber(0)!, idlePercent: FiniteNumber(100-cpu)!, loadAverages: [nil,nil,nil], topologyVerified: false, levels: [])!))
            } else if kind == .batteryCharge && !failedCharge {
                state = .available(.batteryCharge(BatteryChargeDetail(presence:presence, chargePercent:FiniteNumber(50)!,charging:false)!))
            } else { state = .unavailable(.failed) }
            return DetailSample(kind: kind, state: state, capturedAt: at, displayTime: wall, completeness: .complete)!
        }
        return MonitoringResult(samples: samples, details: details)!
    }
    @discardableResult func finish(_ index: Int = 0, at: Double = 0, cpu: Double = 20) -> Bool {
        guard terminals.indices.contains(index) else { return false }
        return terminals[index](result(index, at: at, cpu: cpu))
    }
}

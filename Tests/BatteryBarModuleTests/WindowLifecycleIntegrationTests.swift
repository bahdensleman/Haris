import XCTest
import CoreServices
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Headless integration: actual runtime/service/binding and synthetic acquisition/UI ports.
final class WindowLifecycleIntegrationTests: XCTestCase {
    private final class Source: DetailedMonitoringSource {
        let source: SourceID
        var family: String { source == .processDetail ? SourceID.cpuFast.rawValue : source == .networkDetail ? SourceID.networkFast.rawValue : source.rawValue }
        let supportedMetrics: Set<MetricID>
        let supportedDetails: Set<DetailKind>
        var requests: [RichAcquisitionRequest] = []
        var terminals: [Int:(MonitoringResult) -> Bool] = [:]
        var cancellations = 0
        init(_ id: SourceID) {
            source = id
            switch id {
            case .cpuFast: supportedMetrics = [MetricCatalog.standard.resolve("cpu.usage")!]; supportedDetails = [.cpu]
            case .networkFast: supportedMetrics = [MetricCatalog.standard.resolve("network.download-rate")!,MetricCatalog.standard.resolve("network.upload-rate")!]; supportedDetails = [.networkTraffic]
            case .processDetail: supportedMetrics = []; supportedDetails = [.processes]
            case .networkDetail: supportedMetrics = []; supportedDetails = [.networkInterface]
            default: supportedMetrics = []; supportedDetails = []
            }
        }
        func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
            XCTFail("Integration must use the actual rich source contract"); return nil
        }
        func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
            terminals[requests.count] = terminal; requests.append(request)
            return .started(cancel: { self.cancellations += 1 })
        }
        func result(at: Double, number: Double = 20, state: SampleState? = nil) -> MonitoringResult {
            let wall = Date(timeIntervalSince1970:1234)
            let samples = supportedMetrics.sorted { $0.rawValue < $1.rawValue }.map {
                MetricSample(id:$0,unit:source == .cpuFast ? .percent : .bytesPerSecond,
                             state:state ?? .available(FiniteNumber(number)!),capturedAt:at,displayTime:wall)!
            }
            let details = supportedDetails.map {
                DetailSample(kind:$0,state:.unavailable(.failed),capturedAt:at,displayTime:wall,completeness:.complete)!
            }
            return MonitoringResult(samples:samples,details:details)!
        }
        @discardableResult func finish(_ index: Int, at: Double, number: Double = 20, state: SampleState? = nil) -> Bool {
            // Missing invocation yields an asserted false result, never an early test exit.
            terminals[index]?(result(at:at,number:number,state:state)) ?? false
        }
    }
    private final class Fixture {
        var now: Double = 0
        var pulseStarts = 0, pulseStops = 0
        var tick: (() -> Void)?
        let history = HistoryBuffer()
        let cpu = Source(.cpuFast), process = Source(.processDetail)
        let network = Source(.networkFast), interface = Source(.networkDetail)
        var boundary: (MenuMonitoringRuntime.InvalidationBoundary) -> Void = { _ in }
        lazy var service = MonitoringService(sources:[cpu,process,network,interface],clock:{ self.now })
        lazy var runtime = MenuMonitoringRuntime(service:service,startPulse:{ tick in
            self.pulseStarts += 1; self.tick = tick
            return { self.pulseStops += 1 }
        },observeInvalidation:{ self.boundary($0) },clock:{ self.now },history:history)
        func pulse(_ at: Double) { now = at; runtime.pulse() }
        func count(_ source: SourceID) -> Int { service.diagnostics(source).requests }
        func observations(_ at: Double) -> [HistoryObservation] {
            history.observations(for:MetricCatalog.standard.resolve("cpu.usage")!,window:.fiveMinutes,now:at)
        }
    }
    private typealias MemoryPersistence = FakePreferencesStorage
    private final class WindowUI {
        var events: [String] = []
        var stops: [String] = []
        var task = WindowTaskSnapshot(taskID:"external",statusText:"Running",canStop:true)
        var presented: [WindowTaskSnapshot] = []
        var begin: () -> (() -> Void) = { {} }
        var effects: WindowLifecycleEffects {
            .init(configureAccessory:{ self.events.append("accessory") },createWindow:{ self.events.append("create") },
                  showAndActivate:{ self.events.append("show") },hideWindow:{ self.events.append("hide") },
                  setRendering:{ self.events.append("render:\($0)") },beginPageBindings:{ self.begin() },
                  taskSnapshot:{ self.task },presentTask:{ self.presented.append($0) },requestStop:{ self.stops.append($0) })
        }
    }
    /// Pure conversion of imported SDK constants; never reads or dispatches an Apple event.
    private func fourCharacterCode(_ value: UInt32) -> String {
        String(bytes: [24,16,8,0].map { UInt8(truncatingIfNeeded: value >> $0) }, encoding: .ascii) ?? ""
    }
    private func openApplicationEvidence(property: WindowLaunchEvidence.Property?) -> WindowLaunchEvidence {
        .init(eventClass:fourCharacterCode(UInt32(kCoreEventClass)),
              eventID:fourCharacterCode(UInt32(kAEOpenApplication)),property:property)
    }
    func testSDKLaunchConstantsClassifyManualLoginAndRejectIncorrectOrUnrelatedEvents() {
        let manual = openApplicationEvidence(property:nil)
        let login = openApplicationEvidence(property:.loginItem)
        XCTAssertEqual(manual.eventClass,"aevt","Imported SDK kCoreEventClass must supply the actual event class")
        XCTAssertEqual(manual.eventID,"oapp","Imported SDK kAEOpenApplication must supply the actual event ID")
        XCTAssertEqual(WindowLaunchClassifier.classify(manual),.manual)
        XCTAssertEqual(WindowLaunchClassifier.classify(login),.loginItem)
        XCTAssertEqual(WindowLaunchClassifier.classify(.init(eventClass:"core",eventID:manual.eventID,property:nil)),.unknown,
                       "The old incorrect class must not be accepted as an open-application event")
        XCTAssertEqual(WindowLaunchClassifier.classify(.init(eventClass:manual.eventClass,
                       eventID:fourCharacterCode(UInt32(kAEReopenApplication)),property:nil)),.unknown)
    }
    func testCapturedLaunchClassifierUsesOnlyExplicitOpenApplicationEvidence() {
        let cases: [(WindowLaunchEvidence?,WindowLaunchReason)] = [
            (nil,.unknown),
            (openApplicationEvidence(property:nil),.manual),
            (openApplicationEvidence(property:.loginItem),.loginItem),
            (openApplicationEvidence(property:.unrecognized),.unknown),
            (.init(eventClass:fourCharacterCode(UInt32(kCoreEventClass)),eventID:fourCharacterCode(UInt32(kAEReopenApplication)),property:.loginItem),.unknown),
            (.init(eventClass:"bad",eventID:fourCharacterCode(UInt32(kAEOpenApplication)),property:nil),.unknown),
            (.init(eventClass:"",eventID:"",property:nil),.unknown)
        ]
        for (evidence,expected) in cases { XCTAssertEqual(WindowLaunchClassifier.classify(evidence),expected) }
    }
    func testAppInjectedLaunchReopenAndRealMenuActionShareOneFacadeRegardlessOfLoginPreference() throws {
        for preference in [false,true] {
            let f = Fixture(); let ui = WindowUI(); let facade = MainWindowController(effects:ui.effects)
            let persistence = MemoryPersistence(); var schema = PreferencesSchema(); schema.loginPreference = preference
            persistence.envelope = try JSONEncoder().encode(schema)
            let store = PreferencesStore(persistence:persistence)
            let app = AppDelegate(preferences:store,runtime:f.runtime,controllers:[],mainWindow:facade)
            try app.startMonitoring()
            app.composeMainWindow(launchEvidence:openApplicationEvidence(property:.loginItem))
            XCTAssertEqual(ui.events,["accessory"],"Saved preference cannot turn explicit login launch into manual")
            XCTAssertFalse(app.handleMainWindowReopen())
            let menu = ModuleController(module:CPUModule(driver:f.runtime),runtime:f.runtime,
                ui:.init(configure:{ _,_,_ in },setVisible:{ _ in },apply:{ _,_ in }),openMainWindow:{ app.openMainWindow() })
            menu.openBatteryBar()
            XCTAssertEqual(ui.events.filter { $0 == "create" }.count,1)
            XCTAssertEqual(ui.events.filter { $0 == "show" }.count,2,"Finder reopen and actual Open action focus the same facade")
            XCTAssertEqual(ui.presented.last,ui.task)
            XCTAssertEqual(ui.stops,[])
            menu.shutdown(); facade.shutdown(); f.runtime.shutdown()
        }
        let f = Fixture(); let ui = WindowUI(); let facade = MainWindowController(effects:ui.effects)
        let app = AppDelegate(preferences:PreferencesStore(persistence:MemoryPersistence()),runtime:f.runtime,controllers:[],mainWindow:facade)
        app.composeMainWindow(launchEvidence:openApplicationEvidence(property:nil))
        XCTAssertEqual(ui.events.filter { $0 == "create" }.count,1)
        XCTAssertEqual(ui.events.filter { $0 == "show" }.count,1)
        facade.shutdown(); f.runtime.shutdown()
    }
    func testPageMenuAndExternalTaskSharePhysicalWorkAndDetachOnlyPageDetail() {
        let f = Fixture(); var menuFrames: [[MonitoringDelivery]] = []; var renders: [[MonitoringDelivery]] = []
        var renderThreads: [Bool] = []
        let menu = f.runtime.subscribe(category:.cpu) { menuFrames.append($0) }!
        let task = SubscriptionIdentity(consumer:"external.task",incarnation:1)!
        let taskDemand = MonitoringDemand(identity:task,source:.cpuFast,metrics:[MetricCatalog.standard.resolve("cpu.usage")!],details:[],requestedInterval:2)!
        XCTAssertTrue(f.service.register(taskDemand))
        let binding = WindowMonitoringBinding(runtime:f.runtime,category:.cpu,wantsDetail:true,render:{ renders.append($0); renderThreads.append(Thread.isMainThread) })
        binding.attach(); binding.attach(); f.pulse(0)
        XCTAssertEqual(f.count(.cpuFast),3,"One page, one menu, one independent task")
        XCTAssertEqual(f.cpu.requests.count,1,"Shared physical work")
        XCTAssertEqual(f.pulseStarts,1)
        XCTAssertTrue(f.cpu.finish(0,at:0)); f.pulse(0)
        XCTAssertEqual(f.count(.processDetail),1)
        XCTAssertEqual(f.process.requests.count,1)
        XCTAssertEqual(renders.flatMap { $0 }.flatMap(\.samples).last?.state,.available(FiniteNumber(20)!))
        XCTAssertEqual(renderThreads,[true],"Production binding delivers accepted frames on main")
        let before = renders.count
        binding.detach(); binding.detach()
        XCTAssertEqual(f.count(.cpuFast),2); XCTAssertEqual(f.count(.processDetail),0)
        XCTAssertEqual(f.process.cancellations,1)
        XCTAssertFalse(f.process.finish(0,at:0)); f.pulse(0)
        XCTAssertEqual(renders.count,before)
        XCTAssertEqual(f.cpu.cancellations,0)
        f.pulse(2); XCTAssertTrue(f.cpu.finish(1,at:2,number:33)); f.pulse(2)
        XCTAssertEqual(menuFrames.flatMap { $0 }.flatMap(\.samples).last?.state,.available(FiniteNumber(33)!))
        XCTAssertEqual(f.service.takeLatestDelivery(for:task)?.first?.samples.last?.state,.available(FiniteNumber(33)!))
        f.service.cancel(task,source:.cpuFast); f.runtime.unsubscribe(menu); f.runtime.shutdown()
        XCTAssertEqual(f.pulseStops,1)
    }
    func testDeferredPageCallbackBeforeCloseCannotRenderIntoReopenedGeneration() {
        let f = Fixture(); var queued: [() -> Void] = []; var renders: [[MonitoringDelivery]] = []
        let menu = f.runtime.subscribe(category:.cpu) { _ in }!
        let page = WindowMonitoringBinding(runtime:f.runtime,category:.cpu,wantsDetail:false,deliverOnMain:{ queued.append($0) },render:{ renders.append($0) })
        page.attach(); f.pulse(0); XCTAssertTrue(f.cpu.finish(0,at:0)); f.pulse(0)
        XCTAssertEqual(queued.count,1,"The actual production adapter retained a scheduled accepted frame")
        page.detach(); page.attach()
        let old = queued; queued.removeAll(); old.forEach { $0() }
        XCTAssertEqual(renders.count,0,"Old visibility generation cannot draw after reopen")
        f.pulse(2); XCTAssertTrue(f.cpu.finish(1,at:2,number:33)); f.pulse(2)
        XCTAssertEqual(queued.count,1)
        queued.forEach { $0() }; queued.removeAll()
        XCTAssertEqual(renders.count,1)
        XCTAssertEqual(renders.flatMap { $0 }.flatMap(\.samples).map(\.state),[.available(FiniteNumber(33)!)])
        page.detach(); f.runtime.unsubscribe(menu); f.runtime.shutdown()
    }
    private func assertDetailMinimum(_ category: ModuleCategory, minimum: Double, file: StaticString = #filePath, line: UInt = #line) {
        let f = Fixture(); let fast = category == .cpu ? f.cpu : f.network
        let detail = category == .cpu ? f.process : f.interface
        let page = WindowMonitoringBinding(runtime:f.runtime,category:category,wantsDetail:true,render:{ _ in })
        page.attach(); f.pulse(0)
        XCTAssertTrue(fast.finish(0,at:0),file:file,line:line); f.pulse(0)
        XCTAssertTrue(detail.finish(0,at:0),file:file,line:line); f.pulse(0)
        XCTAssertEqual(detail.requests.count,1,file:file,line:line)
        page.detach(); page.attach(); f.pulse(0)
        XCTAssertEqual(detail.requests.count,1,"Reopen cannot bypass completed detail minimum",file:file,line:line)
        XCTAssertEqual(fast.requests.count,1,"Same-clock reopen preserves cadence without a duplicate fast acquisition",file:file,line:line)
        f.pulse(minimum-0.01)
        // Complete the next due fast acquisition to release the shared family slot.
        XCTAssertTrue(fast.finish(1,at:minimum-0.01),file:file,line:line); f.pulse(minimum-0.01)
        XCTAssertEqual(detail.requests.count,1,file:file,line:line)
        f.pulse(minimum)
        XCTAssertEqual(detail.requests.count,2,"Next detail is eligible at exact minimum",file:file,line:line)
        XCTAssertEqual(f.pulseStarts,2,"Detach/reopen owns demand; no history-only pulse")
        page.detach(); f.runtime.shutdown()
    }
    func testCPUPageReopenPreservesTenSecondDetailMinimum() { assertDetailMinimum(.cpu,minimum:10) }
    func testNetworkPageReopenPreservesTenSecondDetailMinimum() { assertDetailMinimum(.network,minimum:10) }
    func testAcceptedRuntimeFramesRecordedOnceAcrossConsumersAndStaleUsesOriginalCapture() {
        let f = Fixture(); var a: [[MonitoringDelivery]] = []; var b: [[MonitoringDelivery]] = []
        let first = f.runtime.subscribe(category:.cpu) { a.append($0) }!
        let second = f.runtime.subscribe(category:.cpu) { b.append($0) }!
        f.pulse(0); XCTAssertTrue(f.cpu.finish(0,at:0)); f.pulse(0)
        let original = f.cpu.result(at:0).samples[0]
        XCTAssertEqual(a.last?.first?.samples,[original]); XCTAssertEqual(b.last?.first?.samples,[original])
        XCTAssertEqual(f.observations(0),[.init(at:0,segment:0,content:.value(original))])
        XCTAssertEqual(f.history.observationCount,1,"Two real accepted deliveries deduplicate by sample")
        f.pulse(0); XCTAssertEqual(f.history.observationCount,1,"Cached consumer frames are not harvested again")
        f.pulse(5)
        XCTAssertEqual(a.last?.first?.samples,[original.markingStale()])
        XCTAssertEqual(f.observations(5),[.init(at:0,segment:0,content:.value(original)),.init(at:5,segment:1,content:.gap(.stale))])
        f.pulse(5); XCTAssertEqual(f.history.observationCount,2)
        XCTAssertEqual(f.cpu.requests.count,2); XCTAssertEqual(f.pulseStarts,1)
        f.runtime.unsubscribe(first); f.runtime.unsubscribe(second); f.runtime.shutdown()
    }
    func testRuntimeForceBoundaryRejectsAcceptedOldGenerationBeforeHistoryForwarding() {
        let f = Fixture(); var delivered: [[MonitoringDelivery]] = []
        let token = f.runtime.subscribe(category:.cpu) { delivered.append($0) }!
        f.pulse(0)
        var reached = 0; var accepted = false
        f.boundary = { boundary in
            if case .beforeRefresh = boundary { reached += 1; accepted = f.cpu.finish(0,at:0,number:91) }
        }
        f.runtime.refresh(token); f.boundary = { _ in }; f.pulse(0)
        XCTAssertEqual(reached,1); XCTAssertTrue(accepted,"Real service accepted old generation before invalidation")
        XCTAssertEqual(f.history.observationCount,0)
        XCTAssertEqual(delivered.count,0)
        XCTAssertTrue(f.cpu.finish(1,at:0,number:33)); f.pulse(0)
        let fresh = f.cpu.result(at:0,number:33).samples[0]
        XCTAssertEqual(delivered.last?.first?.samples,[fresh])
        XCTAssertEqual(f.observations(0),[.init(at:0,segment:0,content:.value(fresh))])
        XCTAssertEqual(f.cpu.requests.count,2); XCTAssertEqual(f.pulseStarts,1)
        f.runtime.unsubscribe(token); f.runtime.shutdown()
    }
    func testRuntimeWakeRecordsOneSleepGapRejectsLateGenerationAndKeepsFreshMeasuringOrder() {
        let f = Fixture(); var delivered: [[MonitoringDelivery]] = []
        let token = f.runtime.subscribe(category:.cpu) { delivered.append($0) }!
        f.pulse(0); XCTAssertTrue(f.cpu.finish(0,at:0)); f.pulse(0)
        let original = f.cpu.result(at:0).samples[0]
        f.pulse(2); f.now = 3
        f.runtime.wake(epoch:7); f.runtime.wake(epoch:7); f.runtime.wake(epoch:6)
        XCTAssertFalse(f.cpu.finish(1,at:2,number:99)); f.pulse(3)
        XCTAssertEqual(f.observations(3),[.init(at:0,segment:0,content:.value(original)),.init(at:3,segment:1,content:.gap(.sleep))])
        XCTAssertTrue(f.cpu.finish(2,at:3,state:.measuring)); f.pulse(3)
        XCTAssertEqual(f.observations(3),[.init(at:0,segment:0,content:.value(original)),.init(at:3,segment:1,content:.gap(.sleep)),.init(at:3,segment:2,content:.gap(.measuring))])
        f.pulse(5); XCTAssertTrue(f.cpu.finish(3,at:5,number:33)); f.pulse(5)
        let fresh = f.cpu.result(at:5,number:33).samples[0]
        XCTAssertEqual(f.observations(5),[.init(at:0,segment:0,content:.value(original)),.init(at:3,segment:1,content:.gap(.sleep)),.init(at:3,segment:2,content:.gap(.measuring)),.init(at:5,segment:2,content:.value(fresh))])
        XCTAssertEqual(delivered.last?.first?.samples,[fresh]); XCTAssertEqual(f.cpu.requests.count,4)
        XCTAssertEqual(f.pulseStarts,1)
        f.runtime.unsubscribe(token); f.runtime.shutdown()
    }
}

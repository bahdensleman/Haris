import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar
final class OpenPortsBindingTests:XCTestCase {
    func testQuitIdentityNeedsSameRegularAppBeforeAndAfterAndNeverMapsAHelper() throws {
        let f=OpenPortsControllerTests.Fixture(),app=f.quit.apps[0]
        let good=OpenPortsBinding.bind([f.row],uid:501,before:[11:app],current:{_ in app},owns:{_ in true})
        XCTAssertEqual(good.records.first?.quitIdentity,app.identity)
        let changed=OpenPortsBinding.bind([f.row],uid:501,before:[11:app],current:{_ in QuitAppsControllerTests.app(11,"example.notes",501,20)},owns:{_ in true})
        XCTAssertEqual(changed.records.count,1);XCTAssertNil(changed.records.first?.quitIdentity)
        let helper=OpenPortsBinding.bind([f.row],uid:501,before:[:],current:{_ in nil},owns:{_ in true})
        XCTAssertEqual(helper.records.count,1);XCTAssertNil(helper.records.first?.quitIdentity)
    }
    func testUnknownOwnershipOrWrongUIDRemovesRowAndProtectedIdentityHasNoAction() {
        let f=OpenPortsControllerTests.Fixture()
        let denied=OpenPortsBinding.bind([f.row],uid:501,before:[:],current:{_ in nil},owns:{_ in false})
        XCTAssertTrue(denied.records.isEmpty);XCTAssertTrue(denied.limited)
        let wrong=OpenPortsBinding.bind([f.row],uid:502,before:[:],current:{_ in nil},owns:{_ in true});XCTAssertTrue(wrong.records.isEmpty);XCTAssertTrue(wrong.limited)
        var protected=f.quit.apps[0];protected.protected=true
        let guarded=OpenPortsBinding.bind([f.row],uid:501,before:[11:protected],current:{_ in protected},owns:{_ in true});XCTAssertEqual(guarded.records.count,1);XCTAssertNil(guarded.records.first?.quitIdentity)
    }
}
final class OpenPortsViewTests:XCTestCase {
    func all(_ v:NSView)->[NSView]{[v]+v.subviews.flatMap(all)}
    func button(_ v:NSView,_ id:String)throws->NSButton{try XCTUnwrap(all(v).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier()==id})}
    func words(_ v:NSView)->String{all(v).compactMap{($0 as? NSTextField)?.stringValue}.joined(separator:" ")}
    func testManualScanAndQuitConfirmation() throws {
        let f=OpenPortsControllerTests.Fixture(),v=OpenPortsView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};XCTAssertTrue(f.callbacks.isEmpty);try button(v,"openPorts.refresh").performClick(nil);f.callbacks.last?(.init(records:[f.row]))
        XCTAssertTrue(words(v).contains("3000"));try button(v,"openPorts.quit."+f.row.id).performClick(nil);XCTAssertTrue(f.quit.requests.isEmpty)
        try button(v,"openPorts.confirm").performClick(nil);XCTAssertEqual(f.quit.requests.count,1)
    }
    func testCLIHasNoQuitButtonAndRendersBothAppearances() throws {
        let f=OpenPortsControllerTests.Fixture(),v=OpenPortsView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};f.owner.refresh();var cli=f.row;cli.quitIdentity=nil;f.callbacks.last?(.init(records:[cli],limited:true))
        XCTAssertNil(all(v).first{$0.accessibilityIdentifier()=="openPorts.quit."+cli.id});XCTAssertTrue(words(v).contains("terminal"));XCTAssertTrue(words(v).contains("Limited"))
        for (appearance,suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            v.appearance=NSAppearance(named:appearance);v.layoutSubtreeIfNeeded();let bitmap=try XCTUnwrap(ovBitmap(of:v))
            if let dir=ProcessInfo.processInfo.environment["HARIS_E_RENDER_DIR"]{try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:dir).appendingPathComponent("e4-\(suffix).png"))}
        }
    }
    func testActualCompositionBindsCardAndBackCancels() throws {
        let f=OpenPortsControllerTests.Fixture()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0});var root:NSView?
        let window=MainWindowController.compose(host:.init(configureAccessory:{},createWindow:{root=$0},showAndActivate:{},hideWindow:{}),runtime:runtime,clock:{0},deliverOnMain:{$0()},contactSupport:{},suggest:{})
        defer{window.shutdown();runtime.shutdown()};window.bindOpenPorts(f.owner);window.open();window.select(.extensions);let view=try XCTUnwrap(root)
        try button(view,"extensions.openPorts.open").performClick(nil);XCTAssertTrue(f.callbacks.isEmpty)
        try button(view,"openPorts.refresh").performClick(nil);try button(view,"openPorts.back").performClick(nil);XCTAssertEqual(f.cancels,1)
        XCTAssertNil(all(view).first{$0.accessibilityIdentifier()=="openPorts.root"})
    }
    /// #572 review: the one Quit deadline counts the time spent detaching E's tools.
    func testQuitDeadlineIncludesTimeSpentDetachingTools() throws {
        var now = 0.0, callbacks: [(OpenPortsScan) -> Void] = []
        let quit = QuitAppsControllerTests.Fixture()
        let owner = OpenPortsController(environment: .init(uid: 501, now: { 100 }, scan: { cb in callbacks.append(cb); return { now += 4 } },
                                                           watchSleep: { _ in {} }), quitApps: quit.owner)
        owner.attach(); owner.refresh()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown(); owner.detach() }
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())), runtime: runtime, controllers: [], openPorts: owner)
        var delays: [TimeInterval] = []
        app.quitClock = { now }; app.afterDelay = { delay, _ in delays.append(delay) }; app.replyToTermination = { _ in }; app.log = { _ in }
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(now, 4, "Detaching cancelled the running port reader")
        XCTAssertEqual(delays, [6], "Four seconds spent detaching leave six of the ten")
    }
    func testQuitTimeoutRepliesOnceAndLateReaderCleanupCannotReplyAgain() throws {
        let f=OpenPortsControllerTests.Fixture();f.owner.attach();f.owner.refresh()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0});defer{runtime.shutdown();f.owner.detach()}
        let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],openPorts:f.owner)
        var replies:[Bool]=[],logs:[String]=[],timeout:(()->Void)?
        app.replyToTermination={replies.append($0)};app.afterDelay={_,cb in timeout=cb};app.log={logs.append($0)}
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateLater)
        try XCTUnwrap(timeout)();XCTAssertEqual(replies,[true]);XCTAssertEqual(logs,["Quit before the owned port reader finished cleanup."])
        f.callbacks.last?(.init());timeout?();XCTAssertEqual(replies,[true]);XCTAssertEqual(logs.count,1)
    }
    func testApplicationQuitCancelsOwnedCommandAndConfirmation() throws {
        let f=OpenPortsControllerTests.Fixture();f.owner.attach();f.owner.refresh()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0});defer{runtime.shutdown();f.owner.detach()}
        let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],openPorts:f.owner)
        var replies:[Bool]=[];app.replyToTermination={replies.append($0)};app.afterDelay={_,_ in}
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateLater);XCTAssertEqual(f.cancels,1);XCTAssertFalse(f.owner.scanning)
        XCTAssertTrue(replies.isEmpty);f.callbacks.last?(.init(unavailable:true));XCTAssertEqual(replies,[true])
    }
}

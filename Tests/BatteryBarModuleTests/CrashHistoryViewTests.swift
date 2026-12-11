import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar
final class CrashHistoryViewTests:XCTestCase {
    func testCurrentReportsOnlyDisclosureIsAlwaysVisible() {
        let f=CrashHistoryControllerTests.Fixture(),view=CrashHistoryView(controller:{f.owner},back:{})
        view.start();defer{view.stop()};XCTAssertTrue(words(view).contains("Current reports only; Retired reports are not included."))
    }

    func all(_ v:NSView)->[NSView]{[v]+v.subviews.flatMap(all)}
    func button(_ v:NSView,_ id:String)throws->NSButton{try XCTUnwrap(all(v).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier()==id})}
    func words(_ v:NSView)->String{all(v).compactMap{($0 as? NSTextField)?.stringValue}.joined(separator:" ")}
    func testManualScanPartialSummary() throws {
        let f=CrashHistoryControllerTests.Fixture(),v=CrashHistoryView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};XCTAssertTrue(f.callbacks.isEmpty);try button(v,"crashHistory.scan").performClick(nil);XCTAssertEqual(f.callbacks.count,1)
        f.callbacks.last?(f.sample);XCTAssertTrue(words(v).contains("Sample Editor"));XCTAssertTrue(words(v).contains("Limited"))
    }
    func testUnavailableCountsAreUnknownAndLightDarkRender() throws {
        let f=CrashHistoryControllerTests.Fixture(),v=CrashHistoryView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};f.owner.scan();f.callbacks.last?(.init(unavailableLocations:2));XCTAssertTrue(words(v).contains("unavailable"));XCTAssertFalse(words(v).contains("App crash reports: 0"))
        f.owner.scan();f.callbacks.last?(f.sample)
        XCTAssertFalse(words(v).contains("Restart reports: 0"));XCTAssertTrue(words(v).contains("Restart reports: —"))
        for (appearance,suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            v.appearance=NSAppearance(named:appearance);v.layoutSubtreeIfNeeded();let bitmap=try XCTUnwrap(ovBitmap(of:v))
            if let dir=ProcessInfo.processInfo.environment["HARIS_E_RENDER_DIR"]{try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:dir).appendingPathComponent("e3-\(suffix).png"))}
        }
    }
    func testComposedGalleryBindsCardBackAndDetachCancellation() throws {
        let f=CrashHistoryControllerTests.Fixture()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0});var root:NSView?
        let window=MainWindowController.compose(host:.init(configureAccessory:{},createWindow:{root=$0},showAndActivate:{},hideWindow:{}),runtime:runtime,clock:{0},deliverOnMain:{$0()},contactSupport:{},suggest:{})
        defer{window.shutdown();runtime.shutdown()};window.bindCrashHistory(f.owner);window.open();window.select(.extensions);let view=try XCTUnwrap(root)
        try button(view,"extensions.crashHistory.open").performClick(nil);XCTAssertTrue(f.callbacks.isEmpty)
        try button(view,"crashHistory.scan").performClick(nil);try button(view,"crashHistory.back").performClick(nil);XCTAssertEqual(f.cancels,1)
        XCTAssertNil(all(view).first{$0.accessibilityIdentifier()=="crashHistory.root"})
    }
    func testApplicationQuitCancelsReader() {
        let f=CrashHistoryControllerTests.Fixture();f.owner.attach();f.owner.scan()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0});defer{runtime.shutdown();f.owner.detach()}
        let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],crashHistory:f.owner)
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateNow);XCTAssertEqual(f.cancels,1);XCTAssertFalse(f.owner.scanning)
    }
}

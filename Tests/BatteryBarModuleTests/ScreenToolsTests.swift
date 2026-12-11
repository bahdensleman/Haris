import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class ScreenToolsControllerTests: XCTestCase {
    func testDisplayChangeAfterStartSnapshotAbortsBeforePresentation() {
        let screen=ScreenToolsDisplay(id:1,frame:CGRect(x:0,y:0,width:800,height:600))
        var screens=[screen],shows=0
        let presentation=ScreenToolsPresentation(validDisplay:{screens.contains($0)},captureFocus:{{}},show:{_,_ in shows += 1;return .init(update:{_ in},close:{_ in})})
        let owner=ScreenToolsController(environment:.init(displays:{screens},preferredDisplay:{1},now:{screens=[];return 0},watch:{_ in {}},everySecond:{_ in {}},present:presentation.present))
        owner.attach();XCTAssertFalse(owner.start(.pixels));XCTAssertEqual(shows,0);XCTAssertNil(owner.session)
    }

    func testLocalEscapeMonitorEndsSessionWithoutOverlayKeyFocus() {
        var key: ((UInt16, NSEvent.ModifierFlags) -> Bool)?, stopped = 0, closed = 0
        let owner = ScreenToolsController(environment: .init(displays: { [.init(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600))] }, preferredDisplay: { 1 }, now: { 0 }, watch: { _ in {} }, everySecond: { _ in {} }, present: { _, _ in .init(update: { _ in }, close: { _ in closed += 1 }) }, watchKey: { receive in key = receive; return { stopped += 1 } }))
        owner.attach(); XCTAssertTrue(owner.start(.pixels)); XCTAssertFalse(key?(49, []) ?? true)
        for modifiers in [NSEvent.ModifierFlags.command,.control,.option] {
            XCTAssertFalse(key?(53,modifiers) ?? true);XCTAssertNotNil(owner.session);XCTAssertEqual(closed,0)
        }
        XCTAssertTrue(key?(53, []) ?? false); XCTAssertNil(owner.session); XCTAssertEqual(closed, 1); XCTAssertEqual(stopped, 1)
        XCTAssertFalse(key?(53, []) ?? true)
    }

    func testPresentationCapturesFocusBeforeShowingAndRestoresExactStartFocus() {
        var focus = "start-window/start-responder", closed = 0
        let screen = ScreenToolsDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let state = ScreenToolSession(id: UUID(), display: screen, mode: .pixels, color: .white, secondsRemaining: nil)
        let presentation = ScreenToolsPresentation(validDisplay: { $0 == screen }, captureFocus: {
            let original = focus; return { focus = original }
        }, show: { _, _ in focus = "overlay"; return .init(update: { _ in }, close: { _ in closed += 1 }) })
        let handle = presentation.present(state, .init(exit: {}, next: {}, previous: {}))
        focus = "another-window"; handle?.close(true)
        XCTAssertEqual(focus, "start-window/start-responder"); XCTAssertEqual(closed, 1)
        var shows = 0
        let changed = ScreenToolsPresentation(validDisplay: { _ in false }, captureFocus: { {} }, show: { _, _ in shows += 1; return nil })
        XCTAssertNil(changed.present(state, .init(exit: {}, next: {}, previous: {}))); XCTAssertEqual(shows, 0)
    }

    final class Fixture {
        var screens = [ScreenToolsDisplay(id:1,frame:CGRect(x:0,y:0,width:1000,height:700)),ScreenToolsDisplay(id:2,frame:CGRect(x:1000,y:0,width:800,height:600))]
        var preferred: UInt32? = 2
        var time: Double = 100
        var events: [(ScreenToolEvent)->Void] = [], ticks: [()->Void] = []
        var actions: [ScreenToolActions] = [], shown: [ScreenToolSession] = [], updates: [ScreenToolSession] = [], restores: [Bool] = []
        var watchersStopped = 0, timersStopped = 0, failPresent = false, exitDuringPresent = false
        lazy var owner = ScreenToolsController(environment:.init(displays:{[unowned self] in screens},preferredDisplay:{[unowned self] in preferred},now:{[unowned self] in time},watch:{[unowned self] callback in events.append(callback);return {[weak self] in self?.watchersStopped += 1}},everySecond:{[unowned self] callback in ticks.append(callback);return {[weak self] in self?.timersStopped += 1}},present:{[unowned self] state,action in
            shown.append(state);actions.append(action)
            if exitDuringPresent {action.exit()}
            if failPresent {return nil}
            return .init(update:{[unowned self] in updates.append($0)},close:{[weak self] in self?.restores.append($0)})
        }))
    }
    func testAttachOnlyListsPreferredScreenAndStartsExactlyOneChosenWindow() throws {
        let f=Fixture();XCTAssertFalse(f.owner.start(.cleaning));f.owner.attach();f.owner.attach()
        XCTAssertEqual(f.events.count,1);XCTAssertEqual(f.owner.selectedID,2);XCTAssertTrue(f.shown.isEmpty)
        XCTAssertTrue(f.owner.start(.cleaning));XCTAssertFalse(f.owner.start(.pixels));XCTAssertEqual(f.shown.count,1)
        let state=try XCTUnwrap(f.owner.session);XCTAssertEqual(state.display,f.screens[1]);XCTAssertEqual(state.color,.black);XCTAssertEqual(state.secondsRemaining,30)
        f.owner.select(1);XCTAssertEqual(f.owner.selectedID,2);f.owner.detach();XCTAssertEqual(f.restores,[false]);XCTAssertEqual(f.watchersStopped,1)
    }
    func testCleaningDeadlineUsesClockAndLateCallbacksCannotEndNewSession() throws {
        let f=Fixture();f.owner.attach();XCTAssertTrue(f.owner.start(.cleaning));let oldTick=try XCTUnwrap(f.ticks.last),oldAction=try XCTUnwrap(f.actions.last)
        f.time=129.1;oldTick();XCTAssertEqual(f.owner.session?.secondsRemaining,1)
        f.time=130;oldTick();XCTAssertNil(f.owner.session);XCTAssertEqual(f.restores,[true]);XCTAssertEqual(f.timersStopped,1)
        XCTAssertTrue(f.owner.start(.pixels));let id=f.owner.session?.id
        oldTick();oldAction.exit();oldAction.next();XCTAssertEqual(f.owner.session?.id,id);XCTAssertEqual(f.owner.session?.color,.white)
        f.owner.end();f.owner.end();XCTAssertEqual(f.restores,[true,true])
    }
    func testManualPixelColorsAndNoTimerOrAutoAdvance() throws {
        let f=Fixture();f.owner.attach();XCTAssertTrue(f.owner.start(.pixels));let action=try XCTUnwrap(f.actions.last)
        XCTAssertNil(f.owner.session?.secondsRemaining);XCTAssertTrue(f.ticks.isEmpty)
        for color in [ScreenToolColor.black,.red,.green,.blue,.white] {action.next();XCTAssertEqual(f.owner.session?.color,color)}
        action.previous();XCTAssertEqual(f.owner.session?.color,.blue);f.owner.end()
    }
    func testMissingOrChangedDisplayEndsWithoutSwitchingAndUnknownChoiceCannotStart() {
        let f=Fixture();f.owner.attach();XCTAssertTrue(f.owner.start(.pixels));f.screens.removeLast();f.events.last?(.displaysChanged)
        XCTAssertNil(f.owner.session);XCTAssertNil(f.owner.selectedID);XCTAssertFalse(f.owner.canStart);XCTAssertFalse(f.owner.start(.pixels));XCTAssertEqual(f.shown.count,1)
        f.owner.select(1);XCTAssertTrue(f.owner.start(.pixels));f.screens[0] = .init(id:1,frame:CGRect(x:0,y:0,width:900,height:600));f.events.last?(.displaysChanged)
        XCTAssertNil(f.owner.session);XCTAssertEqual(f.restores,[false,false]);f.owner.detach()
        let g=Fixture();g.preferred=nil;g.owner.attach();XCTAssertFalse(g.owner.canStart)
    }
    func testAllLifecycleBoundariesCloseOnceAndDetachedObserversStayStale() {
        for event in [ScreenToolEvent.inactive,.sleep,.quit] {
            let f=Fixture();f.owner.attach();XCTAssertTrue(f.owner.start(.cleaning));f.events.last?(event)
            XCTAssertNil(f.owner.session);XCTAssertEqual(f.restores,[false]);XCTAssertEqual(f.timersStopped,1);f.owner.detach()
        }
        let f=Fixture();f.owner.attach();let old=f.events.last;f.owner.detach();f.owner.attach();XCTAssertTrue(f.owner.start(.pixels));old?(.inactive)
        XCTAssertNotNil(f.owner.session);f.owner.detach()
    }
    func testReleasingOwnerCancelsObserverTimerAndClosesWindow() {
        var stoppedWatch=0,stoppedTimer=0,closed=0
        var owner:ScreenToolsController? = .init(environment:.init(displays:{[.init(id:1,frame:CGRect(x:0,y:0,width:800,height:600))]},preferredDisplay:{1},now:{0},watch:{_ in {stoppedWatch += 1}},everySecond:{_ in {stoppedTimer += 1}},present:{_,_ in .init(update:{_ in},close:{_ in closed += 1})}))
        owner?.attach();XCTAssertTrue(owner?.start(.cleaning) == true);weak var reference=owner;owner=nil
        XCTAssertNil(reference);XCTAssertEqual(stoppedWatch,1);XCTAssertEqual(stoppedTimer,1);XCTAssertEqual(closed,1)
    }
    func testFailedOrReentrantPresentationAndInvalidClockLeaveNoOwnedWindow() {
        let f=Fixture();f.failPresent=true;f.owner.attach();XCTAssertFalse(f.owner.start(.cleaning));XCTAssertNil(f.owner.session);XCTAssertTrue(f.ticks.isEmpty)
        let g=Fixture();g.exitDuringPresent=true;g.owner.attach();XCTAssertFalse(g.owner.start(.cleaning));XCTAssertNil(g.owner.session);XCTAssertEqual(g.restores.count,1);XCTAssertTrue(g.ticks.isEmpty)
        let h=Fixture();h.owner.attach();h.time = .nan;XCTAssertFalse(h.owner.start(.cleaning));XCTAssertTrue(h.shown.isEmpty)
    }
}

final class ScreenToolsViewTests: XCTestCase {
    func testHiddenPixelControlsRevealAfterTenSecondsAndOldDeadlineIsIgnored() {
        var deadlines: [(Double, () -> Void)] = []
        let state = ScreenToolSession(id: UUID(), display: .init(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600)), mode: .pixels, color: .white, secondsRemaining: nil)
        let view = ScreenToolsOverlayView(session: state, actions: .init(exit: {}, next: {}, previous: {}), afterDelay: { deadlines.append(($0, $1)) })
        XCTAssertTrue(view.handleKey(4)); XCTAssertTrue(view.controlsHidden); XCTAssertEqual(deadlines.first?.0, 10)
        view.handleKey(4); view.handleKey(4); deadlines[0].1(); XCTAssertTrue(view.controlsHidden)
        deadlines[1].1(); XCTAssertFalse(view.controlsHidden)
    }

    private func all(_ view:NSView)->[NSView]{[view]+view.subviews.flatMap(all)}
    func testApprovedPageStartsOnlyOnExplicitActionAndStoppingTheViewKeepsTheSession() throws {
        let f=ScreenToolsControllerTests.Fixture(),view=ScreenToolsView(controller:{f.owner},back:{})
        view.start();defer{view.stop()};XCTAssertTrue(f.shown.isEmpty);XCTAssertNotNil(view.firstControl)
        let words=all(view).compactMap{($0 as? NSTextField)?.stringValue}.joined(separator:" ")
        XCTAssertTrue(words.contains("Keyboard and system shortcuts remain active"));XCTAssertTrue(words.contains("30 seconds"))
        let select=try XCTUnwrap(all(view).compactMap{$0 as? NSPopUpButton}.first);XCTAssertEqual(select.indexOfSelectedItem,2)
        let start=try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "screenTools.clean"})
        start.performClick(nil);XCTAssertEqual(f.shown.count,1);XCTAssertFalse(start.isEnabled);view.stop();XCTAssertNotNil(f.owner.session);XCTAssertTrue(f.restores.isEmpty)
        view.start();XCTAssertEqual(f.shown.count,1);XCTAssertFalse(start.isEnabled);f.owner.detach()
    }
    func testPageRendersBothAppearancesAndMissingDisplayDisablesStart() throws {
        let f=ScreenToolsControllerTests.Fixture(),view=ScreenToolsView(controller:{f.owner},back:{})
        view.start();defer{view.stop()}
        for (name,suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            view.appearance=NSAppearance(named:name);view.layoutSubtreeIfNeeded()
            let bitmap=try XCTUnwrap(ovBitmap(of:view)),color=try XCTUnwrap(bitmap.colorAt(x:4,y:4)?.usingColorSpace(.sRGB))
            if suffix == "light"{XCTAssertGreaterThan(color.brightnessComponent,0.8)}else{XCTAssertLessThan(color.brightnessComponent,0.3)}
            if let directory=ProcessInfo.processInfo.environment["HARIS_E1_RENDER_DIR"]{try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:directory).appendingPathComponent("screen-tools-\(suffix).png"))}
        }
        f.screens=[];f.events.last?(.displaysChanged)
        for id in ["screenTools.clean","screenTools.pixels"] {
            let button=try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == id});XCTAssertFalse(button.isEnabled)
        }
    }
    func testOverlayDrawsPureColorsAndKeyboardNeverConsumesSystemShortcuts() throws {
        let screen=ScreenToolsDisplay(id:99,frame:CGRect(x:0,y:0,width:800,height:600))
        var state=ScreenToolSession(id:UUID(),display:screen,mode:.pixels,color:.white,secondsRemaining:nil)
        var exits=0,next=0,previous=0
        let view=ScreenToolsOverlayView(session:state,actions:.init(exit:{exits += 1},next:{next += 1},previous:{previous += 1}))
        XCTAssertTrue(view.handleKey(53));XCTAssertEqual(exits,1)
        XCTAssertTrue(view.handleKey(124));XCTAssertTrue(view.handleKey(49));XCTAssertTrue(view.handleKey(123));XCTAssertEqual(next,2);XCTAssertEqual(previous,1)
        XCTAssertFalse(view.handleKey(49,modifiers:.command));XCTAssertFalse(view.handleKey(124,modifiers:.control));XCTAssertFalse(view.handleKey(0))
        let expected:[ScreenToolColor:NSColor]=[.white:.white,.black:.black,.red:.red,.green:.green,.blue:.blue]
        for color in ScreenToolColor.allCases {
            state.color=color;view.update(state);view.layoutSubtreeIfNeeded()
            let bitmap=try XCTUnwrap(ovBitmap(of:view)),pixel=try XCTUnwrap(bitmap.colorAt(x:700,y:700)?.usingColorSpace(.sRGB)),target=try XCTUnwrap(expected[color]?.usingColorSpace(.sRGB))
            XCTAssertEqual(pixel.redComponent,target.redComponent,accuracy:0.02);XCTAssertEqual(pixel.greenComponent,target.greenComponent,accuracy:0.02);XCTAssertEqual(pixel.blueComponent,target.blueComponent,accuracy:0.02)
            if let directory=ProcessInfo.processInfo.environment["HARIS_E1_RENDER_DIR"]{try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:directory).appendingPathComponent("pixel-\(color).png"))}
        }
        let exit=try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "screenTools.overlay.exit"});exit.performClick(nil);XCTAssertEqual(exits,2)
    }
    func testCleaningOverlayShowsCountdownAndDoesNotChangeColorOrHideExit() throws {
        var state=ScreenToolSession(id:UUID(),display:.init(id:99,frame:CGRect(x:0,y:0,width:800,height:600)),mode:.cleaning,color:.black,secondsRemaining:30)
        var exits=0,changes=0
        let view=ScreenToolsOverlayView(session:state,actions:.init(exit:{exits += 1},next:{changes += 1},previous:{changes += 1}))
        XCTAssertFalse(view.handleKey(4));XCTAssertFalse(view.handleKey(49));XCTAssertFalse(view.handleKey(123));XCTAssertEqual(changes,0)
        state.secondsRemaining=1;view.update(state);view.layoutSubtreeIfNeeded()
        XCTAssertTrue(all(view).compactMap{$0 as? NSTextField}.contains{$0.stringValue == "Cleaning · 1 second"})
        let exit=try XCTUnwrap(all(view).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "screenTools.overlay.exit"});XCTAssertFalse(exit.isHiddenOrHasHiddenAncestor)
        if let directory=ProcessInfo.processInfo.environment["HARIS_E1_RENDER_DIR"],let bitmap=ovBitmap(of:view){try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:directory).appendingPathComponent("cleaning-overlay.png"))}
        XCTAssertTrue(view.handleKey(53));XCTAssertEqual(exits,1)
    }
    func testFreeGalleryCardExists() throws {
        let page=ExtensionsView(suggest:{})
        XCTAssertNotNil(all(page).first{$0.accessibilityIdentifier() == "extensions.screenTools.open"})
        XCTAssertNil(all(page).first{$0.accessibilityIdentifier() == "extensions.screenTools.pro"})
    }
}

final class ScreenToolsIntegrationTests: XCTestCase {
    private func all(_ view:NSView?)->[NSView]{view.map{[$0]+$0.subviews.flatMap{all($0)}} ?? []}
    func testApplicationQuitClosesOwnedSessionBeforeTermination() {
        let f=ScreenToolsControllerTests.Fixture();f.owner.attach();XCTAssertTrue(f.owner.start(.cleaning))
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
        let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],screenTools:f.owner)
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateNow)
        XCTAssertNil(f.owner.session);XCTAssertEqual(f.restores,[false]);XCTAssertEqual(f.watchersStopped,1);runtime.shutdown()
    }
    func testRealComposedRouteBindsOwnerReturnsFocusAndLeavingKeepsTheSession() throws {
        let f=ScreenToolsControllerTests.Fixture()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
        var root:NSView?
        let window=MainWindowController.compose(host:.init(configureAccessory:{},createWindow:{root=$0},showAndActivate:{},hideWindow:{}),runtime:runtime,clock:{0},deliverOnMain:{$0()},contactSupport:{},suggest:{})
        defer{window.shutdown();runtime.shutdown()};window.bindScreenTools(f.owner);window.open();window.select(.extensions)
        let open=try XCTUnwrap(all(root).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "extensions.screenTools.open"})
        let entry=try XCTUnwrap(all(root).first{$0.nextKeyView === all(root).first{$0.accessibilityIdentifier() == "extensions.healthReport.open"}})
        open.performClick(nil)
        let back=try XCTUnwrap(all(root).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "screenTools.back"})
        XCTAssertTrue(entry.nextKeyView === back)
        let clean=try XCTUnwrap(all(root).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "screenTools.clean"});clean.performClick(nil)
        XCTAssertEqual(f.shown.count,1);back.performClick(nil);XCTAssertNotNil(f.owner.session)
        XCTAssertTrue(f.restores.isEmpty);XCTAssertTrue(entry.nextKeyView === all(root).first{$0.accessibilityIdentifier() == "extensions.healthReport.open"})
        open.performClick(nil);f.owner.end();XCTAssertTrue(f.owner.start(.pixels));window.select(.overview);XCTAssertNotNil(f.owner.session);f.owner.detach()
    }
    func testMainWindowOcclusionKeepsTheOverlaySessionAndUncoveringRestartsNothing() throws {
        let f=ScreenToolsControllerTests.Fixture()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
        var root:NSView?
        let window=MainWindowController.compose(host:.init(configureAccessory:{},createWindow:{root=$0},showAndActivate:{},hideWindow:{}),runtime:runtime,clock:{0},deliverOnMain:{$0()},contactSupport:{},suggest:{})
        defer{window.shutdown();runtime.shutdown()};window.bindScreenTools(f.owner);window.open();window.select(.extensions)
        try XCTUnwrap(all(root).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "extensions.screenTools.open"}).performClick(nil)
        try XCTUnwrap(all(root).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "screenTools.clean"}).performClick(nil)
        XCTAssertEqual(f.shown.count,1);XCTAssertNotNil(f.owner.session);let id=f.owner.session?.id
        window.windowOcclusionChanged(onScreen:false);XCTAssertEqual(f.owner.session?.id,id);XCTAssertTrue(f.restores.isEmpty);XCTAssertEqual(f.shown.count,1)
        window.windowOcclusionChanged(onScreen:true);XCTAssertEqual(f.owner.session?.id,id);XCTAssertTrue(f.restores.isEmpty);XCTAssertEqual(f.shown.count,1)
        try XCTUnwrap(f.actions.last).exit();XCTAssertNil(f.owner.session);XCTAssertEqual(f.restores,[true]);f.owner.detach()
    }
    func testUnshownNativeWindowRoutesEscapeAndHiddenControlsExposeWholePixelFill() throws {
        let state=ScreenToolSession(id:UUID(),display:.init(id:99,frame:CGRect(x:20,y:30,width:800,height:600)),mode:.pixels,color:.blue,secondsRemaining:nil)
        var exits=0
        let window=ScreenToolsWindow(session:state,actions:.init(exit:{exits += 1},next:{},previous:{}));defer{window.close()}
        XCTAssertFalse(window.isVisible);XCTAssertTrue(window.canBecomeKey);XCTAssertFalse(window.canBecomeMain)
        let event=try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",isARepeat:false,keyCode:53))
        XCTAssertTrue(window.performKeyEquivalent(with:event));XCTAssertEqual(exits,1)
        let controls=try XCTUnwrap(all(window.overlay).first{$0.accessibilityIdentifier() == "screenTools.overlay.controls"})
        XCTAssertTrue(window.overlay.handleKey(4));XCTAssertTrue(controls.isHidden)
        XCTAssertTrue(window.overlay.handleKey(4));XCTAssertFalse(controls.isHidden)
    }
}

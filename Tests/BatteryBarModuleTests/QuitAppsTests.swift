import XCTest
import AppKit
@testable import BatteryBar

final class QuitAppsControllerTests: XCTestCase {
    func testRequestStatusSurvivesPollingUntilClosedOrStillRunning() throws {
        let f=Fixture();f.owner.attach();defer{f.owner.detach()};f.owner.select(f.apps[0].identity,true);f.owner.review();f.owner.confirm(try XCTUnwrap(f.owner.confirmation).id)
        let sent=f.owner.message;try XCTUnwrap(f.polls.last)();XCTAssertEqual(f.owner.message,sent)
        for _ in 0..<9 {try XCTUnwrap(f.polls.last)()};XCTAssertTrue(f.owner.message.hasPrefix("Still running"))
        let g=Fixture();g.owner.attach();defer{g.owner.detach()};g.owner.select(g.apps[0].identity,true);g.owner.review();g.owner.confirm(try XCTUnwrap(g.owner.confirmation).id)
        g.apps.removeFirst();try XCTUnwrap(g.polls.last)();XCTAssertTrue(g.owner.message.hasPrefix("Closed"))
    }

    func testSameNameAndBundleUsePIDInListAndSingleOrMultipleConfirmation() {
        let f=Fixture();f.apps=[Self.app(11),Self.app(12)];f.owner.attach();defer{f.owner.detach()}
        XCTAssertEqual(f.owner.apps.map{f.owner.displayName($0)},["Sample Notes (pid 11)","Sample Notes (pid 12)"])
        f.owner.select(f.apps[0].identity,true);f.owner.review();XCTAssertEqual(f.owner.confirmation?.labels,["Sample Notes (pid 11)"])
        f.owner.select(f.apps[1].identity,true);f.owner.review();XCTAssertEqual(f.owner.confirmation?.labels,["Sample Notes (pid 11)","Sample Notes (pid 12)"])
    }

    func testSingleSelectedDuplicateStillShowsBundle() {
        let f=Fixture(); f.owner.attach(); defer { f.owner.detach() }
        f.owner.select(f.apps[0].identity,true); f.owner.review()
        XCTAssertEqual(f.owner.confirmation?.labels,["Sample Notes (example.notes)"])
    }

    func testCorruptKeepOpenListRemainsUntouchedUntilExplicitAdd() throws {
        let f=Fixture(); let corrupt=Data("broken".utf8); f.storage=corrupt
        f.owner.attach(); defer { f.owner.detach() }; XCTAssertTrue(f.owner.available); XCTAssertTrue(f.owner.exclusions.isEmpty)
        XCTAssertTrue(f.owner.message.contains("could not be read")); f.owner.refresh(); XCTAssertEqual(f.storage,corrupt)
        f.owner.keepOpen(f.apps[0].identity,false); XCTAssertEqual(f.storage,corrupt)
        f.owner.keepOpen(f.apps[0].identity,true); XCTAssertNotEqual(f.storage,corrupt); XCTAssertEqual(f.owner.exclusions,["example.notes"])
    }

    func testFullKeepOpenListDropsUninstalledEntriesAndShowsCount() throws {
        let f=Fixture(); f.storage=try JSONEncoder().encode((0..<100).map {"example.old\($0)"}); f.installed=["example.old0"]
        f.owner.attach(); defer { f.owner.detach() }; f.owner.keepOpen(f.apps[0].identity,true)
        XCTAssertEqual(f.owner.exclusions,["example.old0","example.notes"]); XCTAssertEqual(f.owner.keepOpenSummary,"Keep open · 2 apps")
    }

    func testUnrelatedWorkspaceChangePreservesSelectionAndConfirmation() throws {
        let f=Fixture(); f.owner.attach(); defer { f.owner.detach() }; let id=f.apps[0].identity
        f.owner.select(id,true); f.owner.review(); let review=f.owner.confirmation
        f.apps.append(Self.app(14,"example.viewer")); f.callbacks.last?()
        XCTAssertEqual(f.owner.selected,[id]); XCTAssertEqual(f.owner.confirmation,review)
        f.apps.removeAll {$0.identity == id}; f.callbacks.last?()
        XCTAssertNil(f.owner.confirmation); XCTAssertTrue(f.owner.selected.isEmpty); XCTAssertTrue(f.owner.message.contains("no longer running"))
    }

    func testRequestedTargetPollsToProvenExitAndPreRequestDisappearanceIsNotListed() throws {
        let f=Fixture(); f.owner.attach(); defer { f.owner.detach() }; let id=f.apps[0].identity
        f.owner.select(id,true); f.owner.review(); f.owner.confirm(try XCTUnwrap(f.owner.confirmation).id)
        f.apps.removeFirst(); f.exitEvidence=nil; f.callbacks.last?(); XCTAssertEqual(f.owner.results[id],.requested)
        f.exitEvidence=true; try XCTUnwrap(f.polls.last)(); XCTAssertEqual(f.owner.results[id],.closed)
        XCTAssertEqual(f.delays.first,1); XCTAssertLessThanOrEqual(f.polls.count,10)
        let g=Fixture(); g.owner.attach(); defer { g.owner.detach() }; let gone=g.apps[0].identity
        g.owner.select(gone,true); g.owner.review(); let confirmation=try XCTUnwrap(g.owner.confirmation)
        g.apps.removeFirst(); g.owner.confirm(confirmation.id); XCTAssertEqual(g.owner.results[gone],.notListed); XCTAssertTrue(g.requests.isEmpty)
    }

    func testDuplicateNamesCarrySafeBundleDisambiguators() throws {
        let f=Fixture(); f.owner.attach(); defer { f.owner.detach() }
        f.apps.forEach { f.owner.select($0.identity,true) }; f.owner.review()
        XCTAssertEqual(f.owner.confirmation?.labels,["Sample Notes (example.notes)","Sample Notes (example.editor)"])
        XCTAssertFalse(f.owner.confirmation?.labels.contains(where: {$0.contains("/")}) ?? true)
    }

    func testEveryOwnBundleInstanceIsExcluded() throws {
        let f=Fixture(); f.apps.append(Self.app(45,"example.haris")); f.ownBundle="example.haris"
        f.owner.attach(); defer { f.owner.detach() }; XCTAssertEqual(f.owner.apps.count,2)
    }

    func testAliveButUnlistedTargetIsChangedAndNothingIsSent() throws {
        let f=Fixture(); f.owner.attach(); defer { f.owner.detach() }; let id=f.apps[0].identity
        f.owner.select(id,true); f.owner.review(); let confirmation=try XCTUnwrap(f.owner.confirmation)
        f.apps.removeFirst(); f.alive=[11,12]; f.owner.confirm(confirmation.id)
        XCTAssertEqual(f.owner.results[id],.changed); XCTAssertTrue(f.requests.isEmpty)
        let g=Fixture(); g.owner.attach(); defer { g.owner.detach() }; let gone=g.apps[0].identity
        g.owner.select(gone,true); g.owner.review(); let review=try XCTUnwrap(g.owner.confirmation)
        g.apps.removeFirst(); g.alive=[12]; g.owner.confirm(review.id)
        XCTAssertEqual(g.owner.results[gone],.notListed); XCTAssertTrue(g.requests.isEmpty)
    }

    func testMixedOutcomesFinishPollingWithSummaryThatRefreshKeepsGone() throws {
        for (second,summary) in [(QuitAppResult.refused,"1 closed, 1 refused"),(.notListed,"1 closed, 1 no longer listed")] {
            let f=Fixture(); f.owner.attach(); let ids=f.apps.map(\.identity)
            ids.forEach { f.owner.select($0,true) }; f.owner.review(); let confirmation=try XCTUnwrap(f.owner.confirmation)
            if second == .refused { f.responses[12] = .refused } else { f.apps.removeLast() }
            f.owner.confirm(confirmation.id)
            XCTAssertEqual(f.owner.results[ids[0]],.requested); XCTAssertEqual(f.owner.results[ids[1]],second); XCTAssertTrue(f.owner.polling)
            f.apps.removeAll { $0.identity == ids[0] }; try XCTUnwrap(f.polls.last)()
            XCTAssertEqual(f.owner.results[ids[0]],.closed); XCTAssertFalse(f.owner.polling)
            XCTAssertTrue(f.owner.message.hasPrefix(summary),f.owner.message)
            let polls=f.polls.count; f.owner.refresh(); f.callbacks.last?()
            XCTAssertFalse(f.owner.message.hasPrefix("Quit requests sent"),f.owner.message); XCTAssertFalse(f.owner.polling); XCTAssertEqual(f.polls.count,polls)
            f.owner.detach()
        }
    }

    static func app(_ pid:Int32=11,_ bundle:String="example.notes",_ uid:UInt32=501,_ start:UInt64=10)->QuitApp {
        .init(identity:.init(pid:pid,startSeconds:start,startMicroseconds:1,uid:uid,bundleID:bundle),name:"Sample Notes")
    }
    final class Fixture {
        var apps=[QuitAppsControllerTests.app(),QuitAppsControllerTests.app(12,"example.editor")]
        var installed:Set<String>?
        var polls:[()->Void]=[], delays:[Double]=[]
        var ownBundle: String?
        var reads=0, requests:[QuitAppIdentity]=[], callbacks:[()->Void]=[], stops=0
        var storage:Data?,badRead=false,badSave=false,listFails=false
        var exitEvidence:Bool? = true
        var response=QuitAppResult.requested
        var responses:[Int32:QuitAppResult]=[:]
        var alive:Set<Int32>?
        var duringRequest:(()->Void)?
        lazy var owner=QuitAppsController(environment:.init(uid:501,ownPID:99,list:{[unowned self] in reads += 1;if listFails{throw NSError(domain:"fixture",code:1)};return apps},request:{[unowned self] id in requests.append(id);duringRequest?();return responses[id.pid] ?? response},watch:{[unowned self] cb in callbacks.append(cb);return {[weak self] in self?.stops += 1}},loadExclusions:{[unowned self] in if badRead{throw NSError(domain:"fixture",code:2)};return storage},saveExclusions:{[unowned self] data in if badSave{throw NSError(domain:"fixture",code:3)};storage=data},hasExited:{[unowned self] id in apps.contains{$0.identity==id} ? false:exitEvidence}, ownBundleID: ownBundle, afterDelay: { [unowned self] delay, action in delays.append(delay); polls.append(action) }, isInstalled: { [unowned self] id in installed.map { $0.contains(id) } }, isAlive: { [unowned self] pid in alive.map { $0.contains(pid) } }))
    }
    func testOnlyEligibleOwnAppsNoDefaultSelectionOrQuit() {
        let f=Fixture();var background=Self.app(18);background.regular=false;var protected=Self.app(19);protected.protected=true
        f.apps += [Self.app(99),Self.app(2,"com.apple.finder"),Self.app(20,"example.other",502),Self.app(21,""),background,protected]
        XCTAssertEqual(f.reads,0);f.owner.attach();defer{f.owner.detach()}
        XCTAssertEqual(f.owner.apps.count,2);XCTAssertTrue(f.owner.available);XCTAssertTrue(f.owner.selected.isEmpty);XCTAssertTrue(f.requests.isEmpty)
        f.owner.review();XCTAssertNil(f.owner.confirmation)
    }
    func testExplicitConfirmationCancelAndOneUseOnly() throws {
        let f=Fixture();f.owner.attach();defer{f.owner.detach()};f.owner.select(f.apps[0].identity,true);f.owner.review()
        let first=try XCTUnwrap(f.owner.confirmation);XCTAssertEqual(first.apps,[f.apps[0]]);XCTAssertTrue(f.requests.isEmpty)
        f.owner.cancelConfirmation();f.owner.confirm(first.id);XCTAssertTrue(f.requests.isEmpty)
        f.owner.review();let next=try XCTUnwrap(f.owner.confirmation);f.owner.confirm(next.id);f.owner.confirm(next.id)
        XCTAssertEqual(f.requests,[f.apps[0].identity]);XCTAssertEqual(f.owner.results[f.apps[0].identity],.requested);XCTAssertTrue(f.owner.selected.isEmpty)
    }
    func testRecycledPIDOrChangedOwnershipCannotQuit() throws {
        for replacement in [Self.app(11,"example.notes",501,20),Self.app(11,"example.notes",502)] {
            let f=Fixture();f.owner.attach();f.owner.select(f.apps[0].identity,true);f.owner.review();let review=try XCTUnwrap(f.owner.confirmation)
            f.apps[0]=replacement;f.owner.confirm(review.id);XCTAssertTrue(f.requests.isEmpty);XCTAssertEqual(f.owner.results[review.apps[0].identity],.changed);f.owner.detach()
        }
    }
    func testExclusionsSavedAndReappliedAndInvalidateApproval() throws {
        let f=Fixture();f.owner.attach();f.owner.select(f.apps[0].identity,true);f.owner.review();let review=try XCTUnwrap(f.owner.confirmation)
        f.owner.keepOpen(f.apps[0].identity,true);f.owner.confirm(review.id);XCTAssertTrue(f.requests.isEmpty);XCTAssertFalse(f.owner.selected.contains(f.apps[0].identity))
        XCTAssertEqual(try JSONDecoder().decode([String].self,from:XCTUnwrap(f.storage)),["example.notes"])
        f.owner.detach();f.owner.attach();f.owner.select(f.apps[0].identity,true);f.owner.review();XCTAssertNil(f.owner.confirmation)
        f.owner.keepOpen(f.apps[0].identity,false);f.owner.select(f.apps[0].identity,true);f.owner.review();XCTAssertNotNil(f.owner.confirmation);f.owner.detach()
    }
    func testCorruptOversizedAndUnreadableExclusionsUseExplicitEmptyList() {
        for data in [Data("broken".utf8),try! JSONEncoder().encode(Array(repeating:"example.app",count:101)),Data(repeating:65,count:32769)] {
            let f=Fixture();f.storage=data;f.owner.attach();XCTAssertTrue(f.owner.available);XCTAssertTrue(f.owner.exclusions.isEmpty);f.owner.select(f.apps[0].identity,true);f.owner.review();XCTAssertNotNil(f.owner.confirmation);XCTAssertEqual(f.storage,data);f.owner.detach()
        }
        let f=Fixture();f.badRead=true;f.owner.attach();XCTAssertTrue(f.owner.available);XCTAssertTrue(f.owner.message.contains("could not be read"));f.owner.detach()
        let g=Fixture();g.owner.attach();g.badSave=true;g.owner.keepOpen(g.apps[0].identity,true);XCTAssertFalse(g.owner.available);g.owner.review();XCTAssertNil(g.owner.confirmation);g.owner.detach()
    }
    func testRefusalAndRequestAreNotClosedAndRefreshShowsActualExit() throws {
        for result in [QuitAppResult.requested,.refused] {
            let f=Fixture();f.response=result;f.owner.attach();f.owner.select(f.apps[0].identity,true);f.owner.review();f.owner.confirm(try XCTUnwrap(f.owner.confirmation).id)
            XCTAssertEqual(f.owner.results[f.apps[0].identity],result)
            f.owner.refresh();XCTAssertEqual(f.owner.results[f.apps[0].identity],result == .requested ? .stillOpen:.refused)
            let id=f.apps.removeFirst().identity;f.callbacks.last?();if result == .requested{XCTAssertEqual(f.owner.results[id],.closed)};f.owner.detach()
        }
    }
    func testMissingListingWithoutExitEvidenceDoesNotClaimClosed() throws {
        let f=Fixture();f.owner.attach();defer{f.owner.detach()};f.owner.select(f.apps[0].identity,true);f.owner.review();f.owner.confirm(try XCTUnwrap(f.owner.confirmation).id)
        let id=f.apps.removeFirst().identity;f.exitEvidence=nil;f.callbacks.last?()
        XCTAssertNotEqual(f.owner.results[id],.closed)
    }
    func testDetachInvalidatesApprovalAndReentrantDetachStopsRemainingRequests() throws {
        let f=Fixture();f.owner.attach();let old=f.callbacks.last
        for app in f.apps{f.owner.select(app.identity,true)};f.owner.review();let pending=try XCTUnwrap(f.owner.confirmation)
        f.owner.detach();f.owner.confirm(pending.id);XCTAssertTrue(f.requests.isEmpty);XCTAssertEqual(f.stops,1)
        f.owner.attach();let reads=f.reads;old?();XCTAssertEqual(f.reads,reads)
        for app in f.apps{f.owner.select(app.identity,true)};f.owner.review();f.duringRequest={f.owner.detach()};f.owner.confirm(try XCTUnwrap(f.owner.confirmation).id)
        XCTAssertEqual(f.requests.count,1);f.duringRequest=nil
    }
    func testRefreshFailureAndNewSelectionInvalidateExistingConfirmation() throws {
        let f=Fixture();f.owner.attach();f.owner.select(f.apps[0].identity,true);f.owner.review();let pending=try XCTUnwrap(f.owner.confirmation)
        f.owner.select(f.apps[1].identity,true);f.owner.confirm(pending.id);XCTAssertTrue(f.requests.isEmpty)
        f.listFails=true;f.owner.refresh();XCTAssertFalse(f.owner.available);XCTAssertNil(f.owner.confirmation);f.owner.detach()
    }
}

final class QuitAppsViewTests:XCTestCase {
    func testNoticeListFooterActionsAndSeparateConfirmationOrder() throws {
        let f=QuitAppsControllerTests.Fixture(),v=QuitAppsView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};f.owner.select(f.apps[0].identity,true);f.owner.review()
        XCTAssertEqual(v.sectionOrder,["notice","list","footer","actions","confirmation"])
        XCTAssertTrue(v.footer.arrangedSubviews.compactMap{($0 as? NSTextField)?.stringValue}.contains(f.owner.keepOpenSummary))
        XCTAssertTrue(v.footer.arrangedSubviews.compactMap{($0 as? NSTextField)?.stringValue}.contains("Haris, Finder and background services are protected. Nothing starts selected."))
        XCTAssertFalse(all(v.body).contains{($0 as? NSTextField)?.stringValue == "Confirmation before sending"})
        XCTAssertTrue(all(v.confirmationCard).contains{($0 as? NSTextField)?.stringValue == "Confirmation before sending"})
        let heading=try XCTUnwrap(v.note.attributedStringValue.attribute(.font,at:0,effectiveRange:nil) as? NSFont)
        XCTAssertEqual(heading,NSFont.systemFont(ofSize:14,weight:.semibold))
    }

    func testMockupRowsKeepOpenAndConfirmationWording() throws {
        let f=QuitAppsControllerTests.Fixture(), view=QuitAppsView(controller:{f.owner},back:{})
        view.start(); defer {view.stop()}
        func words()->String {all(view).compactMap {($0 as? NSTextField)?.stringValue}.joined(separator:" ")}
        XCTAssertTrue(view.note.drawsBackground);XCTAssertGreaterThan(try XCTUnwrap(view.note.backgroundColor).alphaComponent,0)
        XCTAssertTrue(words().contains("APP")); XCTAssertTrue(words().contains("SELECT TO QUIT")); XCTAssertTrue(words().contains("KEEP OPEN"))
        XCTAssertTrue(words().contains("no memory-saving estimate")); XCTAssertTrue(words().contains("Keep open · 0 apps"))
        XCTAssertEqual(try button(view,"quitApps.select.11").title,"Not selected")
        try button(view,"quitApps.select.11").performClick(nil); XCTAssertEqual(try button(view,"quitApps.select.11").title,"Selected")
        try button(view,"quitApps.review").performClick(nil); XCTAssertTrue(words().contains("Confirmation before sending")); XCTAssertTrue(words().contains("Ask Sample Notes to quit?"))
        XCTAssertEqual(try button(view,"quitApps.confirm").title,"Send Quit Request")
        let buttons=all(try XCTUnwrap(try button(view,"quitApps.cancel").superview)).compactMap {$0 as? NSButton}
        XCTAssertEqual(buttons.map(\.title),["Cancel","Send Quit Request"])
    }

    func all(_ v:NSView)->[NSView]{[v]+v.subviews.flatMap(all)}
    func button(_ v:NSView,_ id:String)throws->NSButton {try XCTUnwrap(all(v).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier()==id})}
    func testNoDefaultQuitAndInlineConfirmationRequiresSeparateClick() throws {
        let f=QuitAppsControllerTests.Fixture();var backs=0
        let v=QuitAppsView(controller:{f.owner},back:{backs += 1});v.start();defer{v.stop()}
        XCTAssertTrue(f.requests.isEmpty);let review=try button(v,"quitApps.review");XCTAssertFalse(review.isEnabled)
        try button(v,"quitApps.select.11").performClick(nil);XCTAssertTrue(review.isEnabled);review.performClick(nil)
        XCTAssertTrue(f.requests.isEmpty);try button(v,"quitApps.cancel").performClick(nil);XCTAssertTrue(f.requests.isEmpty)
        review.performClick(nil);try button(v,"quitApps.confirm").performClick(nil);XCTAssertEqual(f.requests.count,1)
        try button(v,"quitApps.back").performClick(nil);XCTAssertEqual(backs,1)
    }
    func testClosedAppResultRemainsVisibleAfterItLeavesTheList() throws {
        let f=QuitAppsControllerTests.Fixture(),v=QuitAppsView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};try button(v,"quitApps.select.11").performClick(nil);try button(v,"quitApps.review").performClick(nil)
        try button(v,"quitApps.confirm").performClick(nil);f.apps.removeFirst();f.callbacks.last?()
        XCTAssertTrue(all(v).compactMap{($0 as? NSTextField)?.stringValue}.contains("Sample Notes: Closed"))
    }
    func testKeepOpenCannotBeSelectedAndViewsRenderLightDark() throws {
        let f=QuitAppsControllerTests.Fixture(),v=QuitAppsView(controller:{f.owner},back:{})
        v.start();defer{v.stop()};try button(v,"quitApps.keep.11").performClick(nil)
        XCTAssertFalse(try button(v,"quitApps.select.11").isEnabled)
        let words=all(v).compactMap{($0 as? NSTextField)?.stringValue}.joined(separator:" ");XCTAssertTrue(words.contains("Nothing is forced"))
        for (appearance,suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            v.appearance=NSAppearance(named:appearance);v.layoutSubtreeIfNeeded();let bitmap=try XCTUnwrap(ovBitmap(of:v));let color=try XCTUnwrap(bitmap.colorAt(x:4,y:4)?.usingColorSpace(.sRGB))
            if suffix=="light" {XCTAssertGreaterThan(color.brightnessComponent,0.8)} else {XCTAssertLessThan(color.brightnessComponent,0.3)}
            if let dir=ProcessInfo.processInfo.environment["HARIS_E_RENDER_DIR"] {try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:dir).appendingPathComponent("e2-\(suffix).png"))}
        }
    }
    func testFreeGalleryIsScrollableAndRoutesWithoutQuitting() throws {
        let v=ExtensionsView(suggest:{});v.attach();defer{v.detach()}
        let open=try button(v,"extensions.quitApps.open");XCTAssertNil(all(v).first{$0.accessibilityIdentifier()=="extensions.quitApps.pro"})
        XCTAssertNotNil(all(v).compactMap{$0 as? NSScrollView}.first{$0.accessibilityIdentifier()=="extensions.gallery.scroll"})
        open.performClick(nil);XCTAssertNotNil(all(v).first{$0.accessibilityIdentifier()=="quitApps.root"})
        try button(v,"quitApps.back").performClick(nil);XCTAssertNil(all(v).first{$0.accessibilityIdentifier()=="quitApps.root"})
    }
}

import BatteryBarCore
import BatteryBarPlatform
final class QuitAppsIntegrationTests:XCTestCase {
    func testComposedMainWindowBindsAndDetachInvalidatesConfirmation() throws {
        let f=QuitAppsControllerTests.Fixture(),helper=QuitAppsViewTests()
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
        var root:NSView?
        let window=MainWindowController.compose(host:.init(configureAccessory:{},createWindow:{root=$0},showAndActivate:{},hideWindow:{}),runtime:runtime,clock:{0},deliverOnMain:{$0()},contactSupport:{},suggest:{})
        defer{window.shutdown();runtime.shutdown()};window.bindQuitApps(f.owner);window.open();window.select(.extensions)
        let view=try XCTUnwrap(root);try helper.button(view,"extensions.quitApps.open").performClick(nil)
        try helper.button(view,"quitApps.select.11").performClick(nil);try helper.button(view,"quitApps.review").performClick(nil)
        let pending=try XCTUnwrap(f.owner.confirmation);window.select(.overview);f.owner.confirm(pending.id)
        XCTAssertTrue(f.requests.isEmpty);XCTAssertEqual(f.stops,1)
    }
    func testApplicationQuitStopsPendingAppRequests() throws {
        let f=QuitAppsControllerTests.Fixture();f.owner.attach();f.owner.select(f.apps[0].identity,true);f.owner.review();let pending=try XCTUnwrap(f.owner.confirmation)
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
        defer{runtime.shutdown();f.owner.detach()}
        let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],quitApps:f.owner)
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateNow);f.owner.confirm(pending.id)
        XCTAssertTrue(f.requests.isEmpty);XCTAssertEqual(f.stops,1)
    }
}

final class LiveQuitAppsTests: XCTestCase {
    func testNilLaunchDateIdentityIsListedAndQuittableAndAfterThrowIsSent() throws {
        var info=proc_bsdinfo();info.pbi_pid=11;info.pbi_uid=501;info.pbi_ruid=501;info.pbi_svuid=501;info.pbi_start_tvsec=10;info.pbi_start_tvusec=1
        let id=try XCTUnwrap(QuitAppsNative.identity(pid:11,info:info,uid:501,bundle:"example.notes",launchDate:nil))
        let f=QuitAppsControllerTests.Fixture();f.apps=[.init(identity:id,name:"Sample Notes")];f.owner.attach();defer{f.owner.detach()}
        XCTAssertEqual(f.owner.apps.count,1);f.owner.select(id,true);f.owner.review();f.owner.confirm(try XCTUnwrap(f.owner.confirmation).id);XCTAssertEqual(f.requests,[id])
        let app=App();app.throwAfterRequest=true
        XCTAssertEqual(QuitAppsNative.request(id,application:app,uid:501,ownPID:99,ownBundle:nil),.sentUnclear);XCTAssertEqual(app.requests,1)
    }

    final class App: QuitAppsApplication {
        var processIdentifier: Int32 = 11
        var snapshots: [QuitApp?] = [QuitAppsControllerTests.app()]
        var throwAfterRequest = false
        var reads = 0, requests = 0, throwsRead = false, throwsQuit = false, accepts = true
        func snapshot() throws -> QuitApp? { reads += 1; if throwsRead || (throwAfterRequest && requests > 0) { throw CocoaError(.fileReadUnknown) }; return snapshots[min(reads - 1, snapshots.count - 1)] }
        func terminateNormally() throws -> Bool { requests += 1; if throwsQuit { throw CocoaError(.fileWriteUnknown) }; return accepts }
    }
    func testLiveTargetThatBecameAccessoryReadsChangedAndNothingIsSent() throws {
        let target=App(), id=QuitAppsControllerTests.app().identity
        var env=QuitAppsEnvironment.live(running:{ [target] }, processAlive:{ _ in nil })
        var sent:[QuitAppIdentity]=[]
        env.uid=501; env.ownPID=99; env.ownBundleID=nil; env.request={ sent.append($0); return .requested }; env.watch={ _ in {} }
        env.loadExclusions={ nil }; env.saveExclusions={ _ in }; env.afterDelay={ _,_ in }; env.isInstalled={ _ in nil }
        let owner=QuitAppsController(environment:env); owner.attach(); defer { owner.detach() }
        XCTAssertEqual(owner.apps.map(\.identity),[id]); owner.select(id,true); owner.review(); let confirmation=try XCTUnwrap(owner.confirmation)
        target.snapshots=[nil] // Became an accessory app: the live snapshot drops it, but its pid is still running.
        owner.confirm(confirmation.id)
        XCTAssertEqual(owner.results[id],.changed); XCTAssertTrue(sent.isEmpty); XCTAssertEqual(target.requests,0)
        XCTAssertEqual(QuitAppsNative.processAlive(getpid()),true); XCTAssertNil(QuitAppsNative.processAlive(0))
    }
    func testExactIdentityIsCheckedTwiceBeforeAndOnceAfterNormalQuit() {
        let app=App(), id=QuitAppsControllerTests.app().identity
        XCTAssertEqual(QuitAppsNative.request(id, application:app, uid:501, ownPID:99, ownBundle:"example.haris"),.requested)
        XCTAssertEqual(app.reads,3); XCTAssertEqual(app.requests,1)
        for replacement in [QuitAppsControllerTests.app(12), QuitAppsControllerTests.app(11,"example.notes",501,20), QuitAppsControllerTests.app(11,"example.notes",502), QuitAppsControllerTests.app(11,"example.changed")] {
            let changed=App(); changed.snapshots=[QuitAppsControllerTests.app(),replacement]
            XCTAssertEqual(QuitAppsNative.request(id, application:changed, uid:501, ownPID:99, ownBundle:"example.haris"),.changed); XCTAssertEqual(changed.requests,0)
        }
        let after=App(); after.snapshots=[QuitAppsControllerTests.app(),QuitAppsControllerTests.app(),QuitAppsControllerTests.app(11,"example.changed")]
        XCTAssertEqual(QuitAppsNative.request(id, application:after, uid:501, ownPID:99, ownBundle:"example.haris"),.sentUnclear); XCTAssertEqual(after.requests,1)
    }
    func testProtectedBundlesRefusalAndThrownOperationsFailSafe() {
        for bundle in ["example.haris","com.apple.finder"] {
            let app=App(); let target=QuitAppsControllerTests.app(11,bundle); app.snapshots=[target]
            XCTAssertEqual(QuitAppsNative.request(target.identity, application:app, uid:501, ownPID:99, ownBundle:"example.haris"),.changed); XCTAssertEqual(app.requests,0)
        }
        let app=App(); app.throwsRead=true
        XCTAssertEqual(QuitAppsNative.request(QuitAppsControllerTests.app().identity, application:app, uid:501, ownPID:99, ownBundle:nil),.changed); XCTAssertEqual(app.requests,0)
        let refused=App(); refused.accepts=false
        XCTAssertEqual(QuitAppsNative.request(QuitAppsControllerTests.app().identity, application:refused, uid:501, ownPID:99, ownBundle:nil),.refused)
        let throwing=App(); throwing.throwsQuit=true
        XCTAssertEqual(QuitAppsNative.request(QuitAppsControllerTests.app().identity, application:throwing, uid:501, ownPID:99, ownBundle:nil),.sentUnclear); XCTAssertEqual(throwing.requests,1)
    }
}

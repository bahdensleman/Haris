import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class ExternalDisksTests: XCTestCase {
    func testOnlyNativeRefusalMentionsPossiblyUnmountedDisk() {
        let native=ExternalDiskRefusal(status:0xc010,message:nil)
        XCTAssertTrue(ExternalDisksView.failureText(native).contains("may already be unmounted"))
        XCTAssertEqual(ExternalDisksView.failureText(.changed),"The disk changed; try again.")
        XCTAssertEqual(ExternalDisksView.failureText(.speedTest),"A speed test is running on this disk.")
    }

    func testControllerSchedulesWatchdogBeforeValidationReturns() throws {
        let disk=Fixture().disk;var now=0.0, timer:(()->Void)?, delay:Double?
        let owner=ExternalDisksController(environment:.init(load:{$0(.init(disks:[disk]))},users:{_,_ in},operations:.init(snapshot:{_ in},unmount:{_,_ in XCTFail("Not validated")},eject:{_,_ in},clock:{now}),schedule:{delay=$0;timer=$1}))
        owner.refresh();XCTAssertTrue(owner.confirm(try XCTUnwrap(owner.confirmation())))
        XCTAssertEqual(delay,30);XCTAssertNotNil(timer);now=30;timer?();XCTAssertEqual(owner.adapter.statuses[disk.id],.awaitingSystem)
    }

    func testSpeedReservationExplainsEjectRefusal() throws {
        let f = Fixture(), lease = DiagnosticLease(); let token = try XCTUnwrap(lease.acquire(.diskSpeed,device:9)); defer { lease.release(token) }
        let owner = ExternalDisksController(environment:.init(load:{$0(.init(disks:[f.disk]))},users:{_,_ in},operations:.init(snapshot:{$0(.init(disks:[f.disk]))},unmount:{_,_ in XCTFail("Busy")},eject:{_,_ in},clock:{0})),lease:lease)
        owner.refresh(); _ = owner.confirm(try XCTUnwrap(owner.confirmation()))
        XCTAssertEqual(owner.adapter.reasons["disk9"],"A speed test is running on this disk.")
    }

    func testRepeatedRenderingDoesNotAccumulateConstraints() {
        let f = Fixture(); f.view.start(); f.loadCallbacks.last?(.init(disks:[f.disk]))
        let before = all(f.view).reduce(0) { $0 + $1.constraints.count }
        f.controller.refresh(); f.loadCallbacks.last?(.init(disks:[f.disk]))
        XCTAssertEqual(all(f.view).reduce(0) { $0 + $1.constraints.count }, before); f.view.stop()
    }

    func testEscapeUsesConfirmationCancelAndNeverSubmits() throws {
        let f = Fixture(); f.load(); let plan = try XCTUnwrap(f.controller.confirmation())
        let alert = ExternalDisksView.confirmationAlert(plan)
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\u{1b}")
        f.controller.cancelConfirmation(); XCTAssertEqual(f.unmounts, 0)
    }

    func testRepeatedUsersClickWhilePendingDoesNothing() {
        let f = Fixture(); f.load(); var first = 0, second = 0
        f.controller.users(of: "disk9") { _ in first += 1 }
        f.controller.users(of: "disk9") { _ in second += 1 }
        XCTAssertEqual(f.usageCallbacks.count, 1); XCTAssertEqual(second, 0)
        f.usageCallbacks.first?(DiskUsageAdapter.parse(Data())); XCTAssertEqual(first, 1)
    }

    func testReattachRefreshesAndRendersChangedInventory() {
        let f = Fixture(); f.view.start(); f.loadCallbacks.last?(.init(disks:[f.disk])); f.view.stop()
        f.view.start(); XCTAssertEqual(f.loadCallbacks.count, 2)
        f.loadCallbacks.last?(.init(disks:[]))
        XCTAssertTrue(all(f.view).compactMap { ($0 as? NSTextField)?.stringValue }.joined().contains("No external disks")); f.view.stop()
    }

    func testSharedReservationSurvivesDetachWatchdogAndRejectsBothOrders() throws {
        let lease = DiagnosticLease(), f = Fixture()
        var now = 0.0, unmounts = 0
        var completion: ((Bool) -> Void)?
        let owner = ExternalDisksController(environment: .init(load: { $0(.init(disks: [f.disk])) }, users: { _,_ in },
            operations: .init(snapshot: { $0(.init(disks: [f.disk])) }, unmount: { _, done in unmounts += 1; done(true) },
                              eject: { _, done in completion = done }, clock: { now })), lease: lease)
        owner.refresh(); let plan = try XCTUnwrap(owner.confirmation())
        let benchmark = try XCTUnwrap(lease.acquire(.diskSpeed, device: f.disk.identity))
        _ = owner.confirm(plan); XCTAssertEqual(unmounts, 0)
        lease.release(benchmark); XCTAssertTrue(owner.confirm(plan)); XCTAssertEqual(unmounts, 1)
        let view = ExternalDisksView(controller: { owner }, back: {}); view.start(); view.stop()
        now = 31; owner.adapter.updateWatchdog(); owner.stopRemaining()
        XCTAssertNil(lease.acquire(.diskSpeed, device: f.disk.identity))
        let old = try XCTUnwrap(completion); old(true)
        let new = try XCTUnwrap(lease.acquire(.diskSpeed, device: f.disk.identity))
        old(true); XCTAssertNil(lease.acquire(.eject, device: f.disk.identity)); lease.release(new)
    }
    final class Fixture {
        var loadCallbacks: [(ExternalDiskSnapshot) -> Void] = []
        var usageCallbacks: [(DiskUsageEvidence) -> Void] = []
        var ejectCallbacks: [(Bool) -> Void] = []
        var unmounts = 0
        var confirmations: [(Bool) -> Void] = []
        let disk = ExternalDisk(id: "disk9", identity: 9, name: "Fixture", volumes: [.init(id: "disk9s1", name: "First"),.init(id: "disk9s2", name: "Second")], external: true, physical: true, ejectable: true, containsStartup: false, volumesComplete: true)
        lazy var controller = ExternalDisksController(environment: .init(load: { [unowned self] in loadCallbacks.append($0) },
            users: { [unowned self] _,done in usageCallbacks.append(done) },
            operations: .init(snapshot: { [unowned self] done in done(.init(disks:[disk])) },
                              unmount: { [unowned self] _,done in unmounts += 1; done(true) },
                              eject: { [unowned self] _,done in ejectCallbacks.append(done) },clock:{0})))
        func load() { controller.refresh(); loadCallbacks.last?(.init(disks:[disk])) }
        lazy var view = ExternalDisksView(controller: { [unowned self] in controller },back:{},confirm:{[unowned self] value,done in
            XCTAssertEqual(value.disks.flatMap(\.volumes).map(\.name),["First","Second"]);confirmations.append(done)
        })
    }
    private func all(_ view: NSView) -> [NSView] { [view]+view.subviews.flatMap(all) }
    private func click(_ id: String, _ view: NSView) throws {
        let button = try XCTUnwrap(all(view).compactMap {$0 as? NSButton}.first {$0.accessibilityIdentifier()==id})
        XCTAssertTrue(button.isEnabled)
        if let action=button.action,let target=button.target as? NSObject { _=target.perform(action,with:button) }
    }
    func testCreatingControllerDoesNotAcquireAndStaleRefreshCannotReplaceSnapshot() {
        let f=Fixture(); _=f.controller; XCTAssertTrue(f.loadCallbacks.isEmpty)
        f.controller.refresh(); f.controller.refresh(); XCTAssertEqual(f.loadCallbacks.count,2)
        guard f.loadCallbacks.count==2 else {return}
        f.loadCallbacks[1](.init(disks:[f.disk]));f.loadCallbacks[0](.init(disks:[]))
        XCTAssertEqual(f.controller.snapshot.disks,[f.disk]);XCTAssertFalse(f.controller.loading)
    }
    func testConfirmationIsRequiredAndPendingEjectSurvivesPageDetach() throws {
        let f=Fixture();f.view.start();f.loadCallbacks.last?(.init(disks:[f.disk]))
        try click("externalDisks.eject.disk9",f.view);XCTAssertEqual(f.unmounts,0)
        XCTAssertEqual(f.confirmations.count,1);f.confirmations.first?(true)
        XCTAssertEqual(f.unmounts,1);XCTAssertTrue(f.controller.adapter.isBusy)
        f.view.stop();XCTAssertTrue(f.controller.adapter.isBusy)
        f.ejectCallbacks.first?(true);XCTAssertEqual(f.controller.adapter.statuses["disk9"],.ejected)
    }
    func testCancelledOrDetachedConfirmationCannotEject() throws {
        for detach in [false,true] {
            let f=Fixture();f.view.start();f.loadCallbacks.last?(.init(disks:[f.disk]))
            try click("externalDisks.eject.disk9",f.view)
            if detach {f.view.stop()}; f.confirmations.first?(detach)
            XCTAssertEqual(f.unmounts,0)
        }
    }
    func testRefreshClearsOldResultsAndLookupDoesNotSurviveChangedInventory() throws {
        let f=Fixture();f.load();let plan=try XCTUnwrap(f.controller.confirmation())
        XCTAssertTrue(f.controller.confirm(plan));f.ejectCallbacks.first?(true)
        f.controller.refresh();f.loadCallbacks.last?(.init(disks:[f.disk]))
        XCTAssertTrue(f.controller.adapter.statuses.isEmpty)
        var evidence: DiskUsageEvidence?;f.controller.users(of:"disk9"){evidence=$0}
        f.controller.refresh();f.loadCallbacks.last?(.init(disks:[]))
        f.usageCallbacks.first?(DiskUsageAdapter.parse(Data("p1\ncExample\n".utf8)))
        XCTAssertNil(evidence)
    }
    func testViewLabelsIncompleteListAndDisablesUnsafeActions() throws {
        let f=Fixture();f.view.start()
        let incomplete=ExternalDisk(id:"disk9",identity:9,name:"Fixture",volumes:f.disk.volumes,external:true,physical:true,ejectable:true,containsStartup:false,volumesComplete:false)
        f.loadCallbacks.last?(.init(disks:[incomplete],complete:false))
        let buttons=all(f.view).compactMap{$0 as? NSButton}
        XCTAssertFalse(try XCTUnwrap(buttons.first{$0.accessibilityIdentifier()=="externalDisks.eject.disk9"}).isEnabled)
        XCTAssertFalse(try XCTUnwrap(buttons.first{$0.accessibilityIdentifier()=="externalDisks.ejectAll"}).isEnabled)
        XCTAssertNotNil(f.view.firstControl)
        let words=all(f.view).compactMap{($0 as? NSTextField)?.stringValue}.joined(separator:" ")
        XCTAssertTrue(words.contains("Full disk identity and volume list unavailable."))
    }
    func testNativeViewRendersBothAppearancesWithSyntheticDisk() throws {
        let f = Fixture(); f.view.start(); defer { f.view.stop() }
        f.loadCallbacks.last?(.init(disks: [f.disk]))
        for (name, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            f.view.appearance = NSAppearance(named: name); f.view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(ovBitmap(of: f.view))
            let background = try XCTUnwrap(bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
            if suffix == "light" { XCTAssertGreaterThan(background.brightnessComponent, 0.8) }
            else { XCTAssertLessThan(background.brightnessComponent, 0.3) }
            if let directory = ProcessInfo.processInfo.environment["HARIS_D1_RENDER_DIR"] {
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("external-disks-native-" + suffix + ".png"))
            }
        }
    }

    func testToolHeadingIsVisibleAndConfirmationIncludesEveryVolumeWithCancelDefault() throws {
        let f = Fixture(); f.view.start(); defer { f.view.stop() }
        f.loadCallbacks.last?(.init(disks: [f.disk])); f.view.layoutSubtreeIfNeeded()
        let title = try XCTUnwrap(all(f.view).compactMap { $0 as? NSTextField }.first { $0.stringValue == "External Disks" })
        XCTAssertFalse(title.isHiddenOrHasHiddenAncestor); XCTAssertGreaterThan(title.bounds.width, 100)
        let plan = try XCTUnwrap(f.controller.confirmation())
        let alert = ExternalDisksView.confirmationAlert(plan)
        let text = alert.accessoryView.map { all($0).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ") } ?? ""
        XCTAssertTrue(text.contains("First")); XCTAssertTrue(text.contains("Second"))
        XCTAssertEqual(alert.buttons.first?.title, "Cancel")
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\u{1b}")
        XCTAssertTrue(alert.accessoryView is NSScrollView)
    }

}

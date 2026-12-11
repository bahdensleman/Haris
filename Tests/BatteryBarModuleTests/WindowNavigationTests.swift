import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBar

final class WindowNavigationTests: XCTestCase {
    final class Fixture {
        var events: [String] = []
        var views: [WindowPage: NSView] = [:]
        var deliveries: [WindowPage: [(@escaping (NSView) -> Void) -> Void]] = [:]
        var queued: [() -> Void] = []
        var root: NSView?
        var snapshot = WindowTaskSnapshot(taskID: nil, statusText: "", canStop: false)
        var stops: [String] = []
        var onFactory: ((WindowPage) -> Void)?
        var onAttach: ((WindowPage) -> Void)?
        var onDetach: ((WindowPage) -> Void)?
        func content(_ page: WindowPage) -> WindowPageContent {
            events.append("factory:\(page.rawValue)")
            let view = NSView(); views[page] = view
            onFactory?(page)
            return .init(view: view, attach: { deliver in
                self.events.append("attach:\(page.rawValue)")
                self.deliveries[page, default: []].append(deliver)
                self.onAttach?(page)
                return {
                    self.events.append("detach:\(page.rawValue)")
                    self.onDetach?(page)
                }
            })
        }
        func shell() -> WindowNavigationShell {
            WindowNavigationShell(makeContent: content, deliverOnMain: { self.queued.append($0) })
        }
        func controller() -> MainWindowController {
            .compose(host: .init(configureAccessory: { self.events.append("configure") },
                createWindow: { self.root = $0; self.events.append("create") },
                showAndActivate: { self.events.append("show") },
                hideWindow: { self.events.append("hide") }), makeContent: content,
                externalTaskSnapshot: { self.snapshot }, requestStop: { self.stops.append($0) },
                deliverOnMain: { self.queued.append($0) })
        }
        func flush() { let work = queued; queued.removeAll(); work.forEach { $0() } }
    }
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func buttons(_ root: NSView?) -> [NSButton] { root.map { descendants($0).compactMap { $0 as? NSButton } } ?? [] }
    func click(_ button: NSButton?) {
        if let button, let action = button.action { _ = button.target?.perform(action, with: button) }
    }
    func testDefaultContentHasHonestHeadingsMessagesAndNoFeatureActions() {
        let titles = ["Overview", "Menu Bar", "Battery", "Reports", "Disk", "Apps", "Extensions", "Alerts", "Settings"]
        for (index, page) in WindowPage.allCases.enumerated() {
            let content = WindowNavigationShell.defaultContent(page)
            let texts = descendants(content.view).compactMap { ($0 as? NSTextField)?.stringValue }
            if index == 0 {
                // Future pages remain disabled; Activity Monitor is a real action.
                XCTAssertTrue(content.view is OverviewView)
                XCTAssertTrue(texts.contains("Overview")); XCTAssertTrue(texts.contains("Your Mac at a glance"))
                XCTAssertTrue(texts.contains("Not live"))
                XCTAssertFalse(texts.contains("Overview details are not available yet."))
                XCTAssertEqual(buttons(content.view).map(\.title).sorted(), ["Activity Monitor", "Analyze Disk", "View Battery"])
                XCTAssertTrue(buttons(content.view).filter { ["View Battery", "Analyze Disk"].contains($0.title) }.allSatisfy { !$0.isEnabled })
                XCTAssertNil(ovFind(content.view, "overview.card.assistant"), "No AI Assistant card")
            } else {
                XCTAssertEqual(texts, [titles[index], "\(titles[index]) is not available yet."])
                XCTAssertTrue(buttons(content.view).isEmpty)
            }
            let before = descendants(content.view).map(ObjectIdentifier.init)
            var deliveries = 0
            let detach = content.attach { _ in deliveries += 1 }
            XCTAssertEqual(deliveries, 0)
            XCTAssertEqual(descendants(content.view).map(ObjectIdentifier.init), before)
            detach(); detach()
            XCTAssertEqual(deliveries, 0)
            XCTAssertEqual(descendants(content.view).map(ObjectIdentifier.init), before)
        }
    }
    func testComposedReportsControlsIncludePeriodThenExportBeforeReturningToSidebar() throws {
        let f = try CSVExportFixture(composed: true); defer { f.cleanup() }
        let page = try XCTUnwrap(f.main?.reportsPage?.view)
        let period = try XCTUnwrap(f.find("reports.period"))
        let export = try f.button("reports.export")
        XCTAssertEqual(buttons(page).map(\.title), ["Export CSV…"], "The composed Reports page has its export action")
        XCTAssertTrue(page.firstControl === period)
        XCTAssertTrue(period.nextKeyView === export)
        XCTAssertTrue(export.nextKeyView === page.exitKeyView)
        XCTAssertNotNil(page.exitKeyView)
        // Preserve the shared window's cyclic Tab navigation with this new control.
        var cursor: NSView? = page.exitKeyView
        var seen = Set<ObjectIdentifier>()
        while let view = cursor, view !== period, seen.insert(ObjectIdentifier(view)).inserted {
            cursor = view.nextKeyView
        }
        XCTAssertTrue(cursor === period, "Window Tab loop returns to Reports period")
    }

    func testConstructionActualHierarchyAndSelectors() {
        let f = Fixture(); let shell = f.shell()
        XCTAssertEqual(f.events, ["factory:0"])
        XCTAssertEqual(shell.selectedPage, .overview)
        XCTAssertTrue(f.views[.overview]?.superview != nil)
        let nav = buttons(shell.view).filter { $0.title != "Stop" }
        let labels = ["Overview", "Menu Bar", "Battery", "Reports", "Disk", "Apps", "Extensions", "Alerts", "Settings"]
        XCTAssertEqual(nav.map(\.title), labels)
        XCTAssertEqual(nav.map { $0.accessibilityLabel() }, labels.map(Optional.some))
        XCTAssertEqual(nav.map(\.keyEquivalentModifierMask), Array(repeating: NSEvent.ModifierFlags.command, count: 9))
        let stop = buttons(shell.view).first { $0.title == "Stop" }
        XCTAssertNotNil(stop)
        for index in 0..<9 {
            let button = nav.indices.contains(index) ? nav[index] : nil
            let next = index < 8 && nav.indices.contains(index + 1) ? nav[index + 1] : stop
            XCTAssertNotNil(button)
            XCTAssertTrue(button != nil && next != nil && button?.nextKeyView === next)
        }
        let host = f.views[.overview]?.superview
        XCTAssertNotNil(host)
        XCTAssertEqual(host?.subviews.count, 1)
        XCTAssertEqual(nav.map(\.tag), Array(0...8))
        XCTAssertEqual(nav.map(\.keyEquivalent), (1...9).map(String.init))
        for page in WindowPage.allCases {
            let button = nav.first { $0.tag == page.rawValue }; click(button)
            XCTAssertEqual(shell.selectedPage, page)
            XCTAssertTrue(f.views[page]?.superview != nil)
            XCTAssertTrue(host != nil && f.views[page]?.superview === host)
            XCTAssertEqual(host?.subviews.count, 1)
            XCTAssertTrue(f.views.filter { $0.key != page }.values.allSatisfy { $0.superview == nil })
            XCTAssertEqual(button?.state, .on)
        }
        let before = f.events; shell.select(.settings); XCTAssertEqual(f.events, before)
        let invalid = NSButton(); invalid.tag = 999
        if let action = nav.first?.action { _ = nav.first?.target?.perform(action, with: invalid) }
        XCTAssertEqual(shell.selectedPage, .settings)
    }
    func testBeginRequiresRenderingAndSynchronousDelivery() {
        let f = Fixture(); var mutations = 0
        f.onAttach = { page in f.deliveries[page]?.last? { _ in mutations += 1 } }
        let shell = f.shell(); let end = shell.beginPresentation()
        XCTAssertEqual(f.events, ["factory:0"])
        XCTAssertEqual(mutations, 0)
        shell.setRendering(true); f.flush()
        XCTAssertEqual(f.events, ["factory:0", "attach:0"])
        XCTAssertEqual(mutations, 1)
        shell.setRendering(false); end(); end()
        XCTAssertEqual(f.events, ["factory:0", "attach:0", "detach:0"])
    }
    func testSwitchCacheHiddenSelectionAndReopen() {
        let f = Fixture(); let c = f.controller(); c.open(); c.open()
        let original = f.root
        c.select(.battery); c.select(.battery); c.close(); c.select(.disk); c.open()
        XCTAssertTrue(original != nil && original === f.root)
        XCTAssertEqual(f.events, ["factory:0", "configure", "create", "attach:0", "show", "show", "detach:0", "factory:2", "attach:2", "detach:2", "hide", "factory:4", "attach:4", "show"])
        XCTAssertTrue(f.views[.disk]?.superview != nil)
        XCTAssertEqual(f.stops, [])
    }
    func testQueuedOldDeliveriesAfterSwitchCloseReopenAndShutdown() {
        let f = Fixture(); let shell = f.shell(); var rendered: [String] = []
        let end = shell.beginPresentation(); shell.setRendering(true)
        f.deliveries[.overview]?.last? { _ in rendered.append("old-switch") }
        shell.select(.battery); f.flush(); XCTAssertEqual(rendered, [])
        f.deliveries[.battery]?.last? { _ in rendered.append("old-close") }
        shell.setRendering(false); end(); f.flush(); XCTAssertEqual(rendered, [])
        let end2 = shell.beginPresentation(); shell.setRendering(true)
        f.deliveries[.battery]?.first? { _ in rendered.append("old-reopen") }
        f.deliveries[.battery]?.last? { view in XCTAssertTrue(view === f.views[.battery]); rendered.append("current") }
        f.flush(); XCTAssertEqual(rendered, ["current"])
        f.deliveries[.battery]?.last? { _ in rendered.append("old-shutdown") }
        shell.shutdown(); shell.shutdown(); end2(); f.flush()
        XCTAssertEqual(rendered, ["current"])
        XCTAssertEqual(f.events, ["factory:0", "attach:0", "detach:0", "factory:2", "attach:2", "detach:2", "attach:2", "detach:2"])
    }
    func testDetachReentrantDeliveryAndSelection() {
        let f = Fixture(); let shell = f.shell(); var rendered = 0
        f.onDetach = { page in
            f.deliveries[page]?.last? { _ in rendered += 1 }; shell.select(.disk)
        }
        _ = shell.beginPresentation(); shell.setRendering(true); shell.select(.battery); f.flush()
        XCTAssertEqual(rendered, 0); XCTAssertEqual(shell.selectedPage, .disk)
        XCTAssertTrue(f.views[.disk]?.superview != nil)
        XCTAssertEqual(f.events, ["factory:0", "attach:0", "detach:0", "factory:4", "attach:4"])
    }
    func testFactoryAndAttachReentrantSelectionCloseShutdown() {
        for mode in 0...2 {
            let f = Fixture(); let shell = f.shell()
            _ = shell.beginPresentation(); shell.setRendering(true)
            f.onFactory = { page in
                if page == .battery { if mode == 0 { shell.select(.disk) } else if mode == 1 { shell.setRendering(false) } else { shell.shutdown() } }
            }
            shell.select(.battery)
            XCTAssertTrue(f.events.contains("factory:2"))
            XCTAssertFalse(f.events.contains("attach:2"))
            if mode == 0 { XCTAssertEqual(shell.selectedPage, .disk); XCTAssertTrue(f.views[.disk]?.superview != nil) }
            if mode == 2 {
                XCTAssertNil(f.views[.battery]?.superview)
                XCTAssertFalse(descendants(shell.view).contains { $0 === f.views[.battery] })
            }
        }
        for mode in 0...2 {
            let f = Fixture(); let shell = f.shell()
            f.onAttach = { page in
                if page == .overview { if mode == 0 { shell.select(.disk) } else if mode == 1 { shell.setRendering(false) } else { shell.shutdown() } }
            }
            _ = shell.beginPresentation(); shell.setRendering(true)
            XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 1)
            if mode == 0 { XCTAssertEqual(shell.selectedPage, .disk); XCTAssertTrue(f.views[.disk]?.superview != nil) }
        }
    }
    func testComposedCloseShutdownDuringAttachNoShowAndCloseRecovery() {
        for shutdown in [false, true] {
            let f = Fixture(); var c: MainWindowController!; c = f.controller()
            f.onAttach = { _ in if shutdown { c.shutdown() } else { c.close() } }
            c.open()
            XCTAssertEqual(f.events, ["factory:0", "configure", "create", "attach:0", "hide", "detach:0"])
            XCTAssertFalse(f.events.contains("show"))
            let root = f.root; f.onAttach = nil; c.open()
            XCTAssertTrue(root != nil && root === f.root)
            XCTAssertEqual(f.events.filter { $0 == "create" }.count, 1)
            XCTAssertEqual(f.events.filter { $0 == "show" }.count, shutdown ? 0 : 1)
        }
    }
    func testActualStatusStopFreshIDHiddenCompletionAndPermanentShutdown() {
        let f = Fixture(); let c = f.controller(); c.open()
        let stop = buttons(f.root).first { $0.title == "Stop" }
        XCTAssertNotNil(stop); XCTAssertEqual(stop?.isEnabled, false)
        f.snapshot = .init(taskID: "old", statusText: "Working", canStop: true); c.refreshTask()
        XCTAssertEqual(stop?.isEnabled, true)
        let texts = f.root.map { descendants($0).compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        XCTAssertTrue(texts.contains("Working"))
        f.snapshot = .init(taskID: "fresh", statusText: "Working", canStop: true); click(stop)
        XCTAssertEqual(f.stops, ["fresh"])
        f.snapshot = .init(taskID: nil, statusText: "Complete", canStop: false); c.close(); c.refreshTask(); c.open()
        let completed = f.root.map { descendants($0).compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        XCTAssertTrue(completed.contains("Complete")); XCTAssertEqual(stop?.isEnabled, false)
        click(stop); XCTAssertEqual(f.stops, ["fresh"])
        c.shutdown(); c.shutdown(); let before = f.events; c.open(); c.select(.disk); click(stop)
        XCTAssertEqual(f.events, before); XCTAssertEqual(f.stops, ["fresh"])
        XCTAssertTrue(buttons(f.root).allSatisfy { !$0.isEnabled })
    }
    func testImmediateFirstDeliveryAndPendingDifferentSelection() {
        for pending in [false, true] {
            let f = Fixture(); var shell: WindowNavigationShell!; var mutations = 0
            var observedInsideAttach: [Int] = []
            shell = WindowNavigationShell(makeContent: f.content, deliverOnMain: { $0() })
            f.onAttach = { page in
                if page == .overview {
                    if pending { shell.select(.disk) }
                    f.deliveries[page]?.last? { _ in mutations += 1 }
                    observedInsideAttach.append(mutations)
                }
            }
            _ = shell.beginPresentation(); shell.setRendering(true)
            XCTAssertEqual(observedInsideAttach, [pending ? 0 : 1])
            XCTAssertEqual(mutations, pending ? 0 : 1)
            XCTAssertEqual(f.events, pending ? ["factory:0", "attach:0", "detach:0", "factory:4", "attach:4"] : ["factory:0", "attach:0"])
        }
    }
    func testOverviewCachedAcrossPresentationAndShutdownDisablesActions() {
        let f = Fixture(); let shell = f.shell(); let original = f.views[.overview]
        let end = shell.beginPresentation(); shell.setRendering(true)
        shell.setRendering(false); end(); let end2 = shell.beginPresentation(); shell.setRendering(true)
        XCTAssertTrue(original != nil && original === f.views[.overview])
        XCTAssertEqual(f.events, ["factory:0", "attach:0", "detach:0", "attach:0"])
        shell.shutdown(); let before = f.events
        shell.select(.disk); shell.setRendering(true); _ = shell.beginPresentation(); end2()
        XCTAssertEqual(f.events, before)
        let controls = buttons(shell.view)
        XCTAssertEqual(controls.count, 10)
        XCTAssertTrue(controls.allSatisfy { !$0.isEnabled })
    }

    func testOldPresentationEndCannotCancelReopenedAttachment() {
        let f = Fixture(); let shell = f.shell(); var rendered = 0
        let oldEnd = shell.beginPresentation(); shell.setRendering(true)
        shell.setRendering(false); oldEnd()
        let currentEnd = shell.beginPresentation(); shell.setRendering(true)
        XCTAssertEqual(f.events.filter { $0 == "attach:0" }.count, 2)
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 1)
        oldEnd()
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 1)
        f.deliveries[.overview]?.last? { _ in rendered += 1 }; f.flush()
        XCTAssertEqual(rendered, 1)
        currentEnd(); currentEnd()
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 2)
    }


    func testSelectedNativeToggleRestoresIndicatorWithoutLifecycleOrMountChanges() throws {
        let f = Fixture(); let shell = f.shell()
        let end = shell.beginPresentation(); shell.setRendering(true)
        defer { shell.setRendering(false); end() }
        for page in [WindowPage.overview, .battery] {
            shell.select(page)
            let button = try XCTUnwrap(buttons(shell.view).first { $0.tag == page.rawValue && $0.title != "Stop" })
            let selectedView = try XCTUnwrap(f.views[page])
            let host = try XCTUnwrap(selectedView.superview)
            let mounted = host.subviews.map(ObjectIdentifier.init)
            let hierarchy = descendants(shell.view).map(ObjectIdentifier.init)
            let before = f.events
            XCTAssertEqual(button.state, .on)
            // Native .toggle activation changes state before dispatching target/action.
            button.state = .off
            click(button)
            XCTAssertEqual(button.state, .on, "Selected destination must remain indicated: \(page)")
            XCTAssertEqual(shell.selectedPage, page)
            XCTAssertTrue(f.views[page] === selectedView)
            XCTAssertTrue(selectedView.superview === host)
            XCTAssertEqual(host.subviews.map(ObjectIdentifier.init), mounted)
            XCTAssertEqual(descendants(shell.view).map(ObjectIdentifier.init), hierarchy)
            XCTAssertEqual(f.events, before, "Duplicate activation must not create, attach or detach content")
        }
    }

    // MARK: Task strip visibility and key chain

    private func chain(_ shell: WindowNavigationShell) -> [String] {
        let nav = (0..<9).compactMap { ovFind(shell.view, "sidebar.item.\($0)") as? NSButton }
        let stop = buttons(shell.view).first { $0.title == "Stop" }
        return (nav + [stop].compactMap { $0 }).map { button in
            let next = button.nextKeyView as? NSButton
            return "\(button.title)->\(next?.title ?? "nil")"
        }
    }
    private let expectedChain = ["Overview->Menu Bar", "Menu Bar->Battery", "Battery->Reports", "Reports->Disk", "Disk->Apps", "Apps->Extensions",
                                 "Extensions->Alerts", "Alerts->Settings", "Settings->Stop", "Stop->Overview"]

    func testTaskStripHiddenWhenIdleAndHiddenStopIsNotFocusable() throws {
        let f = Fixture(); let shell = f.shell()
        let strip = try XCTUnwrap(ovFind(shell.view, "sidebar.taskstrip"))
        let stop = try XCTUnwrap(buttons(shell.view).first { $0.title == "Stop" })
        XCTAssertFalse(ovShown(strip))
        XCTAssertFalse(ovShown(stop))
        XCTAssertFalse(stop.isEnabled)
        XCTAssertFalse(stop.canBecomeKeyView, "hidden Stop must be skipped by keyboard navigation")
        XCTAssertEqual(chain(shell), expectedChain)
        for idle in [WindowTaskSnapshot(taskID: nil, statusText: "", canStop: false),
                     .init(taskID: nil, statusText: "  \n", canStop: true),
                     .init(taskID: nil, statusText: "No active task", canStop: true)] {
            shell.presentTask(idle)
            XCTAssertFalse(ovShown(strip)); XCTAssertFalse(stop.isEnabled); XCTAssertFalse(stop.canBecomeKeyView)
            XCTAssertEqual(chain(shell), expectedChain)
        }
    }

    func testTaskStripVisibleForStatusOnlyWithDisabledNonFocusableStop() throws {
        let f = Fixture(); let shell = f.shell()
        let strip = try XCTUnwrap(ovFind(shell.view, "sidebar.taskstrip"))
        let stop = try XCTUnwrap(buttons(shell.view).first { $0.title == "Stop" })
        shell.presentTask(.init(taskID: nil, statusText: "Complete", canStop: true))
        XCTAssertTrue(ovShown(strip))
        XCTAssertEqual(ovText(shell.view, "sidebar.taskstrip.status"), "Complete")
        XCTAssertFalse(stop.isEnabled, "status-only has no task to stop")
        XCTAssertFalse(stop.canBecomeKeyView)
        XCTAssertEqual(chain(shell), expectedChain)
        shell.presentTask(.init(taskID: nil, statusText: "", canStop: false))
        XCTAssertFalse(ovShown(strip))
        XCTAssertEqual(chain(shell), expectedChain)
    }

    func testTaskStripVisibleForActiveTaskWithEnabledStopAndStopCallbackOnlyWhenEnabled() throws {
        let f = Fixture(); let shell = f.shell(); var stops = 0
        shell.onStop = { stops += 1 }
        let strip = try XCTUnwrap(ovFind(shell.view, "sidebar.taskstrip"))
        let stop = try XCTUnwrap(buttons(shell.view).first { $0.title == "Stop" })
        shell.presentTask(.init(taskID: "t1", statusText: "Working", canStop: true))
        XCTAssertTrue(ovShown(strip)); XCTAssertTrue(ovShown(stop)); XCTAssertTrue(stop.isEnabled)
        XCTAssertEqual(ovText(shell.view, "sidebar.taskstrip.status"), "Working")
        XCTAssertEqual(chain(shell), expectedChain)
        click(stop); XCTAssertEqual(stops, 1)
        shell.presentTask(.init(taskID: "t1", statusText: "Working", canStop: false))
        XCTAssertTrue(ovShown(strip)); XCTAssertFalse(stop.isEnabled)
        click(stop); XCTAssertEqual(stops, 1)
        shell.presentTask(.init(taskID: nil, statusText: "No active task", canStop: false))
        XCTAssertFalse(ovShown(strip)); XCTAssertFalse(stop.canBecomeKeyView)
        XCTAssertEqual(chain(shell), expectedChain)
    }

    func testShellCloseReopenInsideAttachDrainsOneCurrentAttachment() {
        let f = Fixture(); let shell = f.shell(); var ends: [() -> Void] = []
        var once = false; var rendered: [String] = []
        f.onAttach = { _ in
            if !once {
                once = true
                shell.setRendering(false); ends.last?()
                ends.append(shell.beginPresentation()); shell.setRendering(true)
            }
        }
        ends.append(shell.beginPresentation()); shell.setRendering(true)
        XCTAssertTrue(shell.canShow)
        XCTAssertEqual(f.deliveries[.overview]?.count, 2)
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 1)
        f.deliveries[.overview]?.first? { _ in rendered.append("old") }
        if f.deliveries[.overview]?.count == 2 {
            f.deliveries[.overview]?[1]({ _ in rendered.append("current") })
        }
        f.flush(); XCTAssertEqual(rendered, ["current"])
        shell.setRendering(false); ends.last?()
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 2)
    }

    func testComposedCloseReopenInsideAttachDrainsOneCurrentAttachment() {
        let f = Fixture(); let controller = f.controller(); var once = false
        var rendered: [String] = []
        f.onAttach = { _ in
            if !once { once = true; controller.close(); controller.open() }
        }
        controller.open()
        XCTAssertEqual(f.deliveries[.overview]?.count, 2)
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 1)
        XCTAssertEqual(f.events.filter { $0 == "show" }.count, 2)
        f.deliveries[.overview]?.first? { _ in rendered.append("old") }
        if f.deliveries[.overview]?.count == 2 {
            f.deliveries[.overview]?[1]({ _ in rendered.append("current") })
        }
        f.flush(); XCTAssertEqual(rendered, ["current"])
        controller.close()
        XCTAssertEqual(f.events.filter { $0 == "detach:0" }.count, 2)
    }

}

import XCTest
import AppKit
import BatteryBarCore
@testable import BatteryBar

/// Issue #225: the Smart Power card and view, with SmartPowerTests' fakes.
/// Nothing keeps the owner's Mac awake.
final class SmartPowerViewTests: XCTestCase {
    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func shown(_ view: NSView?) -> [NSView] { all(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
    private func find(_ root: NSView?, _ id: String) -> NSView? { shown(root).first { $0.accessibilityIdentifier() == id } }
    private func text(_ root: NSView?, _ id: String) -> String? { (find(root, id) as? NSTextField)?.stringValue }
    private func texts(_ view: NSView?) -> [String] { shown(view).compactMap { ($0 as? NSTextField)?.stringValue } }
    private func press(_ view: NSView?, file: StaticString = #filePath, line: UInt = #line) {
        guard let control = view as? NSControl, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("No control", file: file, line: line)
        }
        _ = target.perform(action, with: control)
    }

    private final class Page {
        let power = SmartPowerTests.Fixture()
        var ticks: [() -> Void] = []
        var backs = 0
        lazy var view = SmartPowerView(power: { [unowned self] in power.controller }, back: { [unowned self] in backs += 1 },
                                       formatTime: { _ in "10:41" }, now: { [unowned self] in power.date },
                                       startTicker: { [unowned self] _, tick in ticks.append(tick); return {} })
        init() { view.start() }
    }

    // MARK: - Criterion 1: the gallery

    private final class Window {
        var root: NSView?
        let power = SmartPowerTests.Fixture()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        var window: MainWindowController!
        init() {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                contactSupport: {}, suggest: {})
            window.bindSmartPower(power.controller)
            window.open()
            window.select(.extensions)
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
    }

    func testTheCardOpensSmartPowerAndTheBackLinkReturns() throws {
        let w = Window(); defer { w.cleanup() }
        let card = find(w.root, "extensions.card.smartPower")
        for line in ["Smart Power", "Keep your Mac awake when you need it."] {
            XCTAssertTrue(texts(card).contains(line), "\(line) in \(texts(card))")
        }
        XCTAssertNil(find(w.root, "extensions.smartPower.soon"), "No longer coming soon")
        let open = try XCTUnwrap(find(card, "extensions.smartPower.open") as? NSButton)
        XCTAssertEqual(open.title, "Open")
        XCTAssertTrue(open.isEnabled)
        press(open)
        XCTAssertNotNil(find(w.root, "smartPower.root"))
        XCTAssertNil(find(w.root, "extensions.gallery"), "The gallery steps aside")
        let back = try XCTUnwrap(find(w.root, "smartPower.back") as? NSButton)
        XCTAssertEqual(back.title, "Extensions")
        press(back)
        XCTAssertNil(find(w.root, "smartPower.root"))
        XCTAssertNotNil(find(w.root, "extensions.gallery"))
        press(find(w.root, "extensions.smartPower.open"))
        press(find(w.root, "smartPower.keep.3600"))
        XCTAssertTrue(w.power.blocker.holding, "The window's Smart Power is the app's")
    }

    func testTheViewJoinsTheTabLoop() throws {
        let w = Window(); defer { w.cleanup() }
        press(find(w.root, "extensions.smartPower.open"))
        var reached: [String] = []
        var current: NSView? = find(w.root, "smartPower.back")
        for _ in 0..<20 {
            guard let view = current else { break }
            reached.append(view.accessibilityIdentifier())
            current = view.nextKeyView
            if current === find(w.root, "smartPower.back") { break }
        }
        for id in ["smartPower.keep.3600", "smartPower.keep.forever", "smartPower.display", "smartPower.downloads",
                   "smartPower.charger", "smartPower.stopBelow"] {
            XCTAssertTrue(reached.contains(id), "Tab reaches \(id): \(reached)")
        }
    }

    // MARK: - Criterion 2: by hand

    func testTheViewOffersItsChoices() throws {
        let p = Page()
        let root = p.view
        XCTAssertEqual(text(root, "smartPower.title"), "Smart Power")
        XCTAssertEqual(text(root, "smartPower.subtitle"), "Keep your Mac awake when you need it")
        XCTAssertEqual(text(root, "smartPower.status.title"), "Your Mac sleeps normally")
        XCTAssertEqual(text(root, "smartPower.status.detail"), "Choose how long to keep it awake.")
        XCTAssertNil(find(root, "smartPower.stop"), "Nothing to stop")
        let titles = ["3600": "1 hour", "7200": "2 hours", "14400": "4 hours", "forever": "Until I stop it"]
        for (id, title) in titles { XCTAssertEqual((find(root, "smartPower.keep.\(id)") as? NSButton)?.title, title) }
        XCTAssertEqual(text(root, "smartPower.display.label"), "Keep the display on")
        XCTAssertEqual(text(root, "smartPower.downloads.label"), "While a download is running")
        XCTAssertEqual(text(root, "smartPower.charger.label"), "Only on the charger")
        XCTAssertEqual(text(root, "smartPower.stopBelow.label"), "Stop below")
        let limit = try XCTUnwrap(find(root, "smartPower.stopBelow") as? NSPopUpButton)
        XCTAssertEqual(limit.itemTitles, ["10%", "20%", "30%", "Never"])
        XCTAssertEqual(limit.titleOfSelectedItem, "20%")
        XCTAssertEqual(text(root, "smartPower.lidNote"),
                       "Closing the lid still puts your Mac to sleep, unless an external display is connected.")
    }

    func testTwoHoursShowsTheEndAndTheTimeLeft() throws {
        let p = Page()
        press(find(p.view, "smartPower.keep.7200"))
        XCTAssertTrue(p.power.blocker.holding)
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Keeping your Mac awake until 10:41")
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "2 h left. The display can sleep.")
        p.power.seconds = 500
        p.ticks.forEach { $0() }
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "1 h 52 min left. The display can sleep.", "The page keeps the time left current")
        p.power.seconds = 7_170
        p.ticks.forEach { $0() }
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "1 min left. The display can sleep.")
        let stop = try XCTUnwrap(find(p.view, "smartPower.stop") as? NSButton)
        XCTAssertEqual(stop.title, "Stop")
        press(stop)
        XCTAssertFalse(p.power.blocker.holding)
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Your Mac sleeps normally")
        XCTAssertNil(find(p.view, "smartPower.stop"))
    }

    func testUntilStoppedAndTheDisplay() throws {
        let p = Page()
        let display = try XCTUnwrap(find(p.view, "smartPower.display") as? NSSwitch)
        display.state = .on
        press(display)
        XCTAssertTrue(p.power.controller.settings.keepDisplayOn)
        press(find(p.view, "smartPower.keep.forever"))
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Keeping your Mac awake until you stop it")
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "The display stays on.")
        XCTAssertEqual(p.power.blocker.display, true)
    }

    // MARK: - Criterion 3: automatic

    func testTheAutomaticRulesAreSavedFromTheView() throws {
        let p = Page()
        let downloads = try XCTUnwrap(find(p.view, "smartPower.downloads") as? NSSwitch)
        downloads.state = .on
        press(downloads)
        XCTAssertTrue(p.power.controller.settings.whileDownloading)
        p.power.running = true
        p.power.controller.downloadsChanged()
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Keeping your Mac awake while downloads run")
        XCTAssertNil(find(p.view, "smartPower.stop"), "The rule is turned off, not stopped")

        let charger = try XCTUnwrap(find(p.view, "smartPower.charger") as? NSSwitch)
        charger.state = .on
        press(charger)
        XCTAssertTrue(p.power.controller.settings.onlyOnCharger)
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Waiting for the charger")
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "Smart Power keeps your Mac awake only on the charger.")

        let limit = try XCTUnwrap(find(p.view, "smartPower.stopBelow") as? NSPopUpButton)
        limit.selectItem(withTitle: "Never")
        press(limit)
        XCTAssertEqual(p.power.controller.settings.stopBelow, 0)
        limit.selectItem(withTitle: "30%")
        press(limit)
        XCTAssertEqual(p.power.controller.settings.stopBelow, 30)
    }

    func testStopStaysWhileASessionWaits() throws {
        let p = Page()
        let charger = try XCTUnwrap(find(p.view, "smartPower.charger") as? NSSwitch)
        charger.state = .on
        press(charger)
        press(find(p.view, "smartPower.keep.forever"))
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Waiting for the charger")
        press(find(p.view, "smartPower.stop"))
        XCTAssertFalse(p.power.controller.hasSession)
        XCTAssertNil(find(p.view, "smartPower.stop"))
        p.power.power.later = true
        p.power.controller.keepAwake(for: nil)
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Checking the power source")
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "Smart Power starts in a moment.")
    }

    func testTheOtherStatesAreExplained() {
        let p = Page()
        p.power.controller.keepAwake(for: nil)
        p.power.power.send(PowerState(percent: 12, onCharger: false))
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Stopped to save the battery")
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "The battery fell below 20%.")

        p.power.blocker.refuse = true
        p.power.power.send(PowerState(percent: 80, onCharger: true))
        press(find(p.view, "smartPower.keep.3600"))
        XCTAssertEqual(text(p.view, "smartPower.status.detail"), "macOS didn't allow keeping your Mac awake. Try again.")
    }

    func testAHiddenViewStopsFollowing() {
        let p = Page()
        p.view.stop()
        p.power.controller.keepAwake(for: nil)
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Your Mac sleeps normally", "Not followed while hidden")
        p.view.start()
        XCTAssertEqual(text(p.view, "smartPower.status.title"), "Keeping your Mac awake until you stop it")
    }
}

import XCTest
import AppKit
import BatteryBarCore
@testable import BatteryBar

/// 1.1.1 T1b: the Full Disk Access sheet, once at first run, and the Settings row.
/// Every effect is injected: nothing probes the owner's access, opens System
/// Settings, relaunches Haris or writes the owner's defaults.
final class FullDiskAccessTests: XCTestCase {
    final class Recorder {
        var granted = false
        var opened = 0
        var relaunched = 0
        private var nextID = 0
        private(set) var tickers: [(id: Int, seconds: Double, work: () -> Void)] = []
        private(set) var timers: [(id: Int, seconds: Double, work: () -> Void)] = []
        var stoppedTickers = 0
        var cancelledTimers = 0
        var environment: FullDiskAccessEnvironment {
            FullDiskAccessEnvironment(granted: { [unowned self] in granted }, openSettings: { [unowned self] in opened += 1 },
                relaunch: { [unowned self] in relaunched += 1 },
                every: { [unowned self] seconds, work in
                    nextID += 1; let id = nextID
                    tickers.append((id, seconds, work))
                    return { [weak self] in
                        guard let self, self.tickers.contains(where: { $0.id == id }) else { return }
                        self.tickers.removeAll { $0.id == id }; self.stoppedTickers += 1
                    }
                },
                after: { [unowned self] seconds, work in
                    nextID += 1; let id = nextID
                    timers.append((id, seconds, work))
                    return { [weak self] in
                        guard let self, self.timers.contains(where: { $0.id == id }) else { return }
                        self.timers.removeAll { $0.id == id }; self.cancelledTimers += 1
                    }
                })
        }
        func tick() { tickers.map(\.work).forEach { $0() } }
        func fireTimers() { let due = timers; timers = []; due.forEach { $0.work() } }
    }

    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }
    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func find<T: NSView>(_ sheet: NSWindow?, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        let found = all(sheet?.contentView).first { $0.accessibilityIdentifier() == id } as? T
        if found == nil { XCTFail("No \(id)", file: file, line: line) }
        return found
    }
    private func text(_ sheet: NSWindow?, _ id: String) -> String? { find(sheet, id, as: NSTextField.self)?.stringValue }
    private func press(_ button: NSButton?) {
        guard let button, let action = button.action else { return XCTFail("Button has no action") }
        NSApp.sendAction(action, to: button.target, from: button)
    }
    private func shown(_ view: NSView?) -> Bool { view.map { !$0.isHiddenOrHasHiddenAncestor } ?? false }

    // MARK: - The sheet

    func testTheSheetShowsTheApprovedTextAndButtons() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        XCTAssertTrue(prompt.present(over: parent))
        let sheet = prompt.sheet
        XCTAssertNotNil(sheet)
        XCTAssertTrue(sheet?.sheetParent === parent, "A sheet over the Haris window")
        XCTAssertEqual(text(sheet, "access.title"), "Let Haris measure all your folders")
        XCTAssertEqual(text(sheet, "access.body"), "macOS protects Documents, Desktop, Downloads and iCloud Drive. Give Haris Full Disk Access once, and it can measure them without asking again. Haris only reads sizes. It never opens, uploads or changes your files.")
        XCTAssertEqual(text(sheet, "access.step.1"), "1   Click Open System Settings")
        XCTAssertEqual(text(sheet, "access.step.2"), "2   Turn on Haris in Full Disk Access")
        XCTAssertEqual(text(sheet, "access.step.3"), "3   Come back here. Haris notices by itself")
        XCTAssertEqual(text(sheet, "access.status"), "Waiting for access…")
        XCTAssertFalse(shown(find(sheet, "access.reopen", as: NSButton.self)), "Only after System Settings was opened")
        let notNow = find(sheet, "access.notNow", as: NSButton.self), open = find(sheet, "access.open", as: NSButton.self)
        XCTAssertEqual(notNow?.title, "Not now")
        XCTAssertEqual(notNow?.keyEquivalent, "\u{1b}", "Escape means Not now")
        XCTAssertEqual(open?.title, "Open System Settings")
        XCTAssertTrue(sheet?.defaultButtonCell === open?.cell, "Return means Open System Settings")
        XCTAssertEqual(r.tickers.map(\.seconds), [2], "It checks for the grant by itself while open")
        prompt.close()
    }

    func testOpenSystemSettingsThenReopenHaris() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        prompt.present(over: parent)
        press(find(prompt.sheet, "access.open", as: NSButton.self))
        XCTAssertEqual(r.opened, 1, "Privacy & Security › Full Disk Access")
        let reopen = find(prompt.sheet, "access.reopen", as: NSButton.self)
        XCTAssertTrue(shown(reopen))
        XCTAssertEqual(reopen?.title, "Already turned it on? Reopen Haris")
        press(reopen)
        XCTAssertEqual(r.relaunched, 1)
        prompt.close()
    }

    func testItNoticesTheGrantByItselfAndClosesShortlyAfter() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        var closed: [Bool] = []
        prompt.onClose = { closed.append($0) }
        prompt.present(over: parent)
        let sheet = prompt.sheet
        r.tick()
        XCTAssertEqual(text(sheet, "access.status"), "Waiting for access…")
        r.granted = true
        r.tick()
        XCTAssertEqual(text(sheet, "access.status"), "Full Disk Access is on.")
        XCTAssertEqual(find(sheet, "access.open", as: NSButton.self)?.title, "Done")
        XCTAssertEqual(r.stoppedTickers, 1, "No more checks once it's on")
        XCTAssertEqual(r.timers.map(\.seconds), [1.5])
        XCTAssertTrue(closed.isEmpty, "The confirmation shows first")
        r.fireTimers()
        XCTAssertEqual(closed, [true])
        XCTAssertNil(prompt.sheet)
        XCTAssertNil(sheet?.sheetParent, "Gone from the window")
    }

    func testDoneClosesAtOnce() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        var closed: [Bool] = []
        prompt.onClose = { closed.append($0) }
        prompt.present(over: parent)
        r.granted = true
        r.tick()
        press(find(prompt.sheet, "access.open", as: NSButton.self))
        XCTAssertEqual(closed, [true])
        XCTAssertEqual(r.opened, 0, "Done doesn't open System Settings")
        XCTAssertEqual(r.cancelledTimers, 1, "The pending close is let go")
    }

    func testNotNowClosesAndStopsChecking() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        var closed: [Bool] = []
        prompt.onClose = { closed.append($0) }
        prompt.present(over: parent)
        let sheet = prompt.sheet
        press(find(sheet, "access.notNow", as: NSButton.self))
        XCTAssertEqual(closed, [false])
        XCTAssertEqual(r.stoppedTickers, 1)
        XCTAssertNil(prompt.sheet)
        XCTAssertNil(sheet?.sheetParent)
        prompt.close()
        XCTAssertEqual(closed, [false], "Told once")
    }

    func testOnlyOneSheetAtATime() {
        let r = Recorder(), parent = window()
        let first = FullDiskAccessPrompt(environment: r.environment)
        XCTAssertTrue(first.present(over: parent))
        XCTAssertFalse(first.present(over: parent), "Already showing")
        let second = FullDiskAccessPrompt(environment: r.environment)
        XCTAssertFalse(second.present(over: parent), "Never over another sheet")
        XCTAssertEqual(r.tickers.count, 1)
        first.close()
    }

    func testReopenIsAskedOnce() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        prompt.present(over: parent)
        press(find(prompt.sheet, "access.open", as: NSButton.self))
        let reopen = find(prompt.sheet, "access.reopen", as: NSButton.self)
        press(reopen); press(reopen)
        XCTAssertEqual(r.relaunched, 1, "A second press doesn't start a second wait")
        prompt.close()
    }

    func testTheSheetNeverHoldsUpQuitting() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        prompt.present(over: parent)
        XCTAssertEqual(prompt.sheet?.preventsApplicationTerminationWhenModal, false)
        prompt.close()
    }

    /// Runs the real script against this test's own process, which stays
    /// running: it must give up and open nothing.
    func testTheRelaunchGivesUpWhenHarisKeepsRunning() throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", FullDiskAccessEnvironment.relaunchScript, "/nonexistent/Haris-test.app",
                          String(ProcessInfo.processInfo.processIdentifier), "2"]
        try task.run()
        let deadline = Date().addingTimeInterval(5)
        while task.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if task.isRunning { task.terminate(); task.waitUntilExit(); return XCTFail("Still waiting: a quit refused now would reopen Haris much later") }
        XCTAssertEqual(task.terminationStatus, 3, "Gave up without opening anything")
        XCTAssertEqual(FullDiskAccessEnvironment.relaunchTries, 50, "About 10 s for Haris to quit")
    }

    func testASheetEndedByAppKitStopsItsChecks() {
        let r = Recorder(), parent = window()
        let prompt = FullDiskAccessPrompt(environment: r.environment)
        var closed: [Bool] = []
        prompt.onClose = { closed.append($0) }
        prompt.present(over: parent)
        guard let sheet = prompt.sheet else { return XCTFail("No sheet") }
        parent.endSheet(sheet)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(closed, [false])
        XCTAssertEqual(r.stoppedTickers, 1)
        XCTAssertNil(prompt.sheet)
    }

    func testLettingThePromptGoStopsItsChecks() {
        let r = Recorder(), parent = window()
        autoreleasepool {
            let prompt = FullDiskAccessPrompt(environment: r.environment)
            prompt.present(over: parent)
            r.granted = true
            r.tick()
        }
        XCTAssertEqual(r.stoppedTickers, 1)
        XCTAssertEqual(r.cancelledTimers, 1, "No close left waiting")
    }

    func testTheSettingsLinkIsFullDiskAccess() {
        XCTAssertEqual(FullDiskAccessEnvironment.settingsURL.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
    }

    // MARK: - Once at first run

    final class Flag: FullDiskAccessIntroPersistence {
        var shown = false
        var saves = 0
        func load() -> Bool { shown }
        func save(_ shown: Bool) { self.shown = shown; saves += 1 }
    }
    final class Intro {
        let flag = Flag()
        var granted = false
        var canPresent = true
        var terminating = false
        var presentWorks = true
        var presented = 0
        var scheduled: [() -> Void] = []
        func make() -> FullDiskAccessIntro {
            FullDiskAccessIntro(persistence: flag, granted: { [unowned self] in granted },
                present: { [unowned self] in presented += 1; return presentWorks },
                schedule: { [unowned self] in scheduled.append($0) },
                canPresent: { [unowned self] in canPresent }, terminating: { [unowned self] in terminating })
        }
        func drain() { let due = scheduled; scheduled = []; due.forEach { $0() } }
    }

    func testItIsShownOnceWhenTheUserOpensHarisWithoutAccess() {
        let i = Intro(), intro = i.make()
        intro.launched(.manual)
        XCTAssertEqual(i.presented, 0, "Always deferred, never inside the launch")
        i.drain()
        XCTAssertEqual(i.presented, 1)
        XCTAssertTrue(i.flag.shown, "Remembered")
        intro.userOpened(); i.drain()
        XCTAssertEqual(i.presented, 1, "Not again in this launch")
        let next = i.make()
        next.launched(.manual); i.drain()
        XCTAssertEqual(i.presented, 1, "Nor after a relaunch or an update")
    }

    func testALoginLaunchWaitsUntilTheWindowIsOpened() {
        let i = Intro(), intro = i.make()
        intro.launched(.loginItem); i.drain()
        intro.launched(.unknown); i.drain()
        XCTAssertEqual(i.presented, 0)
        intro.userOpened(); intro.userOpened(); i.drain()
        XCTAssertEqual(i.presented, 1, "Repeated opens share one")
    }

    func testWithAccessItIsNeverShownAndThatIsRemembered() {
        let i = Intro(), intro = i.make()
        i.granted = true
        intro.launched(.manual); i.drain()
        XCTAssertEqual(i.presented, 0)
        XCTAssertTrue(i.flag.shown, "Taking access away later doesn't bring it back")
    }

    func testAnotherModalOrQuittingWaitsForTheNextOpen() {
        let i = Intro(), intro = i.make()
        i.canPresent = false
        intro.launched(.manual); i.drain()
        XCTAssertEqual(i.presented, 0)
        XCTAssertFalse(i.flag.shown)
        i.canPresent = true
        i.terminating = true
        intro.userOpened(); i.drain()
        XCTAssertEqual(i.presented, 0)
        i.terminating = false
        intro.userOpened(); i.drain()
        XCTAssertEqual(i.presented, 1)
    }

    func testASheetThatCouldNotShowIsTriedAgain() {
        let i = Intro(), intro = i.make()
        i.presentWorks = false
        intro.launched(.manual); i.drain()
        XCTAssertEqual(i.presented, 1)
        XCTAssertFalse(i.flag.shown, "Not shown, so not remembered")
        i.presentWorks = true
        intro.userOpened(); i.drain()
        XCTAssertEqual(i.presented, 2)
        XCTAssertTrue(i.flag.shown)
    }

    func testTheFlagHasItsOwnDefaultsKey() {
        XCTAssertEqual(FullDiskAccessIntroDefaults.key, "fullDiskAccess.introShown.v1")
    }

    // MARK: - The window and Settings

    func testTheWindowShowsTheSheetOverItself() {
        let r = Recorder(), native = window()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let main = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { native.contentView = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
            fullDiskAccess: r.environment)
        defer { main.shutdown() }
        XCTAssertFalse(main.presentFullDiskAccess(), "No window yet")
        main.open()
        XCTAssertTrue(main.presentFullDiskAccess())
        XCTAssertEqual(r.tickers.count, 1, "The sheet follows the window's own access effects")
        let sheet = native.attachedSheet ?? NSApp.windows.first { $0.sheetParent === native }
        XCTAssertEqual(text(sheet, "access.title"), FullDiskAccessSheet.title)
        XCTAssertFalse(main.presentFullDiskAccess(), "One at a time")
        press(find(sheet, "access.notNow", as: NSButton.self))
        XCTAssertNil(sheet?.sheetParent)
    }

    func testClosingTheWindowClosesTheSheet() {
        let r = Recorder(), native = window()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let main = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { native.contentView = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
            fullDiskAccess: r.environment)
        defer { main.shutdown() }
        main.open()
        XCTAssertTrue(main.presentFullDiskAccess())
        main.close()
        XCTAssertEqual(r.stoppedTickers, 1, "No checks behind a closed window")
        XCTAssertNil(NSApp.windows.first { $0.sheetParent === native })
        main.open()
        XCTAssertTrue(main.presentFullDiskAccess(), "Shown again the next time it's asked")
    }

    func testOpeningSettingsFromTheMenuAlsoCountsAsOpeningHaris() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [])
        let i = Intro()
        app.accessIntro = i.make()
        app.accessIntro?.launched(.loginItem); i.drain()
        XCTAssertEqual(i.presented, 0)
        app.openSettings(); i.drain()
        XCTAssertEqual(i.presented, 1, "Settings… opens the window too")
    }

    func testTheSettingsRowShowsAccessAndOpensSystemSettings() {
        var granted = false, opened = 0
        let page = SettingsPageController(commands: { nil }, login: { nil },
                                          fullDiskAccess: { granted }, openAccessSettings: { opened += 1 })
        page.attach()
        let views = all(page.view)
        func view<T: NSView>(_ id: String, as: T.Type = T.self) -> T? {
            let found = views.first { $0.accessibilityIdentifier() == id } as? T
            if found == nil { XCTFail("No \(id)") }
            return found
        }
        XCTAssertEqual(view("settings.disk.access.title", as: NSTextField.self)?.stringValue, "Full Disk Access")
        XCTAssertEqual(view("settings.disk.access.detail", as: NSTextField.self)?.stringValue, "Lets Disk measure protected folders.")
        let status = view("settings.disk.access.status", as: NSTextField.self)
        XCTAssertEqual(status?.stringValue, "Off")
        let open = view("settings.disk.access.open", as: NSButton.self)
        XCTAssertEqual(open?.title, "Open settings")
        press(open)
        XCTAssertEqual(opened, 1)
        granted = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(status?.stringValue, "On", "Read again when Haris becomes active")
        page.detach()
        granted = false
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(status?.stringValue, "On", "Not followed once the page is gone")
        page.attach()
        XCTAssertEqual(status?.stringValue, "Off", "Read again when the page attaches")
        page.detach()
    }
}

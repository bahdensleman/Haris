import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// B6 (Issue #456): what keeps the Mac awake, a free card on the Smart Power page.
/// Synthetic assertions and processes only; never the Mac's real power state.
final class AwakeKeepersTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
    private static let ownPID: Int32 = 1000

    /// Processes as macOS would describe them, by pid.
    private static let processes: [Int32: AwakeProcess] = [
        416: AwakeProcess(name: "powerd"),
        477: AwakeProcess(name: "runningboardd"),
        597: AwakeProcess(name: "coreaudiod"),
        44769: AwakeProcess(name: "rcd"),
        75366: AwakeProcess(name: "com.apple.WebKit.GPU", service: true),
        1400: AwakeProcess(name: "afplay"),
        75358: AwakeProcess(name: "Safari", app: "/Applications/Safari.app"),
        59689: AwakeProcess(name: "Claude", app: "/Applications/Claude.app"),
        956: AwakeProcess(name: "Music", app: "/System/Applications/Music.app"),
        800: AwakeProcess(name: "zoom.us", app: "/Applications/zoom.us.app"),
        900: AwakeProcess(name: "caffeinate"),
        1000: AwakeProcess(name: "Haris", app: "/Applications/Haris.app"),
        1200: AwakeProcess(name: "Old Tool", app: "/Applications/Old Tool.app")]

    /// A morning on a Mac: the cases `pmset -g assertions` shows.
    private static let assertions: [AwakeAssertion] = [
        AwakeAssertion(pid: 416, type: "PreventUserIdleSystemSleep", level: 255, name: "Powerd - Prevent sleep while display is on", started: ago(220)),
        AwakeAssertion(pid: 416, type: "InternalPreventDisplaySleep", level: 255, name: "com.apple.powermanagement.delayDisplayOff"),
        AwakeAssertion(pid: 477, type: "PreventUserIdleSystemSleep", level: 255,
                       name: "xpcservice<com.apple.WebKit.GPU([app<application.com.apple.Safari>:75358])>:WebKit Media Playback",
                       started: ago(17), onBehalfOf: 75366),
        AwakeAssertion(pid: 477, type: "PreventUserIdleSystemSleep", level: 255,
                       name: "app<application.com.apple.Safari.55820.56486(501)>477-75358-549716:WebKit Media Playback",
                       started: ago(17), onBehalfOf: 75358),
        AwakeAssertion(pid: 75358, type: "PreventUserIdleSystemSleep", level: 255, name: "com.apple.WebCore: HTMLMediaElement playback",
                       started: ago(3)),
        AwakeAssertion(pid: 59689, type: "NoIdleSleepAssertion", level: 255, name: "Electron", started: ago(108)),
        AwakeAssertion(pid: 44769, type: "UserIsActive", level: 255, name: "com.apple.rcdevent", started: ago(20)),
        AwakeAssertion(pid: 597, type: "PreventUserIdleSystemSleep", level: 255,
                       name: "com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep", started: ago(60), onBehalfOf: 956),
        AwakeAssertion(pid: 597, type: "PreventUserIdleSystemSleep", level: 255,
                       name: "com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep", started: ago(12), onBehalfOf: 1400),
        AwakeAssertion(pid: 800, type: "PreventUserIdleDisplaySleep", level: 255, name: "In a meeting", started: ago(25)),
        AwakeAssertion(pid: 900, type: "PreventSystemSleep", level: 255, name: "caffeinate command-line tool", started: ago(0.5)),
        AwakeAssertion(pid: 1200, type: "PreventUserIdleSystemSleep", level: 0, name: "Exporting", started: ago(5)),
        AwakeAssertion(pid: ownPID, type: "PreventUserIdleDisplaySleep", level: 255, name: "Haris Smart Power is keeping your Mac awake",
                       started: ago(40)),
        AwakeAssertion(pid: 1300, type: "NoDisplaySleepAssertion", level: 255, name: "com.example.backup", processName: "backupd",
                       started: ago(225))]

    private static func rows(_ assertions: [AwakeAssertion] = assertions) -> [AwakeRow] {
        AwakeKeepers.rows(assertions, process: { processes[$0] }, ownPID: ownPID, now: now)
    }

    // MARK: - Criteria 2 and 3: who is counted, and how each row reads

    func testEachAppKeepingTheMacAwakeIsOneRow() {
        XCTAssertEqual(Self.rows(), [
            AwakeRow(id: "process:backupd", name: "backupd", detail: "for 3 h 45 min", keepsScreenOn: true),
            AwakeRow(id: "/Applications/Haris.app", name: "Haris", detail: "Smart Power · for 40 min", keepsScreenOn: true),
            AwakeRow(id: "/Applications/zoom.us.app", name: "zoom.us", detail: "In a meeting · for 25 min", keepsScreenOn: true),
            AwakeRow(id: "process:afplay", name: "afplay", detail: "Playing audio · for 12 min", keepsScreenOn: false),
            AwakeRow(id: "process:caffeinate", name: "caffeinate", detail: "caffeinate command-line tool · just now", keepsScreenOn: false),
            AwakeRow(id: "/Applications/Claude.app", name: "Claude", detail: "for 1 h 48 min", keepsScreenOn: false),
            AwakeRow(id: "/System/Applications/Music.app", name: "Music", detail: "Playing audio · for 1 h", keepsScreenOn: false),
            AwakeRow(id: "/Applications/Safari.app", name: "Safari", detail: "Playing media · for 17 min", keepsScreenOn: false)],
            """
            Screen-on first, then by name. powerd's own hold, other kinds (UserIsActive, internal) and released (level 0) \
            ones are left out; one made on behalf of a process counts for it (a command-line tool playing audio too), and one \
            for an app's XPC service is dropped; \
            an app's holds merge, from the earliest; a process unknown by pid keeps the name macOS gave it
            """)
    }

    func testAHelperInsideAnAppCountsForTheApp() {
        let rows = AwakeKeepers.rows([
            AwakeAssertion(pid: 801, type: "PreventUserIdleSystemSleep", level: 255, name: "Rendering a movie", started: Self.ago(2)),
            AwakeAssertion(pid: 802, type: "PreventUserIdleDisplaySleep", level: 255, name: "Presenting slides", started: Self.ago(9)),
            AwakeAssertion(pid: 802, type: "PreventUserIdleSystemSleep", level: 255, name: "Saving a copy", started: Self.ago(1))],
            // A helper is named after its app, as the live lookup does from its path.
            process: { [801: AwakeProcess(name: "Keynote", app: "/Applications/Keynote.app"),
                        802: AwakeProcess(name: "Keynote", app: "/Applications/Keynote.app")][$0] },
            ownPID: Self.ownPID, now: Self.now)
        XCTAssertEqual(rows, [AwakeRow(id: "/Applications/Keynote.app", name: "Keynote", detail: "Presenting slides · for 9 min", keepsScreenOn: true)],
                       "One row, named after the app, with its earliest readable reason; a later sleep hold keeps the screen badge")
    }

    func testReasonsAreShownOnlyWhenTheyReadAsWords() {
        func detail(_ name: String, reason: String? = nil) -> String? {
            AwakeKeepers.rows([AwakeAssertion(pid: 59689, type: "PreventUserIdleSystemSleep", level: 255, name: name, reason: reason)],
                              process: { Self.processes[$0] }, ownPID: Self.ownPID, now: Self.now).first?.detail
        }
        XCTAssertEqual(detail("Downloading updates"), "Downloading updates")
        XCTAssertEqual(detail("com.example.sync.preventsleep"), "No reason given", "An identifier isn't a reason")
        XCTAssertEqual(detail("Electron"), "No reason given", "One word names the tool, not the reason")
        XCTAssertEqual(detail("task<thing>: work"), "No reason given")
        XCTAssertEqual(detail("com.example.sync", reason: "Syncing your files"), "Syncing your files", "The reason macOS was given wins")
        XCTAssertEqual(detail("Sync job running", reason: "Syncing your files"), "Syncing your files", "Even over a readable name")
        XCTAssertEqual(detail("com.example.sync: preventing sleep"), "No reason given", "An identifier with words after it isn't a reason")
        XCTAssertEqual(detail(String(repeating: "word ", count: 20)), "No reason given", "Too long to read")
    }

    func testHowLongReadsInMinutesAndHours() {
        XCTAssertEqual(AwakeKeepers.held(since: Self.ago(0.2), now: Self.now), "just now")
        XCTAssertEqual(AwakeKeepers.held(since: Self.ago(1), now: Self.now), "for 1 min")
        XCTAssertEqual(AwakeKeepers.held(since: Self.ago(59.9), now: Self.now), "for 59 min")
        XCTAssertEqual(AwakeKeepers.held(since: Self.ago(60), now: Self.now), "for 1 h")
        XCTAssertEqual(AwakeKeepers.held(since: Self.ago(125), now: Self.now), "for 2 h 5 min")
        XCTAssertEqual(AwakeKeepers.held(since: Self.now.addingTimeInterval(30), now: Self.now), "just now", "A clock change never reads as negative")
        XCTAssertEqual(AwakeKeepers.held(since: Self.now.addingTimeInterval(7_200), now: Self.now), "just now")
    }

    func testTheOutermostAppBundleOwnsAProcess() {
        XCTAssertEqual(AwakeKeepers.app(of: "/Applications/zoom.us.app/Contents/Frameworks/cpthost.app/Contents/MacOS/cpthost"), "/Applications/zoom.us.app")
        XCTAssertEqual(AwakeKeepers.app(of: "/System/Applications/Music.app/Contents/MacOS/Music"), "/System/Applications/Music.app")
        XCTAssertNil(AwakeKeepers.app(of: "/usr/bin/caffeinate"))
        XCTAssertNil(AwakeKeepers.app(of: "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"))
        XCTAssertEqual(AwakeKeepers.appName("/Applications/Old Tool.app"), "Old Tool")
    }

    // MARK: - Criterion 5: what macOS returns, read as documented plus two optional keys

    func testTheListMacOSReturnsIsReadByProcess() {
        let started = Self.ago(17)
        let parsed = AwakeAssertion.parse([
            NSNumber(value: 477): [["AssertType": "PreventUserIdleSystemSleep", "AssertLevel": NSNumber(value: 255), "AssertName": "Media",
                                    "AssertStartWhen": started, "AssertionOnBehalfOfPID": NSNumber(value: 75358), "Process Name": "runningboardd"]],
            NSNumber(value: 900): [["AssertType": "PreventSystemSleep", "AssertLevel": NSNumber(value: 255), "AssertName": "Tool",
                                    "HumanReadableReason": "Copying files"],
                                   ["AssertName": "No type"]]])
        XCTAssertEqual(parsed.sorted { $0.pid < $1.pid }, [
            AwakeAssertion(pid: 477, type: "PreventUserIdleSystemSleep", level: 255, name: "Media", processName: "runningboardd",
                           started: started, onBehalfOf: 75358),
            AwakeAssertion(pid: 900, type: "PreventSystemSleep", level: 255, name: "Tool", reason: "Copying files")],
            "An entry without a type is skipped; the start and on-behalf keys are used only when present")
    }

    // MARK: - Criterion 4: with nothing

    func testWithNothingTheListIsEmpty() {
        XCTAssertEqual(Self.rows(Array(Self.assertions.prefix(2))), [], "powerd keeping the display's Mac awake is the usual schedule")
    }

    // MARK: - Criterion 1: reading while shown

    private final class Fake {
        var assertions: [AwakeAssertion] = AwakeKeepersTests.assertions
        var failing = false
        var reads = 0
        var deferred: [() -> Void]?
        var tick: (() -> Void)?
        var interval: Double?
        var timerStops = 0
        var timers = 0
        lazy var environment = AwakeEnvironment(
            assertions: { [unowned self] in reads += 1; return failing ? nil : assertions },
            process: { AwakeKeepersTests.processes[$0] }, ownPID: AwakeKeepersTests.ownPID, now: { AwakeKeepersTests.now },
            every: { [weak self] seconds, tick in
                self?.interval = seconds; self?.tick = tick; self?.timers += 1
                return { [weak self] in self?.timerStops += 1; self?.tick = nil }
            },
            inBackground: { [unowned self] work in if deferred != nil { deferred!.append(work) } else { work() } },
            onMain: { $0() })
        lazy var keepers = AwakeKeepers(environment: environment)
        func runNext(file: StaticString = #filePath, line: UInt = #line) {
            guard let work = deferred?.first else { return XCTFail("No background work waits", file: file, line: line) }
            deferred?.removeFirst()
            work()
        }
    }

    func testItReadsWhenShownEveryFewSecondsAndStopsWhenClosed() {
        let f = Fake()
        var changes = 0
        f.keepers.onChange = { changes += 1 }
        XCTAssertNil(f.keepers.rows, "Nothing read before it is shown")
        f.keepers.start()
        XCTAssertEqual(f.reads, 1)
        XCTAssertEqual(f.keepers.rows?.count, 8)
        XCTAssertEqual(f.interval, 5)
        XCTAssertEqual(changes, 1)
        f.tick?()
        XCTAssertEqual(f.reads, 2)
        XCTAssertEqual(changes, 1, "The same list changes nothing")
        f.assertions = []
        f.tick?()
        XCTAssertEqual(f.keepers.rows, [])
        XCTAssertEqual(changes, 2)
        f.keepers.start()
        XCTAssertEqual(f.reads, 4, "Starting twice reads once more, with one timer")
        XCTAssertEqual(f.timers, 1)
        f.keepers.stop()
        XCTAssertEqual(f.timerStops, 1)
        XCTAssertNil(f.tick)
    }

    func testAFailedReadKeepsTheLastList() {
        let f = Fake()
        f.failing = true
        f.keepers.start()
        XCTAssertNil(f.keepers.rows, "Never claimed empty when macOS couldn't list them")
        f.failing = false
        f.tick?()
        XCTAssertEqual(f.keepers.rows?.count, 8)
        f.failing = true
        f.tick?()
        XCTAssertEqual(f.keepers.rows?.count, 8)
    }

    func testTiesKeepOneOrderBetweenReads() {
        let tied = [AwakeAssertion(pid: 59689, type: "PreventUserIdleSystemSleep", level: 255, name: "Zipping your files"),
                    AwakeAssertion(pid: 59689, type: "PreventUserIdleSystemSleep", level: 255, name: "Backing up your files"),
                    AwakeAssertion(pid: 1301, type: "PreventUserIdleSystemSleep", level: 255, name: "x", processName: "tool"),
                    AwakeAssertion(pid: 1302, type: "PreventUserIdleSystemSleep", level: 255, name: "x", processName: "Tool")]
        let rows = AwakeKeepers.rows(tied, process: { Self.processes[$0] }, ownPID: Self.ownPID, now: Self.now)
        XCTAssertEqual(rows, AwakeKeepers.rows(tied.reversed(), process: { Self.processes[$0] }, ownPID: Self.ownPID, now: Self.now))
        XCTAssertEqual(rows.first?.detail, "Backing up your files", "Without start times, the reason is chosen by its words")
        XCTAssertEqual(rows.map(\.id), ["/Applications/Claude.app", "process:Tool", "process:tool"])
    }

    func testAReadFinishingAfterStopIsDroppedAndReadsNeverOverlap() {
        let f = Fake()
        f.deferred = []
        f.keepers.start()
        f.tick?()
        XCTAssertEqual(f.deferred?.count, 1, "A read waits for the one before it")
        f.keepers.stop()
        f.runNext()
        XCTAssertNil(f.keepers.rows, "Closed before the read came back")
        f.keepers.start()
        f.runNext()
        XCTAssertEqual(f.keepers.rows?.count, 8)
    }

    // MARK: - The card on the Smart Power page

    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func shown(_ view: NSView) -> [NSView] { all(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
    private func find(_ view: NSView, _ id: String) -> NSView? { shown(view).first { $0.accessibilityIdentifier() == id } }
    private func text(_ view: NSView, _ id: String) -> String? { (find(view, id) as? NSTextField)?.stringValue }
    private func page(_ f: Fake) -> (ExtensionsView, NSWindow) {
        let view = ExtensionsView(suggest: {}, awake: { f.environment })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.attach()
        view.showSmartPower()
        window.layoutIfNeeded()
        return (view, window)
    }

    func testTheSmartPowerPageShowsTheCard() throws {
        let f = Fake()
        let (view, window) = page(f); defer { view.detach(); window.close() }
        XCTAssertNotNil(find(view, "smartPower.root"))
        XCTAssertEqual(text(view, "smartPower.awake.title"), "Keeping your Mac awake")
        XCTAssertEqual(text(view, "smartPower.awake.subtitle"), "Apps that stop your Mac from sleeping right now.")
        XCTAssertEqual((0..<8).map { text(view, "smartPower.awake.row.\($0).name") },
                       ["backupd", "Haris", "zoom.us", "afplay", "caffeinate", "Claude", "Music", "Safari"])
        XCTAssertEqual(text(view, "smartPower.awake.row.2.detail"), "In a meeting · for 25 min")
        let screen = try XCTUnwrap(find(view, "smartPower.awake.row.2.badge") as? AppsBadge)
        XCTAssertEqual(screen.text, "Keeps the screen on")
        XCTAssertEqual(screen.color, .systemYellow)
        let sleep = try XCTUnwrap(find(view, "smartPower.awake.row.5.badge") as? AppsBadge)
        XCTAssertEqual(sleep.text, "Stops sleep")
        XCTAssertEqual(sleep.color, .systemBlue)
        XCTAssertEqual(text(view, "smartPower.awake.footer"), "Updates while this page is open.")
        XCTAssertNil(find(view, "smartPower.awake.empty"))
        // The card and its rows sit inside the page, one under another.
        let card = try XCTUnwrap(find(view, "smartPower.awake.card"))
        let cardFrame = card.convert(card.bounds, to: view)
        XCTAssertLessThanOrEqual(cardFrame.maxX, view.bounds.width - 31)
        let names = (0..<8).compactMap { find(view, "smartPower.awake.row.\($0).name") }.map { $0.convert($0.bounds, to: view) }
        for (a, b) in zip(names, names.dropFirst()) { XCTAssertLessThanOrEqual(a.maxY, b.minY) }
        let badges = (0..<8).compactMap { find(view, "smartPower.awake.row.\($0).badge") }.map { $0.convert($0.bounds, to: view) }
        XCTAssertTrue(badges.allSatisfy { $0.maxX <= cardFrame.maxX }, "Badges stay in the card")
    }

    func testTheCardSaysWhenNothingKeepsTheMacAwakeAndFollowsChanges() throws {
        let f = Fake()
        f.assertions = Array(AwakeKeepersTests.assertions.prefix(2))
        let (view, window) = page(f); defer { view.detach(); window.close() }
        XCTAssertEqual(text(view, "smartPower.awake.empty"), "Nothing is keeping your Mac awake. It sleeps on its usual schedule.")
        XCTAssertNil(find(view, "smartPower.awake.row.0.name"))
        f.assertions = AwakeKeepersTests.assertions
        f.tick?()
        window.layoutIfNeeded()
        XCTAssertNil(find(view, "smartPower.awake.empty"))
        XCTAssertEqual(text(view, "smartPower.awake.row.0.name"), "backupd")
        f.assertions = []
        f.tick?()
        XCTAssertNil(find(view, "smartPower.awake.row.0.name"), "Rows that go are removed")
    }

    func testNothingIsSaidBeforeTheFirstReadComesBack() throws {
        let f = Fake()
        f.deferred = []
        let (view, window) = page(f); defer { view.detach(); window.close() }
        XCTAssertNotNil(find(view, "smartPower.awake.title"))
        XCTAssertNil(find(view, "smartPower.awake.empty"), "Not claimed empty before reading")
        f.assertions = []
        f.runNext()
        XCTAssertEqual(text(view, "smartPower.awake.empty"), "Nothing is keeping your Mac awake. It sleeps on its usual schedule.")
    }

    func testClosingThePageStopsReading() throws {
        let f = Fake()
        let (view, window) = page(f); defer { window.close() }
        XCTAssertNotNil(f.tick)
        let back = try XCTUnwrap(find(view, "smartPower.back") as? NSButton)
        if let action = back.action, let target = back.target as? NSObject { _ = target.perform(action, with: back) }
        XCTAssertNil(find(view, "smartPower.root"))
        XCTAssertEqual(f.timerStops, 1)
        view.showSmartPower()
        XCTAssertNotNil(f.tick, "Opening it again reads again")
        view.detach()
        XCTAssertEqual(f.timerStops, 2, "Leaving the Extensions page stops it too")
    }

    func testAPageInAClosedWindowDoesNotStartAgainWhenOwnersChange() throws {
        let f = Fake()
        let (view, window) = page(f); defer { window.close() }
        view.detach()
        XCTAssertNil(f.tick)
        let reads = f.reads
        view.ownersChanged()
        XCTAssertNil(f.tick, "The window is closed: Pro or the owners changing doesn't start reading again")
        XCTAssertEqual(f.reads, reads)
        view.attach()
        XCTAssertNotNil(f.tick)
        view.ownersChanged()
        XCTAssertNotNil(f.tick, "A shown page keeps reading")
        view.detach()
    }

    func testWithoutASourceTheCardStaysOut() throws {
        let view = ExtensionsView(suggest: {})
        view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
        view.attach(); defer { view.detach() }
        view.showSmartPower()
        XCTAssertNotNil(find(view, "smartPower.root"))
        XCTAssertNil(find(view, "smartPower.awake.card"), "Tests and previews never read the Mac's real power state")
    }

    func testTheWindowPassesItsSourceToTheSmartPowerPage() throws {
        let f = Fake()
        var root: NSView?
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
            awakeEnvironment: { f.environment }, suggest: {})
        window.open(); defer { window.shutdown(); runtime.shutdown() }
        window.select(.extensions)
        let shownRoot = try XCTUnwrap(root)
        let open = try XCTUnwrap(find(shownRoot, "extensions.smartPower.open") as? NSButton)
        if let action = open.action, let target = open.target as? NSObject { _ = target.perform(action, with: open) }
        XCTAssertEqual(text(shownRoot, "smartPower.awake.row.0.name"), "backupd")
    }
}

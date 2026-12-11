import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #222: the Busy App rule in the app. A fake process sampler, fake
/// timers and fake notifications: `ps` never runs and nothing is posted.
final class BusyAppAlertsTests: XCTestCase {
    final class Sampler: ProcessSampler {
        var pending: [([ProcessUse]?, Double) -> Void] = []
        var calls = 0
        func sample(_ done: @escaping ([ProcessUse]?, Double) -> Void) { calls += 1; pending.append(done) }
        func answer(_ uses: [ProcessUse]?, at time: Double, file: StaticString = #filePath, line: UInt = #line) {
            guard !pending.isEmpty else { return XCTFail("No check is waiting", file: file, line: line) }
            pending.removeFirst()(uses, time)
        }
    }
    final class Timers {
        var started: [(seconds: Double, tick: () -> Void)] = []
        var stopped = 0
        var running: Int { started.count - stopped }
        func start(_ seconds: Double, _ tick: @escaping () -> Void) -> () -> Void {
            started.append((seconds, tick))
            return { [weak self] in self?.stopped += 1 }
        }
        func tick() { started.last?.tick() }
    }
    final class Fixture {
        let sampler = Sampler()
        let timers = Timers()
        let notifications = AlertsControllerTests.FakeNotifications()
        let storage = AlertsControllerTests.Storage()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        lazy var alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage), notifications: notifications,
                                           clock: { 0 }, now: { Date(timeIntervalSince1970: 1_000_000) },
                                           processes: sampler, every: { [unowned self] in timers.start($0, $1) })
        init() { notifications.current = .authorized }
        func turn(_ on: Bool) throws {
            var settings = alerts.settings
            settings.busyApp.enabled = on
            try alerts.update(settings)
        }
        /// Answers the waiting check, then ticks once a minute and answers each, up to `end`.
        func busy(_ uses: [ProcessUse], from start: Double, to end: Double) {
            sampler.answer(uses, at: start)
            for t in stride(from: start + 60, through: end, by: 60) { timers.tick(); sampler.answer(uses, at: t) }
        }
        func cleanup() { alerts.shutdown(); runtime.shutdown() }
    }
    private static let sample = [ProcessUse(id: "123", name: "SampleApp", percent: 95)]

    // MARK: - Criterion 2: a light check, only while on

    func testItChecksOnceAMinuteOnlyWhileTheRuleIsOn() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        XCTAssertEqual(f.timers.started.count, 0, "Off: nothing runs")
        XCTAssertEqual(f.sampler.calls, 0)
        try f.turn(true)
        XCTAssertEqual(f.timers.started.map(\.seconds), [60])
        XCTAssertEqual(f.sampler.calls, 1, "A first look at once")
        f.sampler.answer([], at: 0)
        f.timers.tick()
        XCTAssertEqual(f.sampler.calls, 2)
        f.timers.tick()
        XCTAssertEqual(f.sampler.calls, 2, "One check at a time")
        try f.turn(false)
        XCTAssertEqual(f.timers.running, 0, "Off: the check stops")
        try f.turn(true)
        XCTAssertEqual(f.timers.running, 1)
        f.alerts.shutdown()
        XCTAssertEqual(f.timers.running, 0, "Quitting stops it")
    }

    func testAnAnswerAfterTheRuleWentOffCountsForNothing() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        var settings = f.alerts.settings
        settings.busyApp = AlertRule(enabled: true, threshold: 80, reset: 50, dwell: 0)
        try f.alerts.update(settings)
        try f.turn(false)
        f.sampler.answer(Self.sample, at: 0)
        XCTAssertTrue(f.notifications.posts.isEmpty)
    }

    func testAnAnswerFromBeforeTheRuleWasTurnedBackOnCountsForNothing() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        var settings = f.alerts.settings
        settings.busyApp = AlertRule(enabled: true, threshold: 80, reset: 50, dwell: 0)
        try f.alerts.update(settings)
        try f.turn(false)
        try f.turn(true)
        XCTAssertEqual(f.sampler.calls, 1, "No second ps while the first still runs")
        f.sampler.answer(Self.sample, at: 0)
        XCTAssertTrue(f.notifications.posts.isEmpty, "The first check's answer is old")
        XCTAssertEqual(f.sampler.calls, 2, "The new check looks as soon as the old one ends")
        f.timers.tick()
        XCTAssertEqual(f.sampler.calls, 2, "One check at a time")
        f.sampler.answer(Self.sample, at: 60)
        XCTAssertEqual(f.notifications.posts.count, 1)
    }

    func testTurningOnAndOffQuicklyNeverQueuesAnotherCheck() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.turn(true)
        try f.turn(false)
        try f.turn(true)
        try f.turn(false)
        XCTAssertEqual(f.sampler.calls, 1)
        f.sampler.answer(Self.sample, at: 0)
        XCTAssertEqual(f.sampler.calls, 1, "Off: nothing more runs")
        XCTAssertEqual(f.timers.running, 0)
    }

    // MARK: - Criterion 3: the notification

    func testABusyAppIsNotifiedByName() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.turn(true)
        f.busy(Self.sample, from: 0, to: 600)
        XCTAssertEqual(f.notifications.posts.count, 1)
        XCTAssertEqual(f.notifications.posts.last?.identifier, "batterybar.alert.busyApp")
        XCTAssertEqual(f.notifications.posts.last?.title, "Busy App")
        XCTAssertEqual(f.notifications.posts.last?.body, "SampleApp has used 95% CPU for 10 minutes.")
        XCTAssertEqual(f.alerts.last(.busyApp)?.outcome, .sent)
    }

    // MARK: - Reading ps

    func testPsOutputIsReadBusiestFirstWithoutKernelTask() {
        let text = """
              PID  %CPU      TIME COMM
                0  45.0  10:00.00 kernel_task
              456   3.2   0:01.00 Finder
              123  95.5   0:02.00 Google Chrome Helper (Renderer)
              321  12.0   0:03.00 /Applications/Sample.app/Contents/MacOS/Sample Helper
              322  11.0   0:04.00 /Applications/Other.app/Contents/MacOS/Sample Helper
              bad line
              789   abc   0:01.00 Broken
              790  -1.0   0:01.00 Negative
              791   nan   0:01.00 NotANumber
              792   1.0   bad     BadTime
            """
        var rates = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        XCTAssertEqual(LiveProcessSampler.parse(text, rates: &rates, at: 100), [
            ProcessUse(id: "123 Google Chrome Helper (Renderer)", name: "Google Chrome Helper (Renderer)", percent: 95.5),
            ProcessUse(id: "321 /Applications/Sample.app/Contents/MacOS/Sample Helper", name: "Sample Helper", percent: 12),
            ProcessUse(id: "322 /Applications/Other.app/Contents/MacOS/Sample Helper", name: "Sample Helper", percent: 11),
            ProcessUse(id: "456 Finder", name: "Finder", percent: 3.2),
            ProcessUse(id: "792 BadTime", name: "BadTime", percent: 1)
        ], "The first read uses ps's own estimate")
        var fresh = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        let reused = LiveProcessSampler.parse("  9  50.0 0:01.00 /A/Helper\n", rates: &fresh, at: 1)
            + LiveProcessSampler.parse("  9  50.0 0:01.00 /B/Helper\n", rates: &fresh, at: 2)
        XCTAssertNotEqual(reused[0].id, reused[1].id, "One pid, two programs with one name: two processes")
        let many = (1...40).map { "  \($0)  \(Double($0)) 0:01.00 App\($0)" }.joined(separator: "\n")
        var more = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        let busiest = LiveProcessSampler.parse(many, rates: &more, at: 1)
        XCTAssertEqual(busiest.count, 20, "Only the busiest twenty")
        XCTAssertEqual(busiest.first?.name, "App40")
    }

    /// 1.1.1 T4b (owner decision B): Busy App judges what each app used during the
    /// last minute, not ps's decaying average.
    func testBusyAppSeesTheLiveRateOverTheLastMinute() {
        XCTAssertTrue(LiveProcessSampler.arguments.joined(separator: " ").contains("pid,pcpu,time,comm"), "\(LiveProcessSampler.arguments)")
        XCTAssertGreaterThanOrEqual(LiveProcessSampler.maximumGap, AlertsController.busyInterval * 2, "A late tick still counts")
        var rates = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        _ = LiveProcessSampler.parse("  5  2.0 1:00.00 Builder\n  6 99.0 0:30.00 Idle\n", rates: &rates, at: 100)
        let live = LiveProcessSampler.parse("  5  3.0 2:30.00 Builder\n  6 95.0 0:30.00 Idle\n", rates: &rates, at: 160)
        XCTAssertEqual(live, [ProcessUse(id: "5 Builder", name: "Builder", percent: 150),
                              ProcessUse(id: "6 Idle", name: "Idle", percent: 0)],
                       "90 s of CPU in 60 s is 150 %; a process that used none is 0 %, whatever ps's average says")
    }

    /// The sampler keeps the previous read, so its second sample is live.
    func testTheLiveSamplerKeepsItsPreviousRead() {
        var outputs = ["  5  2.0 1:00.00 Builder\n", "  5  3.0 2:00.00 Builder\n"], times = [100.0, 160.0]
        var asked: [[String]] = []
        let sampler = LiveProcessSampler(clock: { times.removeFirst() }, ps: { asked.append($0); return Data(outputs.removeFirst().utf8) })
        var results: [[ProcessUse]?] = []
        for _ in 0..<2 {
            let done = expectation(description: "sample")
            sampler.sample { uses, _ in results.append(uses); done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        XCTAssertEqual(asked, [LiveProcessSampler.arguments, LiveProcessSampler.arguments])
        XCTAssertEqual(results.map { $0?.first?.percent }, [2, 100], "60 s of CPU in 60 s is 100 %")
    }

    // MARK: - B7 step 8 (Issue #478): the app's total, named like the lists

    private static let group: (String, String) -> ProcessGroup = { ProcessGrouping.group(path: $0, name: $1, home: "/Users/fixture") }
    private static let claudeHelper = "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper"
    private static let claudeRenderer =
        "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)"
    private static let mixed = """
          PID  %CPU      TIME COMM
          201  50.0   0:01.00 \(claudeHelper)
          300  90.0   0:01.00 /usr/sbin/mds_stores
          202  45.0   0:01.00 \(claudeRenderer)
          400  80.0   0:01.00 /usr/local/bin/yes
          500   3.0   0:01.00 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder
        """

    func testEachAppIsOneRowWithItsProcessesSummed() {
        var rates = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        XCTAssertEqual(LiveProcessSampler.parse(Self.mixed, rates: &rates, at: 100, group: Self.group), [
            ProcessUse(id: "/Applications/Claude.app", name: "Claude", percent: 95),
            ProcessUse(id: "system:spotlight", name: "Spotlight", percent: 90),
            ProcessUse(id: "process:/usr/local/bin/yes", name: "yes", percent: 80),
            ProcessUse(id: "/System/Library/CoreServices/Finder.app", name: "Finder", percent: 3),
        ], "Two Claude helpers are one Claude row; a macOS process takes its table name; a tool keeps its own")
        var plain = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        XCTAssertEqual(LiveProcessSampler.parse(Self.mixed, rates: &plain, at: 100).map(\.id),
                       ["300 /usr/sbin/mds_stores", "400 /usr/local/bin/yes", "201 \(Self.claudeHelper)",
                        "202 \(Self.claudeRenderer)", "500 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"],
                       "Without grouping, one row per process, as before")
    }

    func testLiveRatesAreTakenPerProcessBeforeTheyAreSummed() {
        var rates = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        _ = LiveProcessSampler.parse("  201  1.0 1:00.00 \(Self.claudeHelper)\n  202  1.0 0:30.00 \(Self.claudeRenderer)\n",
                                     rates: &rates, at: 100, group: Self.group)
        // A helper that started since the last read has no earlier time, so ps's own estimate counts for it.
        let live = LiveProcessSampler.parse("""
              201  1.0 1:30.00 \(Self.claudeHelper)
              202  1.0 0:57.00 \(Self.claudeRenderer)
              203  5.0 10:00.00 /Applications/Claude.app/Contents/MacOS/Claude
            """, rates: &rates, at: 160, group: Self.group)
        XCTAssertEqual(live.map(\.id), ["/Applications/Claude.app"])
        XCTAssertEqual(live.first?.percent ?? 0, 100, accuracy: 1e-9,
                       "30 s and 27 s of CPU in 60 s are 50 % and 45 %; the new process adds its own 5 %, not its ten minutes")
    }

    func testOnlyTheBusiestTwentyAppsAreKeptAfterGrouping() {
        let helpers = (1...25).map { "  \($0)   1.0 0:01.00 /Applications/Many.app/Contents/MacOS/Helper\($0)" }
        let apps = (1...30).map { "  \(100 + $0)   2.0 0:01.00 /Applications/App\($0).app/Contents/MacOS/App\($0)" }
        var rates = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
        let uses = LiveProcessSampler.parse((helpers + apps).joined(separator: "\n"), rates: &rates, at: 1, group: Self.group)
        XCTAssertEqual(uses.count, 20)
        XCTAssertEqual(uses.first, ProcessUse(id: "/Applications/Many.app", name: "Many", percent: 25),
                       "Twenty-five helpers at 1 % are one app at 25 %, though each alone is below the cut")
    }

    func testTheSamplerNamesEachRowOnTheMainThread() {
        var onMain: [Bool] = []
        let sampler = LiveProcessSampler(clock: { 100 }, ps: { _ in Data(Self.mixed.utf8) }, group: Self.group, resolve: { use in
            onMain.append(Thread.isMainThread)
            return ProcessUse(id: use.id, name: use.name.uppercased(), percent: use.percent)
        })
        var result: [ProcessUse]?
        let done = expectation(description: "sample")
        sampler.sample { uses, _ in result = uses; done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(result?.map(\.name), ["CLAUDE", "SPOTLIGHT", "YES", "FINDER"])
        XCTAssertEqual(onMain, [true, true, true, true])
        let failed = LiveProcessSampler(clock: { 100 }, ps: { _ in nil }, group: Self.group, resolve: { XCTFail("Nothing to name"); return $0 })
        let none = expectation(description: "failed sample")
        failed.sample { uses, _ in XCTAssertNil(uses, "A failed read stays a failed read"); none.fulfill() }
        wait(for: [none], timeout: 5)
    }

    func testTheAlertNamesTheAppLikeTheLists() throws {
        let resolver = ProcessIdentityResolver(environment: ProcessIdentityEnvironment(
            runningApps: { [RunningAppInfo(bundlePath: "/Applications/Claude.app", name: "Claude", icon: nil),
                            RunningAppInfo(bundlePath: "/Applications/zoom.us.app", name: "Zoom Workplace", icon: nil)] },
            pathForPID: { _ in XCTFail("ps already gives the path"); return nil },
            observeRunningApps: { _ in {} }, now: { 0 }, home: "/Users/fixture"))
        let zoom = "  600  20.0   0:01.00 /Applications/zoom.us.app/Contents/Frameworks/cpthost.app/Contents/MacOS/CptHost\n"
        let sampler = LiveProcessSampler.named(by: resolver, clock: { 100 }, ps: { _ in Data((Self.mixed + "\n" + zoom).utf8) })
        var read: [ProcessUse]?
        let done = expectation(description: "sample")
        sampler.sample { uses, _ in read = uses; done.fulfill() }
        wait(for: [done], timeout: 5)
        let uses = try XCTUnwrap(read)
        XCTAssertEqual(uses, [
            ProcessUse(id: "/Applications/Claude.app", name: "Claude", percent: 95),
            ProcessUse(id: "system:spotlight", name: "Spotlight", percent: 90),
            ProcessUse(id: "process:/usr/local/bin/yes", name: "yes", percent: 80),
            ProcessUse(id: "/Applications/zoom.us.app", name: "Zoom Workplace", percent: 20),
            ProcessUse(id: "/System/Library/CoreServices/Finder.app", name: "Finder", percent: 3),
        ], "A running app takes the name macOS gives it, as in the lists")

        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        try f.turn(true)
        f.busy(uses, from: 0, to: 600)
        XCTAssertEqual(f.notifications.posts.map(\.body), ["Claude has used 95% CPU for 10 minutes."])
        XCTAssertEqual(f.alerts.last(.busyApp)?.subject, "Claude")
    }

    // MARK: - Criterion 1: the card

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    private func find<T: NSView>(_ root: NSView, _ id: String, as type: T.Type = T.self) -> T? {
        all(root).first { $0.accessibilityIdentifier() == id } as? T
    }
    private func fire(_ control: NSControl?) {
        guard let control, let action = control.action, let target = control.target as? NSObject else { return XCTFail("No action") }
        _ = target.perform(action, with: control)
    }

    func testTheCardOffersItsChoicesAndExplainsItself() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.alerts.start()
        let page = AlertsPageController(alerts: { f.alerts }, unit: { "celsius" }, formatTime: { _ in "10:41" },
                                        openSettings: {}, startTicker: { _, _ in {} })
        page.attach()
        defer { page.detach() }
        let root = page.view
        XCTAssertEqual(find(root, "alerts.busyApp.title", as: NSTextField.self)?.stringValue, "Busy App")
        let toggle = try XCTUnwrap(find(root, "alerts.busyApp.enabled", as: NSSwitch.self))
        XCTAssertEqual(toggle.state, .off, "Off by default")
        let limit = try XCTUnwrap(find(root, "alerts.busyApp.threshold", as: NSPopUpButton.self))
        XCTAssertEqual(limit.itemTitles, ["50%", "80%", "100%", "200%"])
        XCTAssertEqual(limit.titleOfSelectedItem, "80%")
        let wait = try XCTUnwrap(find(root, "alerts.busyApp.dwell", as: NSPopUpButton.self))
        XCTAssertEqual(wait.itemTitles, ["5 minutes", "10 minutes", "30 minutes"])
        XCTAssertEqual(wait.titleOfSelectedItem, "10 minutes")
        XCTAssertEqual(find(root, "alerts.busyApp.words.limit", as: NSTextField.self)?.stringValue, "Above")
        XCTAssertEqual(find(root, "alerts.busyApp.detail", as: NSTextField.self)?.stringValue,
                       "When one app keeps the CPU busy. 100% is one full core.")
        XCTAssertEqual(find(root, "alerts.busyApp.reset", as: NSTextField.self)?.stringValue, "Ready again when that app drops below 50%.")
        XCTAssertEqual(find(root, "alerts.busyApp.last", as: NSTextField.self)?.stringValue, "Last alert: none yet")

        limit.selectItem(withTitle: "100%")
        fire(limit)
        XCTAssertEqual(f.alerts.settings.busyApp.threshold, 100)
        XCTAssertEqual(f.alerts.settings.busyApp.reset, 70, "Ready again 30 points lower")
        XCTAssertEqual(find(root, "alerts.busyApp.reset", as: NSTextField.self)?.stringValue, "Ready again when that app drops below 70%.")
        wait.selectItem(withTitle: "5 minutes")
        fire(wait)
        XCTAssertEqual(f.alerts.settings.busyApp.dwell, 300)
        toggle.state = .on
        fire(toggle)
        XCTAssertTrue(f.alerts.settings.busyApp.enabled)
        XCTAssertEqual(f.timers.running, 1)

        f.busy([ProcessUse(id: "1", name: "SampleApp", percent: 150)], from: 0, to: 300)
        XCTAssertEqual(find(root, "alerts.busyApp.last", as: NSTextField.self)?.stringValue, "Last alert: SampleApp, 10:41, sent")
    }

    func testTheCardSitsUnderChargerDisconnected() throws {
        let view = AlertsView()
        let charger = try XCTUnwrap(find(view, "alerts.card.chargerDisconnected"))
        let busy = try XCTUnwrap(find(view, "alerts.card.busyApp"))
        let notifications = try XCTUnwrap(find(view, "alerts.card.notifications"))
        let column = try XCTUnwrap(charger.superview as? NSStackView)
        XCTAssertTrue(busy.superview === column && notifications.superview === column, "The right column")
        let order = column.arrangedSubviews.map { $0.accessibilityIdentifier() }
        // Keep Busy App below Charger and before Notifications; the new drive
        // rule may share this column without invalidating that intent.
        let chargerIndex = try XCTUnwrap(order.firstIndex(of: "alerts.card.chargerDisconnected"))
        let busyIndex = try XCTUnwrap(order.firstIndex(of: "alerts.card.busyApp"))
        let notificationsIndex = try XCTUnwrap(order.firstIndex(of: "alerts.card.notifications"))
        XCTAssertLessThan(chargerIndex, busyIndex)
        XCTAssertLessThan(busyIndex, notificationsIndex)
    }
}

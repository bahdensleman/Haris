import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 2: the CPU menu-bar popover in the approved layout. Readings are
/// synthetic; nothing here reads the owner's CPU, processes or apps.
final class CPUPopoverTests: XCTestCase {
    typealias Cluster = CPUPopoverContent.Cluster

    // MARK: - Content

    static func cpu(user: Double = 30, system: Double = 12, loads: [Double?] = [1.234, 1.1, 0.98], verified: Bool = true,
                    levels: [(String, [Double?])] = [("Super", [40, 20]), ("Performance", [10, nil, 30])]) -> ModuleDetail {
        var next: UInt32 = 0
        let made = levels.map { name, cores -> CPULevel in
            let indices = cores.indices.map { _ -> UInt32 in defer { next += 1 }; return next }
            let measured = cores.compactMap { $0 }
            let busy = measured.isEmpty ? nil : FiniteNumber(measured.reduce(0, +) / Double(measured.count))
            return CPULevel(name: name, cpuIndices: indices, busyPercent: busy, coreBusyPercents: cores.map { $0.flatMap(FiniteNumber.init) })!
        }
        return .cpu(CPUDetail(userPercent: FiniteNumber(user)!, systemPercent: FiniteNumber(system)!,
                              idlePercent: FiniteNumber(100 - user - system)!, loadAverages: loads.map { $0.flatMap(FiniteNumber.init) },
                              topologyVerified: verified, levels: made)!)
    }

    private func frame(_ source: SourceID, _ kind: DetailKind, _ state: DetailState<ModuleDetail>) -> MonitoringDelivery {
        let sample = DetailSample(kind: kind, state: state, capturedAt: 10, displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!
        return MonitoringDelivery(source: source, acquisitionID: 1, generation: 1, samples: [], details: [sample])!
    }

    private func content(cpu: DetailState<ModuleDetail>? = .available(CPUPopoverTests.cpu()), processes: ModuleDetail? = nil,
                         history: [HistoryObservation] = [], now: Double = 1_000, chip: String? = "Apple M5 Pro",
                         trails: [String: [Double]] = [:]) -> CPUPopoverContent {
        let frames = (cpu.map { [frame(.cpuFast, .cpu, $0)] } ?? []) + (processes.map { [frame(.processDetail, .processes, .available($0))] } ?? [])
        return CPUPopoverContent.make(cpu: frames, history: history, now: now, chip: chip, trails: trails)
    }

    /// As `content`, with the process frame in any state (nil: no process frame at all).
    private func content(cpu: DetailState<ModuleDetail>? = .available(CPUPopoverTests.cpu()),
                         processState: DetailState<ModuleDetail>?) -> CPUPopoverContent {
        let frames = (cpu.map { [frame(.cpuFast, .cpu, $0)] } ?? []) + (processState.map { [frame(.processDetail, .processes, $0)] } ?? [])
        return CPUPopoverContent.make(cpu: frames, history: [], now: 1_000, chip: "Apple M5 Pro", trails: [:])
    }

    private static func records(_ list: [(String, Double)]) -> [ProcessRecord] {
        list.map { ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber($0.1)!)! }
    }
    private static func records(_ list: [(String, Double, Int32)]) -> [ProcessRecord] {
        list.map { ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber($0.1)!, pid: $0.2)! }
    }

    func testTheHeaderShowsTheTotalItsLevelAndTheLoadAverages() {
        let c = content()
        XCTAssertEqual(c.total, "42%")
        XCTAssertEqual(c.level, .light)
        XCTAssertEqual(c.word, "Light")
        XCTAssertEqual(c.load, "load 1.23 · 1.10 · 0.98")
    }

    func testTheLevelFollowsTheApprovedThresholds() {
        let levels = [59.9, 60, 84.9, 85, 100].map { content(cpu: .available(Self.cpu(user: $0, system: 0))) }
        XCTAssertEqual(levels.map(\.level), [.light, .busy, .busy, .heavy, .heavy])
        XCTAssertEqual(levels.map(\.word), ["Light", "Busy", "Busy", "Heavy", "Heavy"])
    }

    func testMissingValuesAreLeftOutAndAnOldReadingSaysSo() {
        XCTAssertEqual(content(cpu: .available(Self.cpu(loads: [1, nil, 2]))).load, "load 1m 1.00 · 15m 2.00",
                       "A missing load average is left out, never guessed; the others say which they are")
        XCTAssertEqual(content(cpu: .available(Self.cpu(loads: [nil, 1.5, nil]))).load, "load 5m 1.50")
        XCTAssertEqual(content(cpu: .available(Self.cpu(loads: [nil, nil, nil]))).load, "")
        let none = content(cpu: nil)
        XCTAssertEqual(none.total, "–")
        XCTAssertEqual(none.level, .unknown)
        XCTAssertEqual(none.word, "Measuring…", "No CPU sample yet (first open, or just withdrawn): still measuring")
        XCTAssertEqual(none.load, "")
        XCTAssertEqual(content(cpu: .measuring).word, "Measuring…")
        XCTAssertEqual(content(cpu: .unavailable(.unsupported)).total, "–")
        let old = content(cpu: .stale(Self.cpu()))
        XCTAssertEqual(old.total, "42%")
        XCTAssertEqual(old.word, "Light · out of date", "An old reading is never shown as current")
    }

    func testTheHeaderSaysWhenTheReadingIsAwaitedOrNotAvailable() {
        let waiting = content(cpu: nil)
        XCTAssertEqual(waiting.word, "Measuring…", "No CPU sample yet (first open, or just withdrawn): still measuring")
        XCTAssertEqual(waiting.level, .unknown)
        XCTAssertEqual(waiting.total, "–")
        let measuring = content(cpu: .measuring)
        XCTAssertEqual(measuring.word, "Measuring…")
        XCTAssertEqual(measuring.level, .unknown)
        XCTAssertEqual(measuring.total, "–")
        let failed = content(cpu: .unavailable(.unsupported))
        XCTAssertEqual(failed.word, "Not available", "A failed reading says so instead of an empty header")
        XCTAssertEqual(failed.level, .unknown)
        XCTAssertEqual(failed.total, "–")
        XCTAssertEqual(content().word, "Light", "An accepted reading is unchanged")
        XCTAssertEqual(content(cpu: .stale(Self.cpu())).word, "Light · out of date")
    }

    func testTheAppsListSaysWhyItHasNoRows() {
        XCTAssertEqual(content(processState: nil).appsStatus, "Measuring…", "No process sample yet")
        XCTAssertEqual(content(processState: .measuring).appsStatus, "Measuring…")
        let failed = content(processState: .unavailable(.unsupported))
        XCTAssertEqual(failed.apps, [])
        XCTAssertEqual(failed.appsStatus, "Not available", "A failed or timed-out process read never says Measuring… for ever")
        let empty = content(processState: .available(.processes(ProcessDetail(records: [], memoryRecords: [])!)))
        XCTAssertEqual(empty.apps, [])
        XCTAssertEqual(empty.appsStatus, "No processes reported")
        let nameless = content(processState: .available(.processes(ProcessDetail(records: Self.records([(" \n", 50)]))!)))
        XCTAssertEqual(nameless.apps, [])
        XCTAssertEqual(nameless.appsStatus, "No processes reported", "Only unprintable names: no usable rows")
        let memoryOnly = ModuleDetail.processes(ProcessDetail(records: [], memoryRecords: [
            ProcessRecord(rawExecutableName: "Safari", cpuPercent: FiniteNumber(0)!, rssBytes: 1 << 30, pid: 11)!])!)
        XCTAssertEqual(content(processState: .available(memoryOnly)).appsStatus, "No processes reported",
                       "Memory rows are not CPU rows")
        XCTAssertEqual(content(processState: .available(.processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))).apps.map(\.name),
                       ["Safari"], "With rows, the rows show")
    }

    func testTheCaptionNamesTheChipWithTheClusterNamesMacOSReports() {
        let m5 = Self.cpu(levels: [("Super", Array(repeating: 10, count: 6)), ("Performance", Array(repeating: 10, count: 12))])
        XCTAssertEqual(content(cpu: .available(m5)).chip, "Apple M5 Pro · 18 cores (6 Super + 12 Performance)")
        XCTAssertEqual(content(cpu: .available(m5), chip: nil).chip, "18 cores (6 Super + 12 Performance)")
        let unverified = Self.cpu(verified: false, levels: [("Super", Array(repeating: 10, count: 6)), ("Performance", Array(repeating: 10, count: 12))])
        XCTAssertEqual(content(cpu: .available(unverified)).chip, "Apple M5 Pro · 18 cores", "No cluster names without macOS's verified map")
        XCTAssertEqual(content(cpu: .available(Self.cpu(levels: [("Performance", Array(repeating: 10, count: 8))])), chip: "Apple M1").chip,
                       "Apple M1 · 8 cores")
        XCTAssertEqual(content(cpu: nil).chip, "Apple M5 Pro", "The chip shows before the first reading")
        XCTAssertEqual(content(cpu: nil, chip: "Apple\n M5\u{0}").chip, "Apple M5")
    }

    func testTheCoreGridGroupsEveryCoreByItsCluster() {
        XCTAssertEqual(content().clusters, [Cluster(name: "Super", caption: "Super · 2 · 30%", cores: [40, 20]),
                                            Cluster(name: "Performance", caption: "Performance · 3 · 20%", cores: [10, nil, 30])])
        XCTAssertEqual(content(cpu: .available(Self.cpu(verified: false))).clusters,
                       [Cluster(name: "Cores", caption: "Cores · 5 · 42%", cores: [40, 20, 10, nil, 30])],
                       "Without macOS's verified map the cores show as one group")
        let unmeasured = CPULevel(name: "Super", cpuIndices: [0, 1], busyPercent: nil)!
        let detail = ModuleDetail.cpu(CPUDetail(userPercent: FiniteNumber(30)!, systemPercent: FiniteNumber(12)!, idlePercent: FiniteNumber(58)!,
                                                loadAverages: [nil, nil, nil], topologyVerified: true, levels: [unmeasured])!)
        XCTAssertEqual(content(cpu: .available(detail)).clusters, [Cluster(name: "Super", caption: "Super · 2", cores: [nil, nil])],
                       "Unmeasured cores stay empty; no average is guessed")
        XCTAssertEqual(content(cpu: nil).clusters, [])
    }

    func testTheTopFiveAppsShowTheirTrailAndPercent() {
        let processes = ModuleDetail.processes(ProcessDetail(records: Self.records(
            [("Safari", 12), ("kernel_task", 9.44), (" \n", 50), ("Xcode", 30), ("Mail", 0.5)]))!)
        let c = content(processes: processes, trails: ["Safari": [1, 2, 3]])
        XCTAssertEqual(c.apps.map(\.name), ["Xcode", "Safari", "kernel_task", "Mail"], "Busiest first; a nameless process is left out")
        XCTAssertEqual(c.apps.map(\.value), ["30%", "12%", "9.4%", "0.5%"])
        XCTAssertEqual(c.apps.map(\.trail), [[], [1, 2, 3], [], []])
        XCTAssertEqual(content().apps, [], "No process reading, no rows")
    }

    private func shown(_ trails: [String: [Double]], _ records: [ProcessRecord]) -> [[Double]] {
        content(processes: .processes(ProcessDetail(records: records)!), trails: trails).apps.map(\.trail)
    }

    func testTrailsGrowPerProcessAndDropThoseThatLeave() {
        let r1 = Self.records([("Safari", 10, 1), ("Xcode", 5, 2)])
        let t1 = CPUPopoverContent.trails([:], records: r1)
        XCTAssertEqual(shown(t1, r1), [[10], [5]])
        let r2 = Self.records([("Safari", 12, 1), ("Music", 1, 3)])
        let t2 = CPUPopoverContent.trails(t1, records: r2)
        XCTAssertEqual(shown(t2, r2), [[10, 12], [1]])
        XCTAssertEqual(t2.count, 2, "A process that left the top list loses its trail")
        var long: [String: [Double]] = [:]
        let one = { (value: Double) in Self.records([("Safari", value, 1)]) }
        for value in 1...25 { long = CPUPopoverContent.trails(long, records: one(Double(value))) }
        XCTAssertEqual(shown(long, one(25)), [(6...25).map(Double.init)], "Only the newest readings are kept")
    }

    func testEachTrailFollowsOneProcessEvenWhenNamesRepeat() {
        let before = Self.records([("helper", 4, 7), ("helper", 3, 8)])
        let after = Self.records([("helper", 9, 8), ("helper", 1, 7)])
        let trails = CPUPopoverContent.trails(CPUPopoverContent.trails([:], records: before), records: after)
        XCTAssertEqual(shown(trails, after), [[3, 9], [4, 1]], "Two helpers swapping places keep their own lines")
        let reused = Self.records([("Mail", 2, 1)])
        XCTAssertEqual(shown(CPUPopoverContent.trails(CPUPopoverContent.trails([:], records: Self.records([("Safari", 10, 1)])), records: reused), reused),
                       [[2]], "A pid now running another program starts over")
        let anonymous = Self.records([("helper", 4), ("helper", 3)])
        XCTAssertEqual(CPUPopoverContent.trails([:], records: anonymous), [:], "Nothing is kept for processes that cannot be told apart")
        XCTAssertEqual(shown(CPUPopoverContent.trails([:], records: anonymous), anonymous), [[], []],
                       "Without pids, repeated names cannot be told apart: no line")
        let single = Self.records([("Safari", 10)])
        XCTAssertEqual(shown(CPUPopoverContent.trails([:], records: single), single), [[10]])
    }

    func testTheChartKeepsTheLastFiveMinutesAndBreaksAtGaps() {
        let id = MetricCatalog.standard.resolve("cpu.usage")!
        func value(_ at: Double, _ segment: UInt64, _ percent: Double, stale: Bool = false) -> HistoryObservation {
            let state: SampleState = stale ? .stale(FiniteNumber(percent)!) : .available(FiniteNumber(percent)!)
            return HistoryObservation(at: at, segment: segment, content: .value(MetricSample(id: id, unit: .percent, state: state, capturedAt: at,
                                                                                            displayTime: Date(timeIntervalSince1970: at))!))
        }
        let history = [value(600, 0, 90), value(760, 0, 20), value(880, 0, 40), HistoryObservation(at: 900, segment: 1, content: .gap(.missing)),
                       value(940, 1, 60), value(1_000, 1, 70, stale: true)]
        let chart = content(history: history, now: 1_000).chart
        XCTAssertEqual(chart.map(\.minutesAgo), [4, 2, 1, 0], "Older than 5 minutes is left out")
        XCTAssertEqual(chart.map(\.percent), [20, 40, 60, 70])
        guard chart.count == 4 else { return XCTFail("Four points expected") }
        XCTAssertEqual(chart[0].segment, chart[1].segment)
        XCTAssertEqual(chart[2].segment, chart[3].segment)
        XCTAssertNotEqual(chart[1].segment, chart[2].segment, "A gap breaks the line")
    }

    // MARK: - View

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        let found = descendants(root).first { $0.accessibilityIdentifier() == id }
        if found == nil { XCTFail("No view \(id)", file: file, line: line) }
        return found
    }
    private func text(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        (find(root, id, file: file, line: line) as? NSTextField)?.stringValue ?? ""
    }
    private func visible(_ view: NSView?) -> Bool {
        var current = view
        while let v = current { if v.isHidden { return false }; current = v.superview }
        return view != nil
    }

    private func full() -> CPUPopoverContent {
        var c = content(processes: .processes(ProcessDetail(records: Self.records([("Xcode", 30), ("Safari", 9.44)]))!), trails: ["Xcode": [20, 30]])
        c.chart = [.init(minutesAgo: 2, percent: 30, segment: 0), .init(minutesAgo: 0, percent: 42, segment: 0)]
        return c
    }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = CPUPopoverView(version: "1.2.0")
        let c = full()
        view.render(c)
        XCTAssertEqual(text(view, "cpu.popover.total"), "42%")
        XCTAssertEqual(text(view, "cpu.popover.word"), "Light")
        XCTAssertEqual(text(view, "cpu.popover.load"), "load 1.23 · 1.10 · 0.98")
        XCTAssertEqual(text(view, "cpu.popover.chart.caption"), "Last 5 minutes")
        XCTAssertEqual(text(view, "cpu.popover.chip"), c.chip)
        XCTAssertEqual((find(view, "cpu.popover.cores") as? CPUCoreGridView)?.clusters, c.clusters)
        XCTAssertEqual(text(view, "cpu.popover.apps.title"), "Top CPU")
        XCTAssertEqual((0..<2).map { text(view, "cpu.popover.app.\($0).name") }, ["Xcode", "Safari"])
        XCTAssertEqual((0..<2).map { text(view, "cpu.popover.app.\($0).value") }, ["30%", "9.4%"])
        XCTAssertEqual((find(view, "cpu.popover.app.0.trail") as? CPUTrailView)?.values, [20, 30])
        XCTAssertFalse(visible(find(view, "cpu.popover.app.2.name")), "Only the apps there are")
        XCTAssertEqual(text(view, "cpu.popover.apps.note"), "100% is one core")
        XCTAssertEqual(text(view, "cpu.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "cpu.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Overview", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: header, chart, chip caption, core grid, apps, note, actions, version.
        view.layoutSubtreeIfNeeded()
        let order = ["cpu.popover.total", "cpu.popover.chart", "cpu.popover.chip", "cpu.popover.cores", "cpu.popover.apps.title",
                     "cpu.popover.apps.note", "cpu.popover.action.open", "cpu.popover.version"]
        let tops = order.compactMap { id in find(view, id).map { $0.convert($0.bounds, to: view).minY } }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
    }

    func testTheChartAndLevelColourFollowTheReading() {
        let view = CPUPopoverView(version: "1.2.0")
        let c = full()
        view.render(c)
        let chart = find(view, "cpu.popover.chart") as? PopoverChartView
        XCTAssertEqual(chart?.points, c.chart)
        XCTAssertEqual(chart?.scale, 0...100, "A fixed 0–100 axis")
        XCTAssertEqual(chart?.minutes, CPUPopoverContent.chartMinutes)
        let word = find(view, "cpu.popover.word") as? NSTextField
        XCTAssertEqual(word?.textColor, .systemGreen)
        XCTAssertEqual(chart?.color, .systemGreen)
        view.render(content(cpu: .available(Self.cpu(user: 70, system: 0))))
        XCTAssertEqual(word?.textColor, .systemOrange)
        view.render(content(cpu: .available(Self.cpu(user: 90, system: 0))))
        XCTAssertEqual(word?.textColor, .systemRed)
        XCTAssertEqual(chart?.color, .systemRed)
    }

    func testEmptyPartsAreHiddenOrSayWhy() {
        let view = CPUPopoverView(version: "1.2.0")
        view.render(content(cpu: .available(Self.cpu(loads: [nil, nil, nil]))))
        XCTAssertFalse(visible(find(view, "cpu.popover.load")), "No load averages: hidden")
        XCTAssertFalse(visible(find(view, "cpu.popover.app.0.name")), "No app rows without a process reading")
        XCTAssertEqual(text(view, "cpu.popover.apps.empty"), "Measuring…")
        XCTAssertTrue(visible(find(view, "cpu.popover.apps.empty")))
        var failed = full(); failed.apps = []; failed.appsStatus = "Not available"
        view.render(failed)
        XCTAssertEqual(text(view, "cpu.popover.apps.empty"), "Not available", "The list says why it has no rows")
        XCTAssertTrue(visible(find(view, "cpu.popover.apps.empty")))
        var none = full(); none.apps = []; none.appsStatus = "No processes reported"
        view.render(none)
        XCTAssertEqual(text(view, "cpu.popover.apps.empty"), "No processes reported")
        var rows = full(); rows.appsStatus = "Not available"
        view.render(rows)
        XCTAssertFalse(visible(find(view, "cpu.popover.apps.empty")), "With rows, the status line is hidden")
        XCTAssertTrue(visible(find(view, "cpu.popover.app.0.name")))
        view.render(CPUPopoverContent())
        XCTAssertEqual(text(view, "cpu.popover.cores.empty"), "Measuring cores…")
        XCTAssertTrue(visible(find(view, "cpu.popover.cores.empty")))
        XCTAssertFalse(visible(find(view, "cpu.popover.cores")))
        XCTAssertTrue(visible(find(view, "cpu.popover.action.quit")), "The actions stay without a reading")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = CPUPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = PopoverActions(openPage: { done.append("page \($0)") }, openSettings: { done.append("settings") },
                                      quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "cpu.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "page overview", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "cpu.popover.summary") as? PopoverParts.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "page overview"], "The header, chart, cores and apps open the Overview")
    }

    func testTheUpdateRowFollowsTheUpdater() {
        let view = CPUPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        view.actions.updates = { updates }
        let row = find(view, "cpu.popover.action.updates") as? NSButton
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual(row?.title, "Update Available…")
        updates.canCheck = false
        view.refreshUpdateRow()
        XCTAssertEqual(row?.isEnabled, false, "Waits while a check is under way")
    }

    // MARK: - Controller

    private final class Fixture {
        var now: Double = 30
        var chipReads = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        var popover: CPUPopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = CPUPopoverController(runtime: runtime, chip: { [unowned self] in self.chipReads += 1; return "Apple M5 Pro" }, version: "1.2.0")
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func pending(_ id: SourceID) -> Int { source(id).requests.indices.filter { !source(id).finished.contains($0) }.count }
        /// `pulse: false` leaves the finished read in Core, not yet collected by the runtime.
        func complete(_ id: SourceID, _ detail: ModuleDetail?, pulse: Bool = true) {
            let fake = source(id)
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                }
                let details = request.details.map { kind in
                    DetailSample(kind: kind, state: detail.map { .available($0) } ?? .unavailable(.unsupported),
                                 capturedAt: now, displayTime: wall, completeness: .complete)!
                }
                _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
            }
            if pulse { runtime.pulse() }
        }
        func trail(_ row: Int) -> [Double]? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return (all(popover.view).first { $0.accessibilityIdentifier() == "cpu.popover.app.\(row).trail" } as? CPUTrailView)?.values
        }
    }

    func testOpenReadsTheCPUAndTheProcessesAndShowsThem() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.cpuFast), 0, "The CPU is read")
        // The process list shares the CPU read family, so it starts once the CPU read is done.
        f.complete(.cpuFast, Self.cpu())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The top processes are read")
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        XCTAssertEqual(text(f.popover.view, "cpu.popover.total"), "42%")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.chip"), "Apple M5 Pro · 5 cores (2 Super + 3 Performance)")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.app.0.name"), "Safari")
        f.popover.detach(); f.popover.attach()
        XCTAssertEqual(f.chipReads, 1, "The chip name is read once")
    }

    func testTheHeaderSaysMeasuringUntilTheFirstReadingAndNotAvailableWhenItFails() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.cpuFast), 0, "The CPU is being read")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.word"), "Measuring…", "Before any reading completes, the header says it is measuring")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.total"), "–")
        f.complete(.cpuFast, nil)
        XCTAssertEqual(text(f.popover.view, "cpu.popover.word"), "Not available", "A failed reading says so")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.total"), "–")
    }

    func testTheAppsListSaysWhenTheProcessReadFailsOrReportsNothing() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The top processes are read")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "Measuring…", "While the process list is read")
        f.complete(.processDetail, nil)
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "Not available", "A failed process read never says Measuring… for ever")
        XCTAssertTrue(visible(find(f.popover.view, "cpu.popover.apps.empty")))
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The next process read")
        f.complete(.processDetail, .processes(ProcessDetail(records: [], memoryRecords: [])!))
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "No processes reported")
        XCTAssertTrue(visible(find(f.popover.view, "cpu.popover.apps.empty")))
    }

    func testTheChartComesFromTheLiveHistory() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        let chart = descendants(f.popover.view).first { $0.accessibilityIdentifier() == "cpu.popover.chart" } as? PopoverChartView
        XCTAssertEqual(chart?.points.map(\.percent), [50], "The CPU reading the runtime keeps")
        XCTAssertEqual(chart?.points.map(\.minutesAgo), [0], "Measured on the history's own clock")
    }

    func testReadingsStopWhenItCloses() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.cpuFast), 0, "The CPU is read while it is open")
        f.complete(.cpuFast, Self.cpu())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The process list is read while it is open")
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        f.popover.detach()
        let before = (f.source(.cpuFast).requests.count, f.source(.processDetail).requests.count)
        f.now = 600
        f.runtime.pulse()
        XCTAssertEqual(before.0, f.source(.cpuFast).requests.count, "Closed: no more CPU reads for the popover")
        XCTAssertEqual(before.1, f.source(.processDetail).requests.count, "Closed: no more process reads")
    }

    func testTrailsBuildWhileOpenAndStartOverWhenReopened() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 10)]))!))
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        XCTAssertEqual(f.trail(0), [10, 12])
        f.now += 2
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.cpuFast), 0)
        f.complete(.cpuFast, Self.cpu())
        XCTAssertEqual(f.trail(0), [10, 12], "A CPU reading alone adds no trail point")
        f.popover.detach()
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 14)]))!))
        XCTAssertEqual(f.trail(0), [14], "Reopening starts the trails over")
    }

    /// #531: a quick reopen shows the last list at once; the runtime keeps its 10 s pace.
    func testAQuickReopenShowsTheLastListAtOnce() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        f.popover.detach()
        f.now += 3
        f.popover.attach()
        XCTAssertEqual(text(f.popover.view, "cpu.popover.app.0.name"), "Safari", "The last list shows at once")
        XCTAssertFalse(visible(find(f.popover.view, "cpu.popover.apps.empty")))
        XCTAssertEqual(f.trail(0), [], "The kept reading adds no trail point; reopening starts the trails over")
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        XCTAssertEqual(f.pending(.processDetail), 0, "No process read starts before its 10 s pace")
        XCTAssertEqual(text(f.popover.view, "cpu.popover.app.0.name"), "Safari", "A CPU reading alone keeps the list")
        f.now = 40 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Mail", 7)]))!))
        XCTAssertEqual(text(f.popover.view, "cpu.popover.app.0.name"), "Mail", "A newer reading replaces it")
        XCTAssertEqual(f.trail(0), [7])
    }

    /// #531: a list more than 20 s old is not shown again.
    func testAnOldListIsNotShownOnReopen() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        f.popover.detach()
        f.now += 21
        f.popover.attach()
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "Measuring…")
        XCTAssertTrue(visible(find(f.popover.view, "cpu.popover.apps.empty")))
    }

    /// #531: the runtime's clock stops during sleep, so a list from before a wake is dropped by the wake itself.
    func testAListFromBeforeSleepIsNotShownOnReopen() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        f.popover.detach()
        f.runtime.wake(epoch: 1)
        f.now += 1
        f.popover.attach()
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "Measuring…")
    }

    /// #531: a list withdrawn while open (a wake) is not brought back by the kept copy.
    func testAListWithdrawnWhileOpenIsNotBroughtBack() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        XCTAssertEqual(text(f.popover.view, "cpu.popover.app.0.name"), "Safari")
        f.now += 1
        f.runtime.wake(epoch: 1)
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "Measuring…")
        XCTAssertTrue(visible(find(f.popover.view, "cpu.popover.apps.empty")))
    }

    /// #531: a reading the wake itself collects is withdrawn with the rest, so it is not kept as a fresh list.
    func testAReadingCollectedDuringAWakeIsNotBroughtBack() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Safari", 12)]))!))
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.cpuFast, Self.cpu())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The next process read")
        f.complete(.processDetail, .processes(ProcessDetail(records: Self.records([("Mail", 7)]))!), pulse: false)
        f.runtime.wake(epoch: 1)
        XCTAssertEqual(text(f.popover.view, "cpu.popover.apps.empty"), "Measuring…")
        XCTAssertTrue(visible(find(f.popover.view, "cpu.popover.apps.empty")))
    }

    private final class CountingUpdates: AppUpdates {
        var automaticallyChecks = true, canCheck = true, updateFound = false
        var live: Set<UInt64> = [], next: UInt64 = 0
        func checkNow() {}
        func observe(_ changed: @escaping () -> Void) -> UInt64 { next += 1; live.insert(next); return next }
        func removeObserver(_ token: UInt64) { live.remove(token) }
    }

    func testClosingStopsFollowingTheUpdater() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let updates = CountingUpdates()
        f.popover.view.actions.updates = { updates }
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1)
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1, "Reopening never adds a second observer")
        f.popover.detach()
        XCTAssertEqual(updates.live, [], "Closing removes the observer")
    }

    func testTheUpdateRowFollowsTheUpdaterWhileOpen() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let updates = UpdatesTests.FakeUpdates()
        f.popover.view.actions.updates = { updates }
        updates.canCheck = false
        f.popover.attach()
        let row = descendants(f.popover.view).first { $0.accessibilityIdentifier() == "cpu.popover.action.updates" } as? NSButton
        XCTAssertEqual(row?.isEnabled, false)
        updates.canCheck = true; updates.updateFound = true
        updates.changed()
        XCTAssertEqual(row?.title, "Update Available…")
        f.popover.detach()
        updates.canCheck = false
        updates.changed()
        XCTAssertEqual(row?.isEnabled, true, "Closed: it no longer follows the updater")
    }
}

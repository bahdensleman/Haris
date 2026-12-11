import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 3 (Issue #350): the memory menu-bar popover in the approved layout.
/// Readings are synthetic; nothing here reads the owner's memory, processes or apps.
final class MemoryPopoverTests: XCTestCase {
    typealias Segment = MemoryPopoverContent.Segment

    static let gib: UInt64 = 1 << 30
    static let mib: UInt64 = 1 << 20

    // MARK: - Content

    /// 16 GB total: 6 app, 2 wired, 1 compressed (9 used), 4 cached files.
    static func memory(level: Int32? = 1, free: Double? = 72, swap: MemorySwap? = MemorySwap(used: 1 << 30, total: 2 << 30),
                       total: UInt64 = 16 << 30) -> ModuleDetail {
        .memory(MemoryDetail(total: total, app: 6 * gib, wired: 2 * gib, compressed: 1 * gib, cached: 4 * gib, used: 9 * gib,
                             swap: swap, pressureLevel: level, freePercent: free.flatMap(FiniteNumber.init))!)
    }

    private func frame(_ source: SourceID, _ kind: DetailKind, _ state: DetailState<ModuleDetail>) -> MonitoringDelivery {
        let sample = DetailSample(kind: kind, state: state, capturedAt: 10, displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!
        return MonitoringDelivery(source: source, acquisitionID: 1, generation: 1, samples: [], details: [sample])!
    }

    private func content(memory: DetailState<ModuleDetail>? = .available(MemoryPopoverTests.memory()), processes: ModuleDetail? = nil,
                         history: [HistoryObservation] = [], now: Double = 1_000, unit: ByteUnit = .binary,
                         trails: [String: [Double]] = [:]) -> MemoryPopoverContent {
        let frames = (memory.map { [frame(.memoryFast, .memory, $0)] } ?? []) + (processes.map { [frame(.processDetail, .processes, .available($0))] } ?? [])
        return MemoryPopoverContent.make(memory: frames, history: history, now: now, unit: unit, trails: trails)
    }

    /// As `content`, with the process frame in any state (nil: no process frame at all).
    private func content(memory: DetailState<ModuleDetail>? = .available(MemoryPopoverTests.memory()),
                         processState: DetailState<ModuleDetail>?) -> MemoryPopoverContent {
        let frames = (memory.map { [frame(.memoryFast, .memory, $0)] } ?? []) + (processState.map { [frame(.processDetail, .processes, $0)] } ?? [])
        return MemoryPopoverContent.make(memory: frames, history: [], now: 1_000, unit: .binary, trails: [:])
    }

    private static func size(_ bytes: UInt64, _ unit: ByteUnit = .binary) -> String { SystemInfo.format(bytes, style: unit.countStyle) }

    /// Resident-memory records: name, resident bytes and an optional pid.
    private static func records(_ list: [(String, UInt64, Int32?)]) -> [ProcessRecord] {
        list.map { ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber(0)!, rssBytes: $0.1, pid: $0.2)! }
    }
    private static func processes(_ list: [(String, UInt64, Int32?)]) -> ModuleDetail {
        .processes(ProcessDetail(records: [], memoryRecords: records(list))!)
    }

    func testTheHeaderShowsThePressureStateAndPercent() {
        let c = content()
        XCTAssertEqual(c.word, "Normal")
        XCTAssertEqual(c.level, .normal)
        XCTAssertEqual(c.pressure, "28%", "The pressure % is 100 minus the free level macOS reports")
        let cases: [(Int32?, String, MemoryPopoverContent.Level)] = [(1, "Normal", .normal), (2, "Warning", .warning), (4, "Critical", .critical),
                                                                     (7, "Level 7", .other), (nil, "–", .unknown)]
        for (level, word, kind) in cases {
            let c = content(memory: .available(Self.memory(level: level)))
            XCTAssertEqual(c.word, word, "level \(String(describing: level))")
            XCTAssertEqual(c.level, kind, "level \(String(describing: level))")
        }
        XCTAssertEqual(content(memory: .available(Self.memory(free: 0))).pressure, "100%")
        XCTAssertEqual(content(memory: .available(Self.memory(free: 100))).pressure, "0%")
    }

    func testMissingValuesAreLeftOutAndAnOldReadingSaysSo() {
        let noFree = content(memory: .available(Self.memory(free: nil)))
        XCTAssertEqual(noFree.pressure, "–", "No free level, no pressure %: never estimated")
        XCTAssertEqual(noFree.word, "Normal", "The state macOS reports still shows")
        let old = content(memory: .stale(Self.memory()))
        XCTAssertEqual(old.word, "Normal · out of date", "An old reading is never shown as current")
        XCTAssertEqual(old.pressure, "28%")
        XCTAssertEqual(content(memory: .measuring).word, "Measuring…")
        for none in [content(memory: nil), content(memory: .unavailable(.unsupported))] {
            XCTAssertEqual(none.pressure, "–")
            XCTAssertEqual(none.level, .unknown)
            XCTAssertEqual(none.usedTotal, "")
            XCTAssertEqual(none.breakdown, [])
            XCTAssertEqual(none.swap, "")
        }
    }

    func testTheHeaderSaysWhenTheReadingIsAwaitedOrNotAvailable() {
        let waiting = content(memory: nil)
        XCTAssertEqual(waiting.word, "Measuring…", "No memory sample yet (first open, or just withdrawn): still measuring")
        XCTAssertEqual(waiting.level, .unknown)
        XCTAssertEqual(waiting.pressure, "–")
        let measuring = content(memory: .measuring)
        XCTAssertEqual(measuring.word, "Measuring…")
        XCTAssertEqual(measuring.level, .unknown)
        XCTAssertEqual(measuring.pressure, "–")
        let failed = content(memory: .unavailable(.unsupported))
        XCTAssertEqual(failed.word, "Not available", "A failed reading says so instead of an empty header")
        XCTAssertEqual(failed.level, .unknown)
        XCTAssertEqual(failed.pressure, "–")
        XCTAssertEqual(content().word, "Normal", "An accepted reading is unchanged")
        XCTAssertEqual(content(memory: .stale(Self.memory())).word, "Normal · out of date")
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
        let nameless = content(processState: .available(Self.processes([(" \n", 3 * Self.gib, 11)])))
        XCTAssertEqual(nameless.apps, [])
        XCTAssertEqual(nameless.appsStatus, "No processes reported", "Only unprintable names: no usable rows")
        let cpuOnly = ModuleDetail.processes(ProcessDetail(records: [ProcessRecord(rawExecutableName: "Safari", cpuPercent: FiniteNumber(40)!)!])!)
        XCTAssertEqual(content(processState: .available(cpuOnly)).appsStatus, "No processes reported",
                       "CPU rows are not memory rows")
        XCTAssertEqual(content(processState: .available(Self.processes([("Safari", 3 * Self.gib, 11)]))).apps.map(\.name), ["Safari"],
                       "With rows, the rows show")
    }

    func testUsedAndTotalFollowTheChosenMemoryUnit() {
        let binary = content(unit: .binary).usedTotal
        let decimal = content(unit: .decimal).usedTotal
        XCTAssertEqual(binary, "\(Self.size(9 * Self.gib)) used · \(Self.size(16 * Self.gib)) total")
        XCTAssertEqual(binary, "9 GB used · 16 GB total", "Binary, like Activity Monitor, is the default")
        XCTAssertEqual(decimal, "\(Self.size(9 * Self.gib, .decimal)) used · \(Self.size(16 * Self.gib, .decimal)) total")
        XCTAssertNotEqual(binary, decimal)
    }

    func testTheBreakdownSplitsTheTotalIntoNamedSegments() {
        XCTAssertEqual(content().breakdown, [
            Segment(name: "App", value: Self.size(6 * Self.gib), fraction: 0.375),
            Segment(name: "Wired", value: Self.size(2 * Self.gib), fraction: 0.125),
            Segment(name: "Compressed", value: Self.size(1 * Self.gib), fraction: 0.0625),
            Segment(name: "Cached files", value: Self.size(4 * Self.gib), fraction: 0.25)])
        XCTAssertEqual(content(unit: .decimal).breakdown.map(\.value),
                       [6, 2, 1, 4].map { Self.size($0 * Self.gib, .decimal) }, "Sizes in the chosen unit")
    }

    func testTheSwapLineIsHiddenWithoutASwapReading() {
        XCTAssertEqual(content().swap, "Swap used: \(Self.size(Self.gib)) of \(Self.size(2 * Self.gib))")
        XCTAssertEqual(content(memory: .available(Self.memory(swap: MemorySwap(used: 0, total: 0)))).swap, "Swap used: 0 MB",
                       "No swap file: 0 MB, as the text menu says")
        XCTAssertEqual(content(memory: .available(Self.memory(swap: nil))).swap, "", "No swap reading: hidden")
    }

    func testTheTopFiveAppsShowTheirResidentSize() {
        let detail = Self.processes([("Safari", 3 * Self.gib, 11), ("Xcode", 5 * Self.gib, 12), (" \n", 9 * Self.gib, 13),
                                     ("Mail", 512 * Self.mib, 14), ("Music", 256 * Self.mib, 15)])
        let c = content(processes: detail)
        XCTAssertEqual(c.apps.map(\.name), ["Xcode", "Safari", "Mail", "Music"], "Largest first; a nameless process is left out")
        XCTAssertEqual(c.apps.map(\.value), [5 * Self.gib, 3 * Self.gib, 512 * Self.mib, 256 * Self.mib].map { Self.size($0) })
        XCTAssertEqual(content(processes: detail, unit: .decimal).apps.first?.value, Self.size(5 * Self.gib, .decimal))
        XCTAssertEqual(c.apps.map(\.trail), [[], [], [], []], "No trail before readings taken while open")
        XCTAssertEqual(content().apps, [], "No process reading, no rows")
        let cpuOnly = ModuleDetail.processes(ProcessDetail(records: [ProcessRecord(rawExecutableName: "Safari", cpuPercent: FiniteNumber(40)!)!])!)
        XCTAssertEqual(content(processes: cpuOnly).apps, [], "The CPU ranking is not a memory ranking")
    }

    private func shown(_ trails: [String: [Double]], _ list: [(String, UInt64, Int32?)]) -> [[Double]] {
        content(processes: Self.processes(list), trails: trails).apps.map(\.trail)
    }

    func testTrailsGrowPerProcessAndDropThoseThatLeave() {
        let r1: [(String, UInt64, Int32?)] = [("Xcode", 500, 2), ("Safari", 100, 1)]
        let t1 = MemoryPopoverContent.trails([:], records: Self.records(r1))
        XCTAssertEqual(shown(t1, r1), [[500], [100]], "Each trail holds resident bytes")
        let r2: [(String, UInt64, Int32?)] = [("Xcode", 600, 2), ("Music", 50, 3)]
        let t2 = MemoryPopoverContent.trails(t1, records: Self.records(r2))
        XCTAssertEqual(shown(t2, r2), [[500, 600], [50]])
        XCTAssertEqual(t2.count, 2, "A process that left the list loses its trail")
        var long: [String: [Double]] = [:]
        let one = { (value: UInt64) -> [(String, UInt64, Int32?)] in [("Xcode", value, 2)] }
        for value in 1...25 { long = MemoryPopoverContent.trails(long, records: Self.records(one(UInt64(value)))) }
        XCTAssertEqual(shown(long, one(25)), [(6...25).map(Double.init)], "Only the newest readings are kept")
        XCTAssertEqual(MemoryPopoverContent.trailLength, 20)
    }

    func testEachTrailFollowsOneProcessEvenWhenNamesRepeat() {
        let before: [(String, UInt64, Int32?)] = [("helper", 400, 7), ("helper", 300, 8)]
        let after: [(String, UInt64, Int32?)] = [("helper", 900, 8), ("helper", 100, 7)]
        let trails = MemoryPopoverContent.trails(MemoryPopoverContent.trails([:], records: Self.records(before)), records: Self.records(after))
        XCTAssertEqual(shown(trails, after), [[300, 900], [400, 100]], "Two helpers swapping places keep their own lines")
        let reused: [(String, UInt64, Int32?)] = [("Mail", 200, 1)]
        let first = MemoryPopoverContent.trails([:], records: Self.records([("Safari", 1_000, 1)]))
        XCTAssertEqual(shown(MemoryPopoverContent.trails(first, records: Self.records(reused)), reused), [[200]],
                       "A pid now running another program starts over")
        let anonymous: [(String, UInt64, Int32?)] = [("helper", 400, nil), ("helper", 300, nil)]
        XCTAssertEqual(MemoryPopoverContent.trails([:], records: Self.records(anonymous)), [:], "Repeated names without pids cannot be told apart")
        let single: [(String, UInt64, Int32?)] = [("Safari", 100, nil)]
        XCTAssertEqual(shown(MemoryPopoverContent.trails([:], records: Self.records(single)), single), [[100]],
                       "A name seen once is followed without a pid")
    }

    func testTheChartKeepsTheLastFiveMinutesAndBreaksAtGaps() {
        let id = MetricCatalog.standard.resolve("memory.pressure")!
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
        XCTAssertEqual(MemoryPopoverContent.chartMinutes, 5)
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

    /// Hand-built content, so the view tests do not depend on `make`.
    private func full() -> MemoryPopoverContent {
        var c = MemoryPopoverContent()
        c.word = "Normal"; c.level = .normal; c.pressure = "28%"
        c.chart = [.init(minutesAgo: 2, percent: 20, segment: 0), .init(minutesAgo: 0, percent: 28, segment: 0)]
        c.usedTotal = "9 GB used · 16 GB total"
        c.breakdown = [Segment(name: "App", value: "6 GB", fraction: 0.375), Segment(name: "Wired", value: "2 GB", fraction: 0.125),
                       Segment(name: "Compressed", value: "1 GB", fraction: 0.0625), Segment(name: "Cached files", value: "4 GB", fraction: 0.25)]
        c.swap = "Swap used: 1 GB of 2 GB"
        c.apps = [.init(name: "Xcode", value: "5 GB", trail: [4, 5]), .init(name: "Safari", value: "3 GB", trail: [])]
        return c
    }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = MemoryPopoverView(version: "1.2.0")
        let c = full()
        view.render(c)
        XCTAssertEqual(text(view, "memory.popover.word"), "Normal")
        XCTAssertEqual(text(view, "memory.popover.pressure"), "28%")
        XCTAssertEqual(text(view, "memory.popover.chart.caption"), "Last 5 minutes")
        XCTAssertEqual(text(view, "memory.popover.usedTotal"), "9 GB used · 16 GB total")
        XCTAssertEqual((find(view, "memory.popover.breakdown") as? MemoryBreakdownBarView)?.segments, c.breakdown)
        let legend = find(view, "memory.popover.breakdown.legend").map { descendants($0).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ") } ?? ""
        for segment in c.breakdown {
            XCTAssertTrue(legend.contains(segment.name) && legend.contains(segment.value), "The legend names \(segment.name) with its size")
        }
        XCTAssertEqual(text(view, "memory.popover.swap"), "Swap used: 1 GB of 2 GB")
        XCTAssertEqual(text(view, "memory.popover.apps.title"), "Top memory")
        XCTAssertEqual((0..<2).map { text(view, "memory.popover.app.\($0).name") }, ["Xcode", "Safari"])
        XCTAssertEqual((0..<2).map { text(view, "memory.popover.app.\($0).value") }, ["5 GB", "3 GB"])
        XCTAssertEqual((find(view, "memory.popover.app.0.trail") as? CPUTrailView)?.values, [4, 5])
        XCTAssertFalse(visible(find(view, "memory.popover.app.2.name")), "Only the apps there are")
        XCTAssertEqual(text(view, "memory.popover.apps.note"), "Resident size, not Activity Monitor's footprint")
        XCTAssertEqual(text(view, "memory.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "memory.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Overview", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: header, chart, used/total, bar, swap, apps, note, actions, version.
        view.layoutSubtreeIfNeeded()
        let order = ["memory.popover.word", "memory.popover.chart", "memory.popover.usedTotal", "memory.popover.breakdown", "memory.popover.swap",
                     "memory.popover.apps.title", "memory.popover.apps.note", "memory.popover.action.open", "memory.popover.version"]
        let tops = order.compactMap { id in find(view, id).map { $0.convert($0.bounds, to: view).minY } }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
    }

    private func symbolData(_ image: NSImage?) -> Data? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [.black]))
        return image?.withSymbolConfiguration(configuration)?.tiffRepresentation
    }

    func testTheStateColourAndIconFollowThePressureLevel() {
        let view = MemoryPopoverView(version: "1.2.0")
        let word = find(view, "memory.popover.word") as? NSTextField
        let chart = find(view, "memory.popover.chart") as? PopoverChartView
        let icon = find(view, "memory.popover.icon") as? NSImageView
        XCTAssertEqual(chart?.scale, 0...100, "A fixed 0–100 axis")
        XCTAssertEqual(chart?.minutes, MemoryPopoverContent.chartMinutes)
        // The same symbols and tints as the Overview memory card.
        let cases: [(MemoryPopoverContent.Level, NSColor, String)] = [
            (.normal, .systemGreen, "checkmark.circle"), (.warning, .systemOrange, "exclamationmark.triangle"),
            (.critical, .systemRed, "exclamationmark.octagon"), (.other, .secondaryLabelColor, "circle.dashed"),
            (.unknown, .secondaryLabelColor, "circle.dashed")]
        for (level, color, symbol) in cases {
            var c = full(); c.level = level
            view.render(c)
            XCTAssertEqual(word?.textColor, color, "\(level): word colour")
            XCTAssertEqual(chart?.color, color, "\(level): chart colour")
            XCTAssertEqual(icon?.contentTintColor, color, "\(level): icon tint")
            XCTAssertNotNil(icon?.image)
            XCTAssertEqual(symbolData(icon?.image), symbolData(NSImage(systemSymbolName: symbol, accessibilityDescription: nil)), "\(level): \(symbol)")
        }
        let c = full()
        view.render(c)
        XCTAssertEqual(chart?.points, c.chart)
    }

    func testEmptyPartsAreHiddenOrSayWhy() {
        let view = MemoryPopoverView(version: "1.2.0")
        var c = full(); c.swap = ""; c.apps = []
        view.render(c)
        XCTAssertFalse(visible(find(view, "memory.popover.swap")), "No swap reading: hidden")
        XCTAssertFalse(visible(find(view, "memory.popover.app.0.name")), "No app rows without a process reading")
        XCTAssertEqual(text(view, "memory.popover.apps.empty"), "Measuring…")
        XCTAssertTrue(visible(find(view, "memory.popover.apps.empty")))
        view.render(full())
        XCTAssertTrue(visible(find(view, "memory.popover.swap")))
        XCTAssertFalse(visible(find(view, "memory.popover.apps.empty")))
        XCTAssertTrue(visible(find(view, "memory.popover.app.1.name")))
        var failed = full(); failed.apps = []; failed.appsStatus = "Not available"
        view.render(failed)
        XCTAssertEqual(text(view, "memory.popover.apps.empty"), "Not available", "The list says why it has no rows")
        XCTAssertTrue(visible(find(view, "memory.popover.apps.empty")))
        var none = full(); none.apps = []; none.appsStatus = "No processes reported"
        view.render(none)
        XCTAssertEqual(text(view, "memory.popover.apps.empty"), "No processes reported")
        var rows = full(); rows.appsStatus = "Not available"
        view.render(rows)
        XCTAssertFalse(visible(find(view, "memory.popover.apps.empty")), "With rows, the status line is hidden")
        XCTAssertTrue(visible(find(view, "memory.popover.app.0.name")))
        view.render(MemoryPopoverContent())
        XCTAssertTrue(visible(find(view, "memory.popover.action.quit")), "The actions stay without a reading")
        XCTAssertEqual(text(view, "memory.popover.pressure"), "–")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = MemoryPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = PopoverActions(openPage: { done.append("page \($0)") }, openSettings: { done.append("settings") },
                                      quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "memory.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "page overview", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "memory.popover.summary") as? PopoverParts.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "page overview"], "The header, chart, breakdown and apps open the Overview")
    }

    func testTheUpdateRowFollowsTheUpdater() {
        let view = MemoryPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        view.actions.updates = { updates }
        let row = find(view, "memory.popover.action.updates") as? NSButton
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual(row?.title, "Update Available…")
        updates.canCheck = false
        view.refreshUpdateRow()
        XCTAssertEqual(row?.isEnabled, false, "Waits while a check is under way")
    }

    // MARK: - Controller

    /// A settings owner with only the memory unit set; it never touches real preferences.
    private final class UnitCommands: TopbarCommands {
        var snapshot: TopbarSnapshot
        init(memory: ByteUnit) {
            var schema = PreferencesSchema(); schema.memoryUnit = memory.rawValue
            snapshot = TopbarSnapshot(schema: schema, revision: 0, rates: [:])
        }
        func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64? { 1 }
        func removeObserver(_ token: UInt64) {}
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {}
    }

    private final class Fixture {
        var now: Double = 30
        var commands: (any TopbarCommands)?
        /// The runtime pulses only while something is subscribed, so these count its subscribers' lifetime.
        var pulsesStarted = 0, pulsesStopped = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { [unowned self] _ in self.pulsesStarted += 1; return { self.pulsesStopped += 1 } },
                                                 clock: { self.now })
        var popover: MemoryPopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = MemoryPopoverController(runtime: runtime, commands: { [unowned self] in self.commands }, version: "1.2.0")
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func pending(_ id: SourceID) -> Int { source(id).requests.indices.filter { !source(id).finished.contains($0) }.count }
        /// Finishes every pending read of `id`; each requested number is 50.
        func complete(_ id: SourceID, _ detail: ModuleDetail?) {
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
            runtime.pulse()
        }
        func view(_ id: String) -> NSView? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(popover.view).first { $0.accessibilityIdentifier() == id }
        }
        func text(_ id: String) -> String? { (view(id) as? NSTextField)?.stringValue }
        func trail(_ row: Int) -> [Double]? { (view("memory.popover.app.\(row).trail") as? CPUTrailView)?.values }
    }

    private static func top(_ list: [(String, UInt64, Int32?)]) -> ModuleDetail { processes(list) }

    func testOpenReadsTheMemoryAndTheProcessesAndShowsThem() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.memoryFast), 0, "The memory is read")
        f.complete(.memoryFast, Self.memory())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The top processes are read")
        XCTAssertEqual(f.pending(.cpuFast), 0, "The popover asks for no CPU reading of its own")
        f.complete(.processDetail, Self.top([("Safari", 3 * Self.gib, 11)]))
        XCTAssertEqual(f.text("memory.popover.word"), "Normal")
        XCTAssertEqual(f.text("memory.popover.pressure"), "28%")
        XCTAssertEqual(f.text("memory.popover.usedTotal"), "9 GB used · 16 GB total")
        XCTAssertEqual(f.text("memory.popover.app.0.name"), "Safari")
        XCTAssertEqual(f.text("memory.popover.app.0.value"), Self.size(3 * Self.gib))
    }

    func testTheHeaderSaysMeasuringUntilTheFirstReadingAndNotAvailableWhenItFails() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.memoryFast), 0, "The memory is being read")
        XCTAssertEqual(f.text("memory.popover.word"), "Measuring…", "Before any reading completes, the header says it is measuring")
        XCTAssertEqual(f.text("memory.popover.pressure"), "–")
        f.complete(.memoryFast, nil)
        XCTAssertEqual(f.text("memory.popover.word"), "Not available", "A failed reading says so")
        XCTAssertEqual(f.text("memory.popover.pressure"), "–")
    }

    func testTheAppsListSaysWhenTheProcessReadFailsOrReportsNothing() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The top processes are read")
        XCTAssertEqual(f.text("memory.popover.apps.empty"), "Measuring…", "While the process list is read")
        f.complete(.processDetail, nil)
        XCTAssertEqual(f.text("memory.popover.apps.empty"), "Not available", "A failed process read never says Measuring… for ever")
        XCTAssertEqual(f.view("memory.popover.apps.empty")?.isHidden, false)
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The next process read")
        f.complete(.processDetail, .processes(ProcessDetail(records: [], memoryRecords: [])!))
        XCTAssertEqual(f.text("memory.popover.apps.empty"), "No processes reported")
        XCTAssertEqual(f.view("memory.popover.apps.empty")?.isHidden, false)
    }

    func testTheChartComesFromTheLivePressureHistory() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        let chart = f.view("memory.popover.chart") as? PopoverChartView
        XCTAssertEqual(chart?.points.map(\.percent), [50], "The memory.pressure reading the runtime keeps")
        XCTAssertEqual(chart?.points.map(\.minutesAgo), [0], "Measured on the history's own clock")
    }

    func testTheMemoryUnitComesFromTheSettings() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.commands = UnitCommands(memory: .decimal)
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        XCTAssertEqual(f.text("memory.popover.usedTotal"), "\(Self.size(9 * Self.gib, .decimal)) used · \(Self.size(16 * Self.gib, .decimal)) total")
    }

    func testReadingsStopWhenItCloses() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.memoryFast), 0, "The memory is read while it is open")
        f.complete(.memoryFast, Self.memory())
        XCTAssertGreaterThan(f.pending(.processDetail), 0, "The process list is read while it is open")
        f.complete(.processDetail, Self.top([("Safari", 3 * Self.gib, 11)]))
        f.popover.detach()
        let before = (f.source(.memoryFast).requests.count, f.source(.processDetail).requests.count)
        f.now = 600
        f.runtime.pulse()
        XCTAssertEqual(before.0, f.source(.memoryFast).requests.count, "Closed: no more memory reads for the popover")
        XCTAssertEqual(before.1, f.source(.processDetail).requests.count, "Closed: no more process reads")
    }

    func testClosingLeavesNoSubscriptionBehind() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        for open in 1...3 {
            f.popover.attach()
            XCTAssertEqual(f.pulsesStarted, open, "The popover is the only subscriber, so opening starts the runtime's pulse")
            f.runtime.pulse()
            f.complete(.memoryFast, Self.memory())
            f.complete(.processDetail, Self.top([("Safari", 3 * Self.gib, 11)]))
            f.popover.detach()
            XCTAssertEqual(f.pulsesStopped, open, "Closing leaves neither of its subscriptions behind, so the pulse stops")
        }
    }

    func testTrailsBuildWhileOpenAndStartOverWhenReopened() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        f.complete(.processDetail, Self.top([("Safari", 100, 11)]))
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        f.complete(.processDetail, Self.top([("Safari", 120, 11)]))
        XCTAssertEqual(f.trail(0), [100, 120])
        f.now += 2
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.memoryFast), 0)
        f.complete(.memoryFast, Self.memory())
        XCTAssertEqual(f.trail(0), [100, 120], "A memory reading alone adds no trail point")
        f.popover.detach()
        f.now += 10 // Issue #429: the process list is read every 10 s
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        f.complete(.processDetail, Self.top([("Safari", 140, 11)]))
        XCTAssertEqual(f.trail(0), [140], "Reopening starts the trails over")
    }

    /// #531: a quick reopen shows the last list at once; the runtime keeps its 10 s pace.
    func testAQuickReopenShowsTheLastListAtOnce() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        f.complete(.processDetail, Self.top([("Safari", 100, 11)]))
        f.popover.detach()
        f.now += 3
        f.popover.attach()
        XCTAssertEqual(f.text("memory.popover.app.0.name"), "Safari", "The last list shows at once")
        XCTAssertEqual(f.view("memory.popover.apps.empty")?.isHidden, true)
        XCTAssertEqual(f.trail(0), [], "The kept reading adds no trail point; reopening starts the trails over")
        f.runtime.pulse()
        XCTAssertEqual(f.pending(.processDetail), 0, "No process read starts before its 10 s pace")
        f.now = 40 // Issue #429: the process list is read every 10 s
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        f.complete(.processDetail, Self.top([("Mail", 120, 12)]))
        XCTAssertEqual(f.text("memory.popover.app.0.name"), "Mail", "A newer reading replaces it")
        XCTAssertEqual(f.trail(0), [120])
    }

    /// #531: the runtime's clock stops during sleep, so a list from before a wake is dropped by the wake itself.
    func testAListFromBeforeSleepIsNotShownOnReopen() {
        let f = Fixture(); defer { f.popover.detach(); f.runtime.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.memoryFast, Self.memory())
        f.complete(.processDetail, Self.top([("Safari", 100, 11)]))
        f.popover.detach()
        f.runtime.wake(epoch: 1)
        f.now += 1
        f.popover.attach()
        XCTAssertEqual(f.text("memory.popover.apps.empty"), "Measuring…")
        XCTAssertEqual(f.view("memory.popover.apps.empty")?.isHidden, false)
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
        let row = f.view("memory.popover.action.updates") as? NSButton
        XCTAssertEqual(row?.isEnabled, false)
        updates.canCheck = true; updates.updateFound = true
        updates.changed()
        XCTAssertEqual(row?.title, "Update Available…")
        f.popover.detach()
        updates.canCheck = false
        updates.changed()
        XCTAssertEqual(row?.isEnabled, true, "Closed: it no longer follows the updater")
    }

    func testALeftClickOnTheRAMItemOpensThePopoverAndARightClickTheMenu() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        var shown: [NSView] = [], menus: [NSMenu] = []
        var ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
        ui.popover = StatusPopoverHost(show: { shown.append($0) }, close: {}, showMenu: { menus.append($0) })
        let item = ModuleController(module: RAMModule(driver: f.runtime), runtime: f.runtime, ui: ui, popover: f.popover)
        defer { item.shutdown() }
        item.statusClicked(rightClick: false)
        XCTAssertTrue(shown.last === f.popover.view)
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.memoryFast), 0, "Opening starts the popover's memory reading")
        f.complete(.memoryFast, Self.memory())
        XCTAssertEqual(f.text("memory.popover.word"), "Normal", "The drawn popover, not the text menu")
        item.statusClicked(rightClick: true)
        XCTAssertEqual(menus.count, 1, "A right-click still opens the menu")
        XCTAssertFalse(item.isPopoverShown)
    }
}

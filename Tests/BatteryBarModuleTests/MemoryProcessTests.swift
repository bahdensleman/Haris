import AppKit
import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

// Issue254 / Phase 1.3: synthetic views, clock, sources, preferences and opener.
// No windows, real ps, NSWorkspace, owner settings, or accessibility-label checks.
final class MemoryProcessTests: XCTestCase {
    private static let wall = Date(timeIntervalSince1970: 1_000)
    private static let explanation = "RSS includes shared memory; rows overlap."
    private static let rssInfo = "RSS is resident memory, not Activity Monitor's Memory column. Shared memory counts in each process, so rows don't add up to the total."
    private let ranked: [(String, UInt64)] = [("Twin", 5 << 30), ("Worker", 4 << 30), ("عامل 🧪 処理", 3 << 30), ("Twin", 2 << 30), ("Idle", 1 << 30)]

    private final class Fixture {
        var now = 10.0
        var queued: [() -> Void] = []
        var opens = 0
        var openSucceeds = true
        let sources = SourceID.allCases.map(FakeSource.init)
        let store = PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema()))
        lazy var service = MonitoringService(sources: sources, clock: { [unowned self] in now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in {} }, clock: { [unowned self] in now })
        lazy var owner = TopbarController(store: store, runtime: runtime, projectVisibility: { _ in })
        lazy var controller = OverviewController(runtime: runtime, clock: { [unowned self] in now },
            deliverOnMain: { [unowned self] in queued.append($0) }, temperatureCommands: { [unowned self] in owner },
            openActivityMonitor: { [unowned self] in opens += 1; return openSucceeds })
        init() {
            try! store.open()
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
        }
        func start() { controller.attach(); flush() }
        func flush() { while !queued.isEmpty { let work = queued; queued.removeAll(); work.forEach { $0() } } }
        func choose(_ unit: ByteUnit) throws {
            try owner.setMemoryUnit(unit, expectedRevision: owner.snapshot.revision); flush()
        }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func cleanup() { controller.detach(); owner.shutdown(); runtime.shutdown(); flush() }
    }
    private func card(_ root: NSView) -> NSView? { ovFind(root, "overview.card.memory") }
    private func fields(_ root: NSView) -> [NSTextField] {
        card(root).map { ovAll($0).compactMap { $0 as? NSTextField }.filter(ovShown) } ?? []
    }
    private func texts(_ root: NSView) -> [String] { fields(root).map(\.stringValue) }
    private struct Row {
        let name: NSTextField
        let value: NSTextField
    }
    private func rows(_ root: NSView) -> [Row] {
        guard let card = card(root) else { return [] }
        return fields(root).compactMap { value in
            guard !["overview.memory.used", "overview.memory.swap"].contains(value.accessibilityIdentifier()),
                  value.stringValue.range(of: #"^\d+(?:[.,]\d+)? (?:[KMGTPE]i?)?B$"#, options: .regularExpression) != nil else { return nil }
            var ancestor = value.superview
            while let row = ancestor, row !== card {
                let labels = ovAll(row).compactMap { $0 as? NSTextField }.filter(ovShown)
                if labels.count == 2, let name = labels.first(where: { $0 !== value }), !name.stringValue.isEmpty {
                    return Row(name: name, value: value)
                }
                ancestor = row.superview
            }
            return nil
        }
    }
    private func button(_ root: NSView, _ title: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton {
        try XCTUnwrap(card(root).flatMap { ovAll($0).compactMap { $0 as? NSButton }.first { ovShown($0) && $0.title == title } },
                      "Missing Memory button: \(title)", file: file, line: line)
    }
    private func activityMonitor(_ root: NSView, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton {
        let control = try XCTUnwrap(card(root).flatMap { ovFind($0, "overview.memory.openActivityMonitor") as? NSButton },
                                   "Missing Memory Activity Monitor control", file: file, line: line)
        XCTAssertTrue(ovShown(control), "Activity Monitor control is visible", file: file, line: line)
        return control
    }
    private func press(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(button.isEnabled, "Memory button must be enabled", file: file, line: line)
        let target = try XCTUnwrap(button.target as? NSObject, "Memory button needs an action target", file: file, line: line)
        let action = try XCTUnwrap(button.action, "Memory button needs an action", file: file, line: line)
        _ = target.perform(action, with: button)
    }
    private func assertRows(_ root: NSView, _ names: [String], _ values: [String], _ reason: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(rows(root).map { $0.name.stringValue }, names, "\(reason): RSS names/order", file: file, line: line)
        XCTAssertEqual(rows(root).map { $0.value.stringValue }, values, "\(reason): RSS values in selected memory unit", file: file, line: line)
    }
    private func unavailable(_ root: NSView, _ reason: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(rows(root).isEmpty, "\(reason): obsolete RSS rows must disappear", file: file, line: line)
        XCTAssertTrue(texts(root).contains("Not available right now"), "\(reason): show Not available right now", file: file, line: line)
    }
    private func badges(_ root: NSView, _ pressure: String, _ swap: String, _ reason: String,
                        file: StaticString = #filePath, line: UInt = #line) {
        let status = pressure == "Not available" ? "Pressure not available" : pressure + " pressure"
        XCTAssertTrue(texts(root).contains(status), "\(reason): pressure status", file: file, line: line)
        XCTAssertEqual(ovText(root, "overview.memory.swap"), swap, "\(reason): swap value", file: file, line: line)
        XCTAssertTrue(texts(root).contains("Swap"), "\(reason): separate Swap label", file: file, line: line)
    }
    private func cpu(at: Double = 10, id: UInt64 = 1, generation: UInt64 = 0) -> MonitoringDelivery {
        let sample = MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
            state: .available(FiniteNumber(25)!), capturedAt: at, displayTime: Self.wall)!
        let payload = CPUDetail(userPercent: FiniteNumber(25)!, systemPercent: FiniteNumber(0)!, idlePercent: FiniteNumber(75)!,
            loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!
        let detail = DetailSample(kind: .cpu, state: .available(.cpu(payload)), capturedAt: at, displayTime: Self.wall, completeness: .complete)!
        return MonitoringDelivery(source: .cpuFast, acquisitionID: id, generation: generation, samples: [sample], details: [detail])!
    }
    private func payload(_ values: [(String, UInt64)]? = nil) -> ModuleDetail {
        let memory = (values ?? ranked).map { ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber(1)!, rssBytes: $0.1)! }
        let cpu = [ProcessRecord(rawExecutableName: "CPU-only leader", cpuPercent: FiniteNumber(240)!, rssBytes: 1024)!]
        return .processes(ProcessDetail(records: cpu, memoryRecords: memory)!)
    }
    private func processes(_ values: [(String, UInt64)]? = nil, at: Double = 10, id: UInt64 = 1,
                           generation: UInt64 = 0, state: DetailState<ModuleDetail>? = nil, partial: Bool = false) -> MonitoringDelivery {
        let detail = DetailSample(kind: .processes, state: state ?? .available(payload(values)), capturedAt: at,
            displayTime: Self.wall, completeness: partial ? .partial : .complete)!
        return MonitoringDelivery(source: .processDetail, acquisitionID: id, generation: generation, samples: [], details: [detail])!
    }
    private func memory(pressure: Int32? = 1, swap: UInt64? = 1 << 30, at: Double = 10, id: UInt64 = 1,
                        state: DetailState<ModuleDetail>? = nil, partial: Bool = false, includeDetail: Bool = true) -> MonitoringDelivery {
        let detail = MemoryDetail(total: 8 << 30, app: 2 << 30, wired: 1 << 30, compressed: 1 << 30, cached: 0, used: 4 << 30,
            swap: swap.flatMap { MemorySwap(used: $0, total: 8 << 30) }, pressureLevel: pressure, freePercent: FiniteNumber(50))!
        let sample = DetailSample(kind: .memory, state: state ?? .available(.memory(detail)), capturedAt: at,
            displayTime: Self.wall, completeness: partial ? .partial : .complete)!
        // The memory.fast shape: used and total bytes, and the pressure % (100 minus the 50 % free level).
        let samples = [("memory.used", Double(4 << 30), MetricUnit.bytes), ("memory.total", Double(8 << 30), .bytes), ("memory.pressure", 50, .percent)].map {
            MetricSample(id: MetricCatalog.standard.resolve($0.0)!, unit: $0.2, state: .available(FiniteNumber($0.1)!), capturedAt: at, displayTime: Self.wall)!
        }
        return MonitoringDelivery(source: .memoryFast, acquisitionID: id, generation: 0, samples: samples, details: includeDetail ? [sample] : [])!
    }
    private func show(_ f: Fixture, _ values: [(String, UInt64)]? = nil) {
        f.controller.receive(category: .ram, frames: [memory()])
        f.controller.receive(category: .cpu, frames: [cpu(), processes(values)]); f.flush()
    }
    private func complete(_ f: Fixture, _ frame: MonitoringDelivery, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.source(frame.source).terminals.first?(MonitoringResult(samples: frame.samples, details: frame.details)!),
                       true, "Synthetic complete \(frame.source) result must be accepted", file: file, line: line)
    }

    func testPressureLevelsMissingAndUnknownAreHonest() {
        for (level, label) in [(Int32(1), "Normal"), (2, "Warning"), (4, "Critical"), (nil, "Not available"), (3, "Not available"), (7, "Not available")] as [(Int32?, String)] {
            let f = Fixture(); defer { f.cleanup() }; f.start()
            f.controller.receive(category: .ram, frames: [memory(pressure: level)]); f.flush()
            badges(f.controller.view, label, "1 GB", "pressure \(String(describing: level))")
        }
    }
    func testSwapZeroMissingAndTwoUnitsStayDistinct() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        for (unit, positive) in [(ByteUnit.binary, "1 GB"), (.decimal, "1.07 GB")] {
            try f.choose(unit)
            for (id, amount) in [UInt64(1 << 30), 0, nil].enumerated() {
                f.controller.receive(category: .ram, frames: [memory(swap: amount, id: UInt64(id + (unit == .binary ? 1 : 4)))]); f.flush()
                if amount == 0 {
                    XCTAssertTrue(texts(f.controller.view).contains("Normal pressure"))
                    let zeros = ["0 MB", "0 KB", "0 B", "0 GB", Fmt.bytes(0, unit: unit)]
                    let actual = [ovText(f.controller.view, "overview.memory.swap")].compactMap { $0 }
                    XCTAssertTrue(actual.count == 1 && zeros.contains(actual[0]), "\(unit): zero swap is a valid zero, never unavailable")
                } else {
                    badges(f.controller.view, "Normal", amount == nil ? "Not available" : positive, "\(unit) swap \(String(describing: amount))")
                }
            }
        }
    }
    func testMemoryBadgesUseOwnFreshnessAndMissingDetailCannotBorrowProcesses() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        badges(f.controller.view, "Normal", "1 GB", "initial current memory")
        f.controller.receive(category: .cpu, frames: []); f.flush()
        badges(f.controller.view, "Normal", "1 GB", "missing processes must not clear current memory")
        let stale = memory().details[0].state
        if case .available(let value) = stale {
            f.controller.receive(category: .ram, frames: [memory(id: 2, state: .stale(value))]); f.flush()
        }
        f.controller.receive(category: .cpu, frames: [cpu(id: 2), processes(id: 2)]); f.flush()
        badges(f.controller.view, "Not available", "Not available", "fresh processes cannot freshen stale memory")
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "stale memory cannot stale current processes")
        for (id, frame) in [memory(id: 3, includeDetail: false), memory(id: 4, partial: true), memory(id: 5, state: .unavailable(.failed)), memory(at: 11, id: 6)].enumerated() {
            f.controller.receive(category: .ram, frames: [frame]); f.flush()
            badges(f.controller.view, "Not available", "Not available", "invalid memory detail \(id)")
        }
        f.controller.receive(category: .ram, frames: []); f.flush()
        badges(f.controller.view, "Not available", "Not available", "missing memory source")
    }
    func testMemoryRuntimeFreshnessIsIndependentOfProcessAge() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); f.runtime.pulse()
        complete(f, cpu()); complete(f, memory()); f.runtime.pulse(); complete(f, processes()); f.runtime.pulse(); f.flush()
        badges(f.controller.view, "Normal", "1 GB", "initial shared memory detail")
        // memory.fast has a 2-second interval, so 4.001 s makes its receipt
        // stale while the 5-second process source is still inside 10 seconds.
        f.now = 14.001; f.runtime.pulse(); f.flush()
        badges(f.controller.view, "Not available", "Not available", "memory's own runtime expiry")
        // Direct receipts must be newer than the IDs allocated by complete(...).
        let nextID = (f.sources.flatMap(\.requests).map(\.acquisitionID).max() ?? 0) + 1
        // Restore CPU freshness independently; RSS is still only 4.001 s old.
        f.controller.receive(category: .cpu, frames: [cpu(at: 14.001, id: nextID), processes(id: nextID)]); f.flush()
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "memory expiry does not expire RSS")
        f.controller.receive(category: .ram, frames: [memory(at: 14.001, id: nextID)]); f.flush()
        f.controller.receive(category: .cpu, frames: [cpu(at: 14.001, id: nextID), processes(id: nextID + 1, state: .stale(payload()))]); f.flush()
        badges(f.controller.view, "Normal", "1 GB", "fresh memory does not borrow stale process age")
        unavailable(f.controller.view, "stale processes with fresh memory")
    }

    func testMemoryTitleDisclosureCopyAndSessionReset() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        XCTAssertTrue(texts(f.controller.view).contains("Top processes · RSS"), "Memory must identify the ranking as RSS processes")
        XCTAssertFalse(texts(f.controller.view).contains(Self.explanation), "RSS explanation is no longer visible copy")
        let memoryCard = try XCTUnwrap(card(f.controller.view))
        let info = ovFind(memoryCard, "overview.memory.rssInfo")
        XCTAssertNotNil(info, "RSS title has an info icon")
        XCTAssertTrue(info.map(ovShown) == true, "RSS info icon is visible")
        XCTAssertEqual(info?.toolTip, Self.rssInfo, "RSS info tooltip carries the full resident/shared-memory explanation")
        let visibleCopy = texts(f.controller.view) + ovAll(memoryCard).compactMap { $0 as? NSButton }.filter(ovShown).map(\.title)
        XCTAssertFalse(visibleCopy.joined(separator: " ").contains(Self.rssInfo), "The full RSS explanation is tooltip-only, not visible text")
        let copy = (visibleCopy + ovAll(memoryCard).compactMap(\.toolTip)).joined(separator: " ").lowercased()
        for forbidden in ["apps", "footprint", "free memory", "speed up"] {
            XCTAssertFalse(copy.contains(forbidden), "Memory visible copy and tooltips must not claim \(forbidden)")
        }
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "default three")
        try press(button(f.controller.view, "Show all 5"))
        assertRows(f.controller.view, ranked.map(\.0), ["5 GB", "4 GB", "3 GB", "2 GB", "1 GB"], "expanded five")
        f.controller.selectWindow(.fiveMinutes)
        XCTAssertEqual(rows(f.controller.view).count, 5, "Graph duration preserves disclosure")
        try press(button(f.controller.view, "Show fewer"))
        XCTAssertEqual(rows(f.controller.view).count, 3, "Show fewer hides rows four and five")
        try press(button(f.controller.view, "Show all 5"))
        let next = Fixture(); defer { next.cleanup() }; next.start(); show(next)
        XCTAssertEqual(rows(next.controller.view).count, 3, "New session starts collapsed")
    }
    func testRSSRowsReformatOnMemoryUnitChange() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "binary")
        try f.choose(.decimal)
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5.37 GB", "4.29 GB", "3.22 GB"], "decimal")
        try f.choose(.binary)
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "back to binary")
    }
    func testLongUnicodeNamesKeepReadableSeparateValues() {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        let long = "Synthetic-" + String(repeating: "worker-", count: 25)
        show(f, [(long, 3 << 30), ("  عامل\n🧪\t処理  ", 2 << 30), ("Café e\u{301}", 1 << 30)])
        let actual = rows(f.controller.view)
        XCTAssertEqual(actual.count, 3, "Long and Unicode names retain three rows")
        XCTAssertEqual(actual.map { $0.value.stringValue }, ["3 GB", "2 GB", "1 GB"], "Long names do not hide RSS values")
        for (index, expected) in [long, "عامل 🧪 処理", "Café e\u{301}"].enumerated() {
            let shown = actual.indices.contains(index) ? actual[index].name.stringValue : ""
            let prefix = shown.hasSuffix("…") ? String(shown.dropLast()) : shown.hasSuffix("...") ? String(shown.dropLast(3)) : shown
            XCTAssertTrue(!prefix.isEmpty && expected.hasPrefix(prefix), "RSS row \(index) retains a readable name or prefix")
            XCTAssertFalse(shown.contains("\n") || shown.contains("\t"), "RSS row \(index) removes line-breaking whitespace")
        }
    }
    func testUnavailableBeforeDataAndAfterVerifiedEmptyRanking() {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        unavailable(f.controller.view, "initial")
        show(f, [])
        unavailable(f.controller.view, "empty current ranking")
        XCTAssertFalse(texts(f.controller.view).contains(Self.explanation), "No visible explanation without data")
        XCTAssertEqual(ovFind(f.controller.view, "overview.memory.rssInfo")?.toolTip, Self.rssInfo, "RSS explanation remains available in the tooltip")
    }
    // Issue #429: the list is read every 10 s and kept for two intervals.
    func testExactlyTwentySecondsAcceptedAndQueuedTwentyPoint001Rejected() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); f.now = 30; show(f)
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "exact 20 seconds")
        f.controller.receive(category: .cpu, frames: [cpu(), processes()]); f.now = 30.001; f.flush()
        unavailable(f.controller.view, "queued age 20.001 seconds")
    }
    func testInvalidReceiptsClearPreviouslyVisibleMemoryProcesses() {
        for reason in ["partial", "stale", "future", "failed", "measuring", "absent source", "generation change", "older acquisition", "older generation"] {
            let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
            assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "\(reason) precondition")
            var frames: [MonitoringDelivery]
            switch reason {
            case "partial": frames = [cpu(), processes(id: 2, partial: true)]
            case "stale": frames = [cpu(), processes(id: 2, state: .stale(payload()))]
            case "future": frames = [cpu(), processes(at: 11, id: 2)]
            case "failed": frames = [cpu(), processes(id: 2, state: .unavailable(.failed))]
            case "measuring": frames = [cpu(), processes(id: 2, state: .measuring)]
            case "absent source": frames = [cpu()]
            case "generation change": frames = [cpu(id: 2, generation: 1), processes()]
            case "older acquisition": frames = [cpu(), processes(id: 0)]
            default:
                f.controller.receive(category: .cpu, frames: [cpu(id: 2, generation: 1), processes(id: 2, generation: 1)]); f.flush()
                frames = [cpu(id: 3, generation: 1), processes(id: 3, generation: 0)]
            }
            f.controller.receive(category: .cpu, frames: frames); f.flush()
            unavailable(f.controller.view, reason)
            XCTAssertFalse(texts(f.controller.view).contains("Worker"), "\(reason): old RSS names cannot survive")
        }
    }
    func testDetachAndLateCallbacksCannotRestoreMemoryRows() {
        let f = Fixture(); defer { f.cleanup() }; var delivered: [() -> Void] = []
        f.controller.attach(deliver: { work in delivered.append { work(NSView()) } })
        func drain() { while !delivered.isEmpty { let work = delivered; delivered.removeAll(); work.forEach { $0() } } }
        f.flush(); drain(); show(f); drain()
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "before detach")
        f.controller.receive(category: .cpu, frames: [cpu(id: 2), processes(id: 2)]); f.flush()
        XCTAssertFalse(delivered.isEmpty, "Hold a callback in the window delivery queue")
        f.controller.receive(category: .cpu, frames: [cpu(id: 3), processes(id: 3)])
        XCTAssertFalse(f.queued.isEmpty, "Hold a callback in the main queue")
        f.controller.detach(); unavailable(f.controller.view, "detach")
        f.flush(); drain(); unavailable(f.controller.view, "late callbacks")
        f.controller.receive(category: .cpu, frames: [cpu(id: 4), processes(id: 4)]); f.flush()
        unavailable(f.controller.view, "receive while detached")
        f.controller.attach(); f.flush(); unavailable(f.controller.view, "reattach without new data")
    }
    func testRuntimePulseExpiresRSSWithoutAnotherProcessReceipt() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); f.runtime.pulse()
        complete(f, cpu()); complete(f, memory()); f.runtime.pulse(); complete(f, processes()); f.runtime.pulse(); f.flush()
        assertRows(f.controller.view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], "before quiet expiry")
        f.now = 20.001; f.runtime.pulse(); f.flush()
        unavailable(f.controller.view, "pulse expiry")
    }
    func testOpeningTwiceUnitsAndDurationDoNotAcquireMoreProcesses() throws {
        let f = Fixture(); defer { f.cleanup() }
        let menu = try XCTUnwrap(f.runtime.subscribe(category: .cpu) { _ in }); defer { f.runtime.unsubscribe(menu) }
        f.start(); f.runtime.pulse(); complete(f, cpu()); complete(f, memory()); f.runtime.pulse()
        XCTAssertEqual(f.source(.processDetail).startTimes.count, 1, "CPU and RSS share one process acquisition")
        complete(f, processes()); f.runtime.pulse(); f.flush()
        let starts = f.sources.map { $0.startTimes.count }
        let demand = f.service.diagnostics(.processDetail).requests
        f.controller.attach(); f.controller.attach()
        try f.choose(.decimal); try f.choose(.binary)
        f.controller.selectWindow(.fiveMinutes); f.controller.selectWindow(.oneMinute); f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.sources.map { $0.startTimes.count }, starts, "Opening twice, units and duration cause no extra acquisition")
        XCTAssertEqual(f.service.diagnostics(.processDetail).requests, demand, "Duplicate open cannot add process demand")
        f.controller.detach()
        XCTAssertEqual(f.service.diagnostics(.processDetail).requests, 0, "Detach releases visible process demand")
        XCTAssertEqual(f.service.diagnostics(.cpuFast).requests, 1, "Menu CPU demand survives Overview detach")
    }
    func testActivityMonitorCallsInjectedOpenerOncePerPressAndReportsFailure() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        let open = try activityMonitor(f.controller.view)
        XCTAssertEqual(f.opens, 0, "Displaying the control must not open Activity Monitor")
        try press(open); XCTAssertEqual(f.opens, 1, "One press calls the opener once")
        XCTAssertFalse(texts(f.controller.view).contains("Couldn't open Activity Monitor."), "Successful opening has no failure message")
        f.openSucceeds = false
        try press(open); XCTAssertEqual(f.opens, 2, "A failed press still calls exactly once")
        XCTAssertTrue(texts(f.controller.view).contains("Couldn't open Activity Monitor."), "Opener failure must be visible in plain text")
        f.controller.detach()
        try invokeRetainedAction(open); XCTAssertEqual(f.opens, 2, "Retained action after close is a no-op")
    }
    func testActivityMonitorIsCompactLinkWithTrailingSymbol() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        let open = try activityMonitor(f.controller.view)
        XCTAssertEqual(open.title, "Activity Monitor", "Activity Monitor uses the compact link title")
        XCTAssertEqual(open.toolTip, "Open Activity Monitor", "Activity Monitor tooltip explains the action")
        XCTAssertFalse(open.isBordered, "Activity Monitor is a link-style control")
        XCTAssertNotNil(open.image, "Activity Monitor has a trailing arrow symbol")
        XCTAssertEqual(open.imagePosition, .imageRight, "Activity Monitor symbol trails the title")
    }
    func testMemoryAndOpenerInTheComposedWindow() throws {
        let f = Fixture(); defer { f.cleanup() }
        let mode = "composed window"
        var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 }, showAndActivate: {}, hideWindow: {}),
            runtime: f.runtime, clock: { f.now }, deliverOnMain: { $0() },
            openActivityMonitor: { f.opens += 1; return true })
        defer { window.shutdown() }
        window.open(); f.runtime.pulse()
        complete(f, cpu()); complete(f, memory()); f.runtime.pulse(); complete(f, processes()); f.runtime.pulse()
        let view = try XCTUnwrap(root, "Synthetic host receives Overview")
        assertRows(view, Array(ranked.prefix(3).map(\.0)), ["5 GB", "4 GB", "3 GB"], mode)
        badges(view, "Normal", "1 GB", mode)
        let open = try activityMonitor(view)
        try press(open); XCTAssertEqual(f.opens, 1, "\(mode) can open Activity Monitor exactly once")
        window.close(); try invokeRetainedAction(open)
        XCTAssertEqual(f.opens, 1, "Composed closed view cannot invoke the opener")
    }
    // Closing is allowed to disable a retained button; bypass enabled state to
    // prove the stale target/action is guarded as well.
    private func invokeRetainedAction(_ button: NSButton) throws {
        if let target = button.target as? NSObject, let action = button.action { _ = target.perform(action, with: button) }
    }
    func testMemoryLayoutAt900x600Collapsed() throws { try assertMemoryLayout(width: 900, height: 600, expanded: false) }
    func testMemoryLayoutAt900x600Expanded() throws { try assertMemoryLayout(width: 900, height: 600, expanded: true) }
    func testMemoryLayoutAt1800x1200Collapsed() throws { try assertMemoryLayout(width: 1800, height: 1200, expanded: false) }
    func testMemoryLayoutAt1800x1200Expanded() throws { try assertMemoryLayout(width: 1800, height: 1200, expanded: true) }

    func testCollapsedMemoryControlsStaySeparateAndInsideCardAtSmallSizes() throws {
        for (width, height) in [(756, 620), (856, 640)] {
            let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
            let view = f.controller.view
            view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            view.layoutSubtreeIfNeeded()
            let tag = "\(width)x\(height) collapsed"
            let memoryCard = try XCTUnwrap(card(view), tag)
            XCTAssertEqual(rows(view).count, 3, "\(tag): five-record ranking starts with three rows")
            let disclosure = try button(view, "Show all 5")
            let open = try activityMonitor(view)
            let disclosureFrame = ovTopFrame(disclosure, in: memoryCard)
            let openFrame = ovTopFrame(open, in: memoryCard)
            for control in [disclosureFrame, openFrame] {
                XCTAssertGreaterThan(control.width, 0, "\(tag): control has visible width")
                XCTAssertGreaterThan(control.height, 0, "\(tag): control has visible height")
                XCTAssertTrue(memoryCard.bounds.contains(control), "\(tag): disclosure and Activity Monitor stay inside Memory")
            }
            let overlap = disclosureFrame.intersection(openFrame)
            XCTAssertTrue(overlap.isNull || overlap.width * overlap.height < 0.5,
                          "\(tag): Show all 5 does not overlap Activity Monitor")
        }
    }

    func testPressureStatusUsesNamedSymbolTextAndSemanticTint() throws {
        // NSImage.name() is nil for system symbols. Compare only the icon's
        // normalized rendering against the explicitly named SF Symbol.
        func symbolData(_ image: NSImage) -> Data? {
            let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
                .applying(.init(paletteColors: [.black]))
            return image.withSymbolConfiguration(configuration)?.tiffRepresentation
        }
        let cases: [(Int32?, String, String, NSColor)] = [
            (1, "Normal pressure", "checkmark.circle", .systemGreen),
            (2, "Warning pressure", "exclamationmark.triangle", .systemOrange),
            (4, "Critical pressure", "exclamationmark.octagon", .systemRed),
            (nil, "Pressure not available", "circle.dashed", .secondaryLabelColor),
            (3, "Pressure not available", "circle.dashed", .secondaryLabelColor),
            (7, "Pressure not available", "circle.dashed", .secondaryLabelColor)]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (level, text, symbol, tint) in cases {
                let f = Fixture(); defer { f.cleanup() }; f.start()
                let view = f.controller.view
                view.appearance = NSAppearance(named: appearance)
                f.controller.receive(category: .ram, frames: [memory(pressure: level)]); f.flush()
                let memoryCard = try XCTUnwrap(card(view))
                let status = try XCTUnwrap(ovFind(memoryCard, "overview.memory.pressure"))
                XCTAssertTrue(ovShown(status))
                let label = ovAll(status).compactMap { $0 as? NSTextField }.first { ovShown($0) && $0.stringValue == text }
                XCTAssertNotNil(label, "\(appearance) level=\(String(describing: level)): exact status \(text)")
                XCTAssertEqual(label?.textColor, tint, "Pressure text uses its semantic tint")
                let reference = try XCTUnwrap(NSImage(systemSymbolName: symbol, accessibilityDescription: nil))
                let expected = try XCTUnwrap(symbolData(reference), "Reference SF Symbol must render")
                let icon = ovAll(memoryCard).compactMap { $0 as? NSImageView }.first {
                    ovShown($0) && $0.image.flatMap(symbolData) == expected
                }
                XCTAssertNotNil(icon, "Pressure level \(String(describing: level)) must show SF Symbol \(symbol)")
                XCTAssertEqual(icon?.contentTintColor, tint, "Pressure symbol uses its semantic tint")
                if level != 1 { XCTAssertFalse(texts(view).contains("Normal pressure"), "Missing, unknown and non-normal levels never show Normal") }
            }
        }
    }

    func testPressureUsesValueRowWhenItFitsAndOtherwiseFollowsChart() throws {
        for (width, height) in [(756, 620), (1800, 1200)] {
            for level in [Int32(1), 2, 4, nil] as [Int32?] {
                let f = Fixture(); defer { f.cleanup() }; f.start()
                f.controller.receive(category: .ram, frames: [memory(pressure: level)]); f.flush()
                let view = f.controller.view
                view.frame = NSRect(x: 0, y: 0, width: width, height: height)
                view.layoutSubtreeIfNeeded()
                let memoryCard = try XCTUnwrap(card(view))
                let status = try XCTUnwrap(ovFind(memoryCard, "overview.memory.pressure"))
                let value = try XCTUnwrap(ovFind(memoryCard, "overview.value.memory"))
                let chart = try XCTUnwrap(ovFind(memoryCard, "overview.graph.memory"))
                let header = try XCTUnwrap(ovFind(memoryCard, "overview.title.memory"))
                let statusFrame = ovTopFrame(status, in: memoryCard)
                let right = memoryCard.bounds.width - ovTopFrame(header, in: memoryCard).minX
                if width == 1800 {
                    XCTAssertEqual(statusFrame.maxX, right, accuracy: 0.5, "Wide card places pressure at the trailing header edge")
                    XCTAssertTrue(statusFrame.minY < ovTopFrame(value, in: memoryCard).maxY &&
                                  statusFrame.maxY > ovTopFrame(value, in: memoryCard).minY,
                                  "Pressure fits beside the big value at the large size")
                    XCTAssertLessThanOrEqual(ovTopFrame(value, in: memoryCard).maxX, statusFrame.minX,
                                             "Pressure cannot overlap the big value")
                } else if statusFrame.minY >= ovTopFrame(chart, in: memoryCard).maxY {
                    let used = try XCTUnwrap(fields(view).first { $0.stringValue == "Used" })
                    XCTAssertLessThanOrEqual(statusFrame.maxY, ovTopFrame(used, in: memoryCard).minY,
                                             "Fallback pressure line directly follows chart, before summary pairs")
                } else {
                    XCTAssertEqual(statusFrame.maxX, right, accuracy: 0.5)
                    XCTAssertLessThanOrEqual(ovTopFrame(value, in: memoryCard).maxX, statusFrame.minX)
                    XCTAssertLessThanOrEqual(statusFrame.maxY, ovTopFrame(chart, in: memoryCard).minY)
                }
            }
        }
    }

    func testUsedAndSwapPairsDistinguishMissingZeroAndSelectedUnits() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        let view = f.controller.view
        for (unit, used, swap) in [(ByteUnit.binary, "4 GB", "1 GB"), (.decimal, "4.29 GB", "1.07 GB")] {
            try f.choose(unit)
            view.setMemoryDetails(nil, processes: nil)
            for id in ["overview.memory.used", "overview.memory.swap"] {
                XCTAssertEqual(ovText(view, id), "Not available", "Missing detail is not a zero: \(id)")
            }
            let present = MemoryDetail(total: 8 << 30, app: 4 << 30, wired: 0, compressed: 0, cached: 0,
                used: 4 << 30, swap: MemorySwap(used: 1 << 30, total: 8 << 30), pressureLevel: 1, freePercent: nil)!
            view.setMemoryDetails(present, processes: nil)
            XCTAssertEqual(ovText(view, "overview.memory.used"), used, "Used comes from MemoryDetail.used in selected unit")
            XCTAssertEqual(ovText(view, "overview.memory.swap"), swap, "Swap uses selected unit")
            let zero = MemoryDetail(total: 8 << 30, app: 0, wired: 0, compressed: 0, cached: 0,
                used: 0, swap: MemorySwap(used: 0, total: 8 << 30), pressureLevel: nil, freePercent: nil)!
            view.setMemoryDetails(zero, processes: nil)
            for (label, id) in [("Used", "overview.memory.used"), ("Swap", "overview.memory.swap")] {
                XCTAssertTrue(texts(view).contains(label), "Pair has a separate \(label) heading")
                let value = ovText(view, id) ?? "<missing>"
                XCTAssertTrue(["0 MB", "0 KB", "0 B", "0 GB", Fmt.bytes(0, unit: unit)].contains(value), "\(label) zero remains a valid zero")
            }
            let missingSwap = MemoryDetail(total: 8 << 30, app: 4 << 30, wired: 0, compressed: 0, cached: 0,
                used: 4 << 30, swap: nil, pressureLevel: nil, freePercent: nil)!
            view.setMemoryDetails(missingSwap, processes: nil)
            XCTAssertEqual(ovText(view, "overview.memory.used"), used, "Missing swap cannot erase Used")
            XCTAssertEqual(ovText(view, "overview.memory.swap"), "Not available", "Missing swap is not zero")
        }
    }

    func testMemoryLayoutAtAllOwnerSizesCollapsedAndExpanded() throws {
        for (width, height) in [(756, 620), (856, 640), (1200, 800), (1800, 1200)] {
            for expanded in [false, true] { try assertMemoryLayout(width: width, height: height, expanded: expanded) }
        }
    }

    func testFailureIsSecondaryLineBelowFooterAndRSSStaysTooltipOnly() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        let view = f.controller.view
        view.frame = NSRect(x: 0, y: 0, width: 756, height: 620)
        try press(button(view, "Show all 5"))
        f.openSucceeds = false
        try press(activityMonitor(view)); view.layoutSubtreeIfNeeded()
        let failure = try XCTUnwrap(fields(view).first { $0.stringValue == "Couldn't open Activity Monitor." })
        XCTAssertEqual(failure.textColor, .secondaryLabelColor)
        XCTAssertLessThanOrEqual(failure.font?.pointSize ?? .infinity, 10, "Failure is small secondary copy")
        let frame = ovTopFrame(failure, in: view)
        for control in [try activityMonitor(view), try button(view, "Show fewer")] {
            XCTAssertGreaterThanOrEqual(frame.minY, ovTopFrame(control, in: view).maxY, "Failure follows footer")
        }
        let requiredWidth = ovMeasure(failure.stringValue, failure.font)
        XCTAssertGreaterThanOrEqual(frame.width + 0.5, requiredWidth, "Failure sentence fits on one line")
        XCTAssertLessThanOrEqual(frame.height, OverviewMetrics.height(failure.font) + 2, "Failure uses one line")
        XCTAssertFalse(texts(view).contains(Self.explanation))
        XCTAssertEqual(ovFind(view, "overview.memory.rssInfo")?.toolTip, Self.rssInfo)
        f.openSucceeds = true
        try press(activityMonitor(view)); view.layoutSubtreeIfNeeded()
        XCTAssertFalse(texts(view).contains(failure.stringValue), "Successful retry clears failure")
        XCTAssertFalse(texts(view).contains(Self.explanation), "Clearing failure does not restore a visible RSS explanation")
    }

    private func assertMemoryLayout(width: Int, height: Int, expanded: Bool) throws {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        show(f, [("Synthetic-" + String(repeating: "worker", count: 30), 5 << 30), ("عامل 🧪 処理", 4 << 30), ("Third", 3 << 30), ("Fourth", 2 << 30), ("Fifth", 1 << 30)])
        let view = f.controller.view
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        if expanded { try press(button(view, "Show all 5")) }
        view.layoutSubtreeIfNeeded()
        let tag = "\(width)x\(height) \(expanded ? "expanded" : "collapsed")"
        let card = try XCTUnwrap(card(view), tag)
        XCTAssertFalse(texts(view).contains(Self.explanation), "\(tag): explanation is tooltip-only")
        let info = try XCTUnwrap(ovFind(view, "overview.memory.rssInfo"), tag)
        XCTAssertTrue(ovShown(info), tag)
        XCTAssertEqual(info.toolTip, Self.rssInfo, tag)
        let open = try activityMonitor(view)
        let title = try XCTUnwrap(fields(view).first { $0.stringValue == "Top processes · RSS" }, tag)
        let graph = try XCTUnwrap(ovFind(view, "overview.graph.memory"), tag)
        for (label, id) in [("Used", "overview.memory.used"), ("Swap", "overview.memory.swap")] {
            let heading = try XCTUnwrap(fields(view).first { $0.stringValue == label }, tag)
            let value = try XCTUnwrap(ovFind(view, id), tag)
            XCTAssertLessThanOrEqual(ovTopFrame(graph, in: card).maxY, ovTopFrame(heading, in: card).minY,
                                     "\(tag): summary pairs follow chart")
            XCTAssertLessThanOrEqual(ovTopFrame(heading, in: card).maxY, ovTopFrame(value, in: card).minY,
                                     "\(tag): summary label is above its value")
            XCTAssertLessThanOrEqual(ovTopFrame(value, in: card).maxY, ovTopFrame(title, in: card).minY,
                                     "\(tag): process title follows summary pairs")
        }
        let actual = rows(view)
        XCTAssertEqual(actual.count, expanded ? 5 : 3, "\(tag): visible row count")
        for field in fields(view) where !actual.contains(where: { $0.name === field }) {
            XCTAssertGreaterThanOrEqual(field.bounds.width + 0.5, ovMeasure(field.stringValue, field.font),
                                       "\(tag): complete text fits without clipping: \(field.stringValue)")
            XCTAssertGreaterThanOrEqual(field.bounds.height + 0.5, OverviewMetrics.height(field.font),
                                       "\(tag): text height fits: \(field.stringValue)")
        }
        let controls: [NSView] = fields(view) + [open, try button(view, expanded ? "Show fewer" : "Show all 5")]
        for child in controls {
            let frame = ovTopFrame(child, in: card)
            XCTAssertGreaterThan(frame.height, 0, "\(tag): text/control has visible height")
            XCTAssertTrue(card.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(tag): Memory text/control stays in card")
        }
        for row in actual {
            let name = ovTopFrame(row.name, in: card), value = ovTopFrame(row.value, in: card)
            XCTAssertLessThanOrEqual(name.maxX, value.minX + 0.5, "\(tag): long names do not overlap RSS values")
            for field in [row.name, row.value] {
                XCTAssertLessThanOrEqual(ovTopFrame(title, in: card).maxY, ovTopFrame(field, in: card).minY,
                                         "\(tag): process rows follow the RSS title")
                XCTAssertFalse(ovTopFrame(field, in: card).intersects(ovTopFrame(open, in: card)), "\(tag): RSS rows do not overlap Activity Monitor button")
            }
        }
        for a in controls.indices { for b in controls.indices where a < b {
            let overlap = ovTopFrame(controls[a], in: card).intersection(ovTopFrame(controls[b], in: card))
            XCTAssertTrue(overlap.isNull || overlap.width * overlap.height < 0.5,
                          "\(tag): visible Memory labels and controls do not overlap")
        } }
        let cardFrame = ovTopFrame(card, in: view)
        for lowerName in ["battery", "disk"] {
            let lower = try XCTUnwrap(ovFind(view, "overview.card.\(lowerName)"), tag)
            XCTAssertLessThanOrEqual(cardFrame.maxY, ovTopFrame(lower, in: view).minY, "\(tag): Memory does not overlap \(lowerName)")
            for child in controls {
                XCTAssertFalse(ovTopFrame(child, in: view).intersects(ovTopFrame(lower, in: view)), "\(tag): Memory content does not overlap lower cards")
            }
        }
    }
}

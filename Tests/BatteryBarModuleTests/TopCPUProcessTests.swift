import AppKit
import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

// Issue251, option A. Synthetic AppKit views only: no application/window,
// native process enumeration, persistent settings, network or accessibility-label assertions.
// Inspect actual visible name/percent fields, not a new production test API.
struct TopCPUVisibleRow: Equatable {
    let name: String
    let percent: String
}

func topCPUVisibleTexts(_ root: NSView) -> [String] {
    guard let card = ovFind(root, "overview.card.cpu") else { return [] }
    return ovAll(card).compactMap { $0 as? NSTextField }.filter(ovShown).map(\.stringValue)
}

func topCPUVisibleRows(_ root: NSView) -> [TopCPUVisibleRow] {
    guard let card = ovFind(root, "overview.card.cpu") else { return [] }
    let fields = ovAll(card).compactMap { $0 as? NSTextField }.filter(ovShown)
    // Each percentage must belong to its own readable row. The aggregate CPU
    // value is deliberately excluded; counting it would hide a missing row.
    return fields.compactMap { percent in
        guard percent.accessibilityIdentifier() != "overview.value.cpu",
              percent.stringValue.range(of: #"^\d+(?:\.\d+)?%$"#, options: .regularExpression) != nil else { return nil }
        var ancestor = percent.superview
        while let row = ancestor, row !== card {
            let labels = ovAll(row).compactMap { $0 as? NSTextField }.filter(ovShown)
            if labels.count == 2, let name = labels.first(where: { $0 !== percent }), !name.stringValue.isEmpty {
                return TopCPUVisibleRow(name: name.stringValue, percent: percent.stringValue)
            }
            ancestor = row.superview
        }
        return nil
    }
}

@discardableResult
func topCPUPress(_ root: NSView, _ title: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
    guard let card = ovFind(root, "overview.card.cpu"),
          let button = ovAll(card).compactMap({ $0 as? NSButton }).first(where: { ovShown($0) && $0.title == title }),
          button.isEnabled, let action = button.action, let target = button.target as? NSObject else {
        XCTFail("Missing enabled CPU disclosure: \(title)", file: file, line: line)
        return false
    }
    _ = target.perform(action, with: button)
    return true
}

func topCPUAssertUnavailable(_ root: NSView, _ reason: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(topCPUVisibleRows(root).isEmpty, "\(reason): obsolete process rows must disappear", file: file, line: line)
    XCTAssertTrue(topCPUVisibleTexts(root).contains("Not available right now"),
                  "\(reason): show Not available right now", file: file, line: line)
    // The old names-only overlay must not survive simply because it has no %.
    XCTAssertFalse(topCPUVisibleTexts(root).contains { $0.hasPrefix("Top:") },
                   "\(reason): old Top: overlay must not survive", file: file, line: line)
}

final class TopCPUProcessTests: XCTestCase {
    private static let wall = Date(timeIntervalSince1970: 1_000)
    private let ranked: [(String, Double)] = [("Idle", 0), ("Twin", 12.5), ("Renderer", 240), ("Twin", 80), ("Worker", 40)]
    private final class Fixture {
        var now = 10.0
        var queued: [() -> Void] = []
        var pulseStarts = 0
        var pulseStops = 0
        let sources = SourceID.allCases.map(FakeSource.init)
        let history = HistoryBuffer()
        lazy var service = MonitoringService(sources: sources, clock: { [unowned self] in now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { [unowned self] _ in
            pulseStarts += 1
            return { [weak self] in self?.pulseStops += 1 }
        }, clock: { [unowned self] in now }, history: history)
        lazy var controller = OverviewController(runtime: runtime, clock: { [unowned self] in now },
            deliverOnMain: { [unowned self] in queued.append($0) })
        func start() { controller.attach(); flush() }
        func flush() { while !queued.isEmpty { let work = queued; queued.removeAll(); work.forEach { $0() } } }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func cleanup() { controller.detach(); runtime.shutdown(); flush() }
    }

    private func cpu(at: Double = 10, id: UInt64 = 1, generation: UInt64 = 0,
                     state: SampleState? = nil) -> MonitoringDelivery {
        let sample = MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
            state: state ?? .available(FiniteNumber(25)!), capturedAt: at, displayTime: Self.wall)!
        return MonitoringDelivery(source: .cpuFast, acquisitionID: id, generation: generation, samples: [sample], details: [])!
    }
    private func processes(_ values: [(String, Double)], at: Double = 10, id: UInt64 = 1,
                           state: DetailState<ModuleDetail>? = nil, partial: Bool = false) -> MonitoringDelivery {
        let payload = ModuleDetail.processes(ProcessDetail(records: values.map {
            ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber($0.1)!)!
        })!)
        let detail = DetailSample(kind: .processes, state: state ?? .available(payload), capturedAt: at,
            displayTime: Self.wall, completeness: partial ? .partial : .complete)!
        return MonitoringDelivery(source: .processDetail, acquisitionID: id, generation: 0, samples: [], details: [detail])!
    }
    private func show(_ f: Fixture, _ values: [(String, Double)]? = nil) {
        f.controller.receive(category: .cpu, frames: [cpu(), processes(values ?? ranked)]); f.flush()
    }
    private func completeCPU(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        // The real runtime requires the source's complete declared shape, not
        // just cpu.usage. A malformed fixture must never masquerade as red.
        let payload = CPUDetail(userPercent: FiniteNumber(25)!, systemPercent: FiniteNumber(0)!,
            idlePercent: FiniteNumber(75)!, loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!
        let detail = DetailSample(kind: .cpu, state: .available(.cpu(payload)), capturedAt: 10,
            displayTime: Self.wall, completeness: .complete)!
        XCTAssertEqual(f.source(.cpuFast).terminals.first?(MonitoringResult(samples: cpu().samples, details: [detail])!),
                       true, "Synthetic complete CPU receipt must be accepted", file: file, line: line)
    }
    private func completeProcesses(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.source(.processDetail).terminals.first?(MonitoringResult(samples: [], details: processes(ranked).details)!),
                       true, "Synthetic process receipt must be accepted", file: file, line: line)
    }
    private func assertRows(_ root: NSView, _ expected: [(String, String)], _ reason: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let rows = topCPUVisibleRows(root)
        XCTAssertEqual(rows.map(\.name), expected.map(\.0), "\(reason): visible process names/order", file: file, line: line)
        XCTAssertEqual(rows.map(\.percent), expected.map(\.1), "\(reason): corresponding CPU percentages", file: file, line: line)
    }

    func testTopCPUProcessesShowSortedNamesAndUnclampedPercentages() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        assertRows(f.controller.view, [("Renderer", "240%"), ("Twin", "80%"), ("Worker", "40%")], "default top three")
        topCPUPress(f.controller.view, "Show all 5")
        assertRows(f.controller.view, [("Renderer", "240%"), ("Twin", "80%"), ("Worker", "40%"), ("Twin", "12.5%"), ("Idle", "0%")], "expanded five, duplicates separate")
    }

    func testThreeRowsByDefaultDisclosureTogglesAndNewSessionStartsCollapsed() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        XCTAssertEqual(topCPUVisibleRows(f.controller.view).count, 3, "Default disclosure must show exactly three rows")
        topCPUPress(f.controller.view, "Show all 5")
        XCTAssertEqual(topCPUVisibleRows(f.controller.view).count, 5, "Show all 5 must reveal rows four and five")
        f.controller.selectWindow(.fiveMinutes)
        XCTAssertEqual(topCPUVisibleRows(f.controller.view).count, 5, "Graph duration must preserve session disclosure")
        // The owner's wording permits Show fewer after expansion; retaining
        // Show all 5 as the disclosure title is also allowed.
        let expandedTitle = ovAll(f.controller.view).compactMap { $0 as? NSButton }
            .contains { ovShown($0) && $0.title == "Show fewer" } ? "Show fewer" : "Show all 5"
        topCPUPress(f.controller.view, expandedTitle)
        XCTAssertEqual(topCPUVisibleRows(f.controller.view).count, 3, "Disclosure must collapse to three rows")
        topCPUPress(f.controller.view, "Show all 5")
        let next = Fixture(); defer { next.cleanup() }; next.start(); show(next)
        XCTAssertEqual(topCPUVisibleRows(next.controller.view).count, 3, "A new session must not inherit expanded state")
    }

    func testEqualCPUValuesHaveRepeatableOrderWithoutMergingDuplicateNames() {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        let values: [(String, Double)] = [("Zulu", 80), ("Twin", 80), ("Alpha", 80), ("Twin", 80), ("Zero", 0)]
        show(f, values); topCPUPress(f.controller.view, "Show all 5")
        let first = topCPUVisibleRows(f.controller.view)
        XCTAssertEqual(first.count, 5, "Ties must keep all five processes")
        XCTAssertEqual(first.prefix(4).map(\.percent), Array(repeating: "80%", count: 4), "Equal CPU values remain first")
        XCTAssertEqual(first.last?.name, "Zero", "Lower CPU value follows the ties")
        XCTAssertEqual(first.filter { $0.name == "Twin" }.count, 2, "Identical process names must not be merged")
        f.controller.receive(category: .cpu, frames: [cpu(id: 2), processes(values, id: 2)]); f.flush()
        XCTAssertEqual(topCPUVisibleRows(f.controller.view).map(\.name), first.map(\.name), "Equal values must keep deterministic order on refresh")
        f.controller.selectWindow(.fiveMinutes)
        XCTAssertEqual(topCPUVisibleRows(f.controller.view).map(\.name), first.map(\.name), "Duration change must not reorder ties")
    }

    func testCPUProcessCopyExplainsTheLiveRateAndOneCore() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); show(f)
        let text = topCPUVisibleTexts(f.controller.view)
        XCTAssertTrue(text.contains("Top processes · CPU"), "CPU card must say Top processes · CPU")
        let tooltip = "CPU % is measured over the past few seconds; 100% is one core."
        XCTAssertFalse(text.contains(tooltip), "CPU explanation is tooltip-only")
        XCTAssertEqual(ovFind(f.controller.view, "overview.cpu.info")?.toolTip, tooltip)
        let tooltips = ovFind(f.controller.view, "overview.card.cpu").map { ovAll($0).compactMap(\.toolTip) } ?? []
        let words = (text + tooltips).joined(separator: " ").lowercased().components(separatedBy: CharacterSet.letters.inverted)
        for forbidden in ["app", "apps", "energy", "watt", "watts", "instantaneous", "drain"] {
            XCTAssertFalse(words.contains(forbidden), "CPU process copy must not claim \(forbidden)")
        }
        f.controller.receive(category: .cpu, frames: []); f.flush()
        topCPUAssertUnavailable(f.controller.view, "no current source")
        XCTAssertFalse(topCPUVisibleTexts(f.controller.view).contains(tooltip), "No visible explanation when unavailable")
        XCTAssertEqual(ovFind(f.controller.view, "overview.cpu.info")?.toolTip, tooltip, "Explanation stays available without current data")
    }

    private func withSectionLayouts(_ check: (NSView, NSTextField, NSTextField, [NSTextField], String) throws -> Void) throws {
        // Retain small, large and former wrapping-transition widths.
        for (width, height) in [(756, 620), (856, 640), (1100, 760), (1140, 760), (1400, 900), (1200, 800), (1800, 1200)] {
            let view = OverviewView()
            view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            view.setCPUProcesses(ProcessDetail(records: ranked.map {
                ProcessRecord(rawExecutableName: $0.0, cpuPercent: FiniteNumber($0.1)!)!
            })!)
            for expanded in [false, true] {
                if expanded { topCPUPress(view, "Show all 5") }
                view.layoutSubtreeIfNeeded()
                let tag = "\(width)x\(height) \(expanded ? "expanded" : "collapsed")"
                let card = try XCTUnwrap(ovFind(view, "overview.card.cpu"), tag)
                let fields = ovAll(card).compactMap { $0 as? NSTextField }.filter(ovShown)
                let info = try XCTUnwrap(ovFind(card, "overview.cpu.info"), tag)
                XCTAssertTrue(ovShown(info), "\(tag): CPU info icon is visible")
                XCTAssertEqual(info.toolTip, "CPU % is measured over the past few seconds; 100% is one core.", tag)
                XCTAssertFalse(fields.contains { $0.stringValue == info.toolTip }, "\(tag): explanation is tooltip-only")
                let title = try XCTUnwrap(fields.first { $0.stringValue == "Top processes · CPU" }, tag)
                let header = try XCTUnwrap(ovFind(card, "overview.title.cpu") as? NSTextField, tag)
                let names = fields.filter { field in ranked.contains { $0.0 == field.stringValue } }
                XCTAssertEqual(names.count, expanded ? 5 : 3, "\(tag): visible process names")
                try check(card, title, header, names, tag)
            }
        }
    }

    func testSectionLabelFitsItsTextCellAndCardAtSmallAndLargeSizes() throws {
        try withSectionLayouts { card, label, _, _, tag in
            let cell = try XCTUnwrap(label.cell, tag)
            let required = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width,
                                                          height: .greatestFiniteMagnitude))
            XCTAssertGreaterThan(label.bounds.width, 0, tag)
            XCTAssertGreaterThanOrEqual(label.bounds.height + 0.5, required.height, "\(tag): label fits fully")
            XCTAssertGreaterThanOrEqual(label.bounds.width + 0.5, required.width, "\(tag): label fits horizontally")
            XCTAssertFalse(cell.truncatesLastVisibleLine, "\(tag): label cannot truncate")
            XCTAssertTrue(card.bounds.insetBy(dx: -0.5, dy: -0.5).contains(ovTopFrame(label, in: card)), tag)
            let info = try XCTUnwrap(ovFind(card, "overview.cpu.info"), tag)
            XCTAssertTrue(card.bounds.contains(ovTopFrame(info, in: card)), "\(tag): tooltip icon stays in card")
            XCTAssertFalse(ovTopFrame(label, in: card).intersects(ovTopFrame(info, in: card)), "\(tag): label and info stay separate")
        }
    }

    /// OverviewLabelCell draws directly at its title origin. Native NSTextFieldCell
    /// adds horizontal padding even for a borderless label whose titleRect is the
    /// whole bounds. Measure that padding from its unconstrained cell/text widths.
    private func textStartX(_ field: NSTextField, in card: NSView) throws -> CGFloat {
        let cell = try XCTUnwrap(field.cell)
        let bounds = NSRect(x: 0, y: 0, width: 10_000, height: 10_000)
        let textWidth = field.attributedStringValue.boundingRect(
            with: bounds.size, options: [.usesLineFragmentOrigin, .usesFontLeading]).width
        let inset = cell is OverviewLabelCell ? 0 : max(0, cell.cellSize(forBounds: bounds).width - textWidth) / 2
        let origin = NSPoint(x: cell.titleRect(forBounds: field.bounds).minX + inset, y: 0)
        return field.convert(origin, to: card).x
    }

    func testSectionLabelAlignsWithCardTitleAndProcessNamesAtSmallAndLargeSizes() throws {
        try withSectionLayouts { card, label, header, names, tag in
            let labelX = try textStartX(label, in: card)
            XCTAssertEqual(labelX, try textStartX(header, in: card), accuracy: 0.5,
                           "\(tag): section text aligns with card title")
            for (index, name) in names.enumerated() {
                XCTAssertEqual(labelX, try textStartX(name, in: card), accuracy: 0.5,
                               "\(tag): process name \(index + 1) shares the section edge")
            }
        }
    }

    func testLongUnicodeAndWhitespaceNamesKeepSeparatePercentages() {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        let long = "Synthetic-" + String(repeating: "worker-", count: 25)
        show(f, [(long, 240), ("  عامل\n🧪\t処理  ", 12.5), ("Café e\u{301}", 0)])
        let rows = topCPUVisibleRows(f.controller.view)
        XCTAssertEqual(rows.count, 3, "Long and Unicode names must retain three separate rows")
        XCTAssertEqual(rows.map(\.percent), ["240%", "12.5%", "0%"], "Long names must not hide or displace their CPU percentages")
        // Both AppKit's visual truncation and explicit tail ellipses are fine.
        // Check readable identity, never an exact width or the entire display.
        for (index, expected) in [long, "عامل 🧪 処理", "Café e\u{301}"].enumerated() {
            let shown = rows.indices.contains(index) ? rows[index].name : ""
            let prefix = shown.hasSuffix("…") ? String(shown.dropLast()) :
                shown.hasSuffix("...") ? String(shown.dropLast(3)) : shown
            XCTAssertTrue(!prefix.isEmpty && expected.hasPrefix(prefix), "Process row \(index) must retain its readable name or a truncated prefix")
            XCTAssertFalse(shown.contains("\n") || shown.contains("\t"), "Process row \(index) must sanitize line-breaking whitespace")
        }
    }

    // Issue #429: the list is read every 10 s and kept for two intervals.
    func testExactTwentySecondsAcceptedThenQueuedTwentyPoint001SecondsRevokesRows() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); f.now = 30; show(f)
        assertRows(f.controller.view, [("Renderer", "240%"), ("Twin", "80%"), ("Worker", "40%")], "exact 20-second boundary is valid")
        f.controller.receive(category: .cpu, frames: [cpu(), processes(ranked)])
        f.now = 30.001; f.flush()
        topCPUAssertUnavailable(f.controller.view, "queued capture age 20.001 seconds")
    }

    func testEveryInvalidProcessReceiptRevokesPreviouslyVisibleRows() {
        for reason in ["partial", "stale", "future", "failed", "measuring", "absent process source", "absent CPU source", "CPU measuring", "CPU stale", "generation change"] {
            let f = Fixture(); defer { f.cleanup() }; f.start(); show(f, [("Old Worker", 240)])
            assertRows(f.controller.view, [("Old Worker", "240%")], "\(reason) precondition")
            let old = processes([("Old Worker", 240)])
            var frames = [cpu(), old]
            switch reason {
            case "partial": frames = [cpu(), processes(ranked, id: 2, partial: true)]
            case "stale": frames = [cpu(), processes(ranked, id: 2, state: .stale(processPayload))]
            case "future": frames = [cpu(), processes(ranked, at: 11, id: 2)]
            case "failed": frames = [cpu(), processes(ranked, id: 2, state: .unavailable(.failed))]
            case "measuring": frames = [cpu(), processes(ranked, id: 2, state: .measuring)]
            case "absent process source": frames = [cpu()]
            case "absent CPU source": frames = [old]
            case "CPU measuring": frames = [cpu(id: 2, state: .measuring), old]
            case "CPU stale": frames = [cpu(id: 2, state: .stale(FiniteNumber(25)!)), old]
            default: frames = [cpu(id: 2, generation: 1), old]
            }
            f.controller.receive(category: .cpu, frames: frames); f.flush()
            topCPUAssertUnavailable(f.controller.view, reason)
            XCTAssertFalse(topCPUVisibleTexts(f.controller.view).contains { $0.contains("Old Worker") }, "\(reason): no old name remains")
        }
    }
    private var processPayload: ModuleDetail {
        .processes(ProcessDetail(records: [ProcessRecord(rawExecutableName: "Old Worker", cpuPercent: FiniteNumber(240)!)!])!)
    }

    func testDetachAndBothLateDeliveryQueuesCannotReviveProcessRows() {
        let f = Fixture(); defer { f.cleanup() }
        var delivered: [() -> Void] = []
        f.controller.attach(deliver: { work in delivered.append { work(NSView()) } })
        func drainDelivery() { let work = delivered; delivered.removeAll(); work.forEach { $0() } }
        f.flush(); drainDelivery(); show(f, [("Old Worker", 240)]); drainDelivery()
        assertRows(f.controller.view, [("Old Worker", "240%")], "before detach")
        f.controller.receive(category: .cpu, frames: [cpu(id: 2), processes(ranked, id: 2)]); f.flush()
        XCTAssertFalse(delivered.isEmpty, "Fixture must hold a callback in the window delivery queue")
        f.controller.receive(category: .cpu, frames: [cpu(id: 3), processes(ranked, id: 3)])
        XCTAssertFalse(f.queued.isEmpty, "Fixture must also hold a callback in the main delivery queue")
        f.controller.detach()
        topCPUAssertUnavailable(f.controller.view, "detach")
        f.flush(); drainDelivery()
        topCPUAssertUnavailable(f.controller.view, "late callbacks after detach")
        f.controller.receive(category: .cpu, frames: [cpu(id: 4), processes(ranked, id: 4)]); f.flush()
        topCPUAssertUnavailable(f.controller.view, "new callback while detached")
        f.controller.attach(); f.flush()
        topCPUAssertUnavailable(f.controller.view, "reattach has no newly verified processes")
    }

    func testUnavailableInitiallyAndAfterEmptyVerifiedList() {
        let f = Fixture(); defer { f.cleanup() }; f.start()
        topCPUAssertUnavailable(f.controller.view, "before first verified data")
        show(f, [])
        topCPUAssertUnavailable(f.controller.view, "verified empty list")
    }

    func testRuntimePulseExpiresRowsWithoutAnotherProcessReceipt() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); f.runtime.pulse()
        completeCPU(f); f.runtime.pulse(); completeProcesses(f); f.runtime.pulse(); f.flush()
        assertRows(f.controller.view, [("Renderer", "240%"), ("Twin", "80%"), ("Worker", "40%")], "before quiet expiry")
        f.now = 20.001; f.runtime.pulse(); f.flush()
        topCPUAssertUnavailable(f.controller.view, "pulse without a new process receipt")
    }

    func testOpeningTwiceAndChangingDurationUsesSharedAcquisitionsAndPreservesCPUHistory() {
        let f = Fixture(); defer { f.cleanup() }
        let menu = f.runtime.subscribe(category: .cpu) { _ in }!
        defer { f.runtime.unsubscribe(menu) }
        f.start(); f.runtime.pulse()
        XCTAssertEqual(f.source(.cpuFast).startTimes.count, 1)
        completeCPU(f)
        f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.source(.processDetail).startTimes.count, 1)
        completeProcesses(f)
        f.runtime.pulse(); f.flush()
        let starts = f.sources.map { $0.startTimes.count }
        let demands = SourceID.allCases.map { f.service.diagnostics($0).requests }
        f.controller.attach(); f.controller.attach()
        f.controller.selectWindow(.fiveMinutes); f.controller.selectWindow(.oneMinute); f.flush(); f.runtime.pulse(); f.flush()
        XCTAssertEqual(f.sources.map { $0.startTimes.count }, starts, "Opening twice and duration changes must not start extra reads")
        XCTAssertEqual(SourceID.allCases.map { f.service.diagnostics($0).requests }, demands, "Duplicate open must not add demand")
        XCTAssertEqual(f.pulseStarts, 1, "Menu and Overview share one pulse")
        let graph = ovFind(f.controller.view, "overview.sparkline.cpu") as? SparklineView
        XCTAssertEqual(graph?.segments.flatMap { $0 }.map(\.value), [25], "UI actions retain accepted CPU history")
        f.controller.detach()
        XCTAssertEqual(f.service.diagnostics(.cpuFast).requests, 1, "Closing Overview keeps the menu demand")
        XCTAssertEqual(f.service.diagnostics(.processDetail).requests, 0, "Closing Overview releases process-detail demand")
    }

    func testProcessRowsInTheComposedWindowShowAllFive() {
        let f = Fixture(); defer { f.cleanup() }
        var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: f.runtime, clock: { f.now }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        window.open(); f.runtime.pulse()
        completeCPU(f)
        f.runtime.pulse()
        completeProcesses(f)
        f.runtime.pulse()
        guard let root else { return XCTFail("Synthetic window host must receive Overview") }
        assertRows(root, [("Renderer", "240%"), ("Twin", "80%"), ("Worker", "40%")], "composed window")
        topCPUPress(root, "Show all 5")
        XCTAssertEqual(topCPUVisibleRows(root).count, 5, "All five processes")
    }
}

import XCTest
import AppKit
import BatteryBarCore
@testable import BatteryBar

/// Issue #442 (B2): the Reports page shows CPU and Memory in two cards, side by side,
/// where the shared "CPU and memory" card was. Their cards are `reports.card.{cpu,memory}Usage`, because
/// `reports.card.cpu` is the "CPU average" summary card. Readings are synthetic.
final class ReportsCPUMemoryTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func samples(_ values: [Double]) -> [[ReportsSample]] {
        [values.enumerated().map { ReportsSample(at: Self.start.addingTimeInterval(Double($0.offset) * 300), value: $0.element) }]
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ view: NSView, _ id: String) throws -> NSView {
        try XCTUnwrap(descendants(view).first { $0.accessibilityIdentifier() == id }, id)
    }
    private func chart(_ view: NSView, _ id: String) throws -> ReportsChartView {
        try XCTUnwrap(try find(view, id) as? ReportsChartView, id)
    }
    private func page(width: CGFloat = 856, usage: Bool = true, days: Double = 1) -> ReportsView {
        var model = ReportsPageModel()
        model.calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
        model.range = DateInterval(start: Self.start, duration: days * 86_400)
        model.charge = samples([80, 70, 60])
        if usage {
            model.cpu = samples(Array(repeating: 55, count: 48))
            model.memory = samples(Array(repeating: 63, count: 48))
        } else {
            model.usageNote = "No readings yet"
        }
        model.temperature = samples([40, 45, 42])
        model.healthRange = DateInterval(start: Self.start, duration: 30 * 86_400)
        model.health = samples([98, 99])
        let view = ReportsView()
        view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        view.apply(model)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testEachCardDrawsOnlyItsOwnLineInItsColour() throws {
        let view = page()
        let cpu = try chart(view, "reports.chart.cpu"), memory = try chart(view, "reports.chart.memory")
        XCTAssertEqual(cpu.lines.map(\.color), [OverviewPalette.cpu])
        XCTAssertEqual(memory.lines.map(\.color), [OverviewPalette.memory])
        XCTAssertEqual(cpu.lines.first?.samples.first?.map(\.value).first, 55, "the CPU card shows the CPU readings")
        XCTAssertEqual(memory.lines.first?.samples.first?.map(\.value).first, 63, "the Memory card shows the memory readings")
        XCTAssertEqual(memory.lines.map(\.dashed), [false], "a line alone needs no dash")
        XCTAssertEqual(cpu.gridLabels, ["0%", "50%", "100%"])
        XCTAssertEqual(memory.gridLabels, ["0%", "50%", "100%"])
        XCTAssertTrue(cpu.isDescendant(of: try find(view, "reports.card.cpuUsage")))
        XCTAssertTrue(memory.isDescendant(of: try find(view, "reports.card.memoryUsage")))
    }

    func testTheCardsAreTitledCPUAndMemory() throws {
        let view = page()
        for (card, title) in [("reports.card.cpuUsage", "CPU"), ("reports.card.memoryUsage", "Memory")] {
            let texts = descendants(try find(view, card)).compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertTrue(texts.contains(title), "\(card) is titled \(title): \(texts)")
        }
    }

    func testTheSharedCardIsGone() {
        let view = page()
        let ids = Set(descendants(view).map { $0.accessibilityIdentifier() })
        XCTAssertFalse(ids.contains("reports.card.usage"))
        XCTAssertFalse(ids.contains("reports.chart.usage"))
        let texts = descendants(view).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertFalse(texts.contains("CPU and memory"))
        XCTAssertTrue(descendants(view).compactMap { $0 as? ReportsSwatch }.allSatisfy { !$0.dashed }, "no dashed legend is left")
    }

    /// CPU and Memory split the left half of the row; Temperature keeps the right half.
    func testTheRowKeepsTemperatureAtItsWidth() throws {
        for width in [756, 856, 1096] as [CGFloat] {
            let view = page(width: width)
            func frame(_ id: String) throws -> CGRect {
                let card = try find(view, id)
                return card.convert(card.bounds, to: view)
            }
            let cpu = try frame("reports.card.cpuUsage"), memory = try frame("reports.card.memoryUsage")
            let temperature = try frame("reports.card.temperature"), charge = try frame("reports.card.charge")
            let tag = "\(width)"
            XCTAssertEqual(cpu.minY, memory.minY, accuracy: 0.5, "\(tag) same top")
            XCTAssertEqual(cpu.minY, temperature.minY, accuracy: 0.5, "\(tag) one row")
            XCTAssertEqual(cpu.height, memory.height, accuracy: 0.5, "\(tag) same height")
            XCTAssertEqual(cpu.width, memory.width, accuracy: 0.5, "\(tag) equally wide")
            XCTAssertLessThan(cpu.maxX, memory.minX, "\(tag) CPU then Memory")
            XCTAssertLessThan(memory.maxX, temperature.minX, "\(tag) then Temperature")
            XCTAssertEqual(cpu.minX, charge.minX, accuracy: 0.5, "\(tag) the row starts at the page's edge")
            XCTAssertEqual(temperature.maxX, charge.maxX, accuracy: 0.5, "\(tag) and ends at it")
            XCTAssertEqual(temperature.width, (charge.width - 12) / 2, accuracy: 0.5, "\(tag) Temperature keeps half the row")
            XCTAssertEqual(memory.maxX, temperature.minX - 12, accuracy: 0.5, "\(tag) the usual gap")
        }
    }

    func testBothChartsShowTheUsageNoteWithoutReadings() throws {
        let view = page(usage: false)
        XCTAssertEqual(try chart(view, "reports.chart.cpu").emptyText, "No readings yet")
        XCTAssertEqual(try chart(view, "reports.chart.memory").emptyText, "No readings yet")
    }

    /// The narrower charts show fewer time labels, so no two labels touch; a wide chart keeps them all.
    /// The plot is taken as the chart's width less 40 pt for the scale's labels, more than they use.
    func testTimeLabelsNeverRunIntoEachOther() throws {
        let font = NSFont.systemFont(ofSize: 10)
        func width(_ text: String) -> CGFloat { ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width) }
        for days in [1.0, 7, 30] {
            for pageWidth in [756, 856, 1096] as [CGFloat] {
                let view = page(width: pageWidth, days: days)
                for name in ["charge", "cpu", "memory", "temperature"] {
                    let chart = try chart(view, "reports.chart.\(name)")
                    let axis = chart.chartModel.xAxis, duration = days * 86_400
                    let plot = chart.bounds.width - 40
                    let tag = "\(days)d \(pageWidth) \(name)"
                    XCTAssertFalse(axis.isEmpty, "\(tag) keeps at least one label")
                    for (a, b) in zip(axis, axis.dropFirst()) {
                        let gap = CGFloat(b.date.timeIntervalSince(a.date) / duration) * plot
                        XCTAssertGreaterThanOrEqual(gap, (width(a.label) + width(b.label)) / 2 + 4, "\(tag) \(a.label) touches \(b.label)")
                    }
                }
            }
        }
        let wide = try chart(page(width: 856), "reports.chart.charge")
        XCTAssertEqual(wide.chartModel.xAxis.map(\.label), ["08:00", "14:00", "20:00", "02:00"], "a wide chart keeps every label (UTC)")
    }

    /// Each card has its own readout row, which shows its chart's value in full at the minimum width.
    func testEachCardHasItsOwnReadout() throws {
        let view = page(width: 756)
        for name in ["cpu", "memory"] {
            let chart = try chart(view, "reports.chart.\(name)")
            let label = try XCTUnwrap(try find(view, "reports.chart.\(name).readout") as? NSTextField)
            XCTAssertTrue(label.isDescendant(of: try find(view, "reports.card.\(name)Usage")), "\(name) readout in its card")
            chart.hover(at: Self.start.addingTimeInterval(3 * 3600 + 100))
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(label.stringValue, chart.readout?.text, name)
            XCTAssertTrue(label.stringValue.hasSuffix(name == "cpu" ? "55%" : "63%"), "\(name): \(label.stringValue)")
            XCTAssertGreaterThanOrEqual(label.frame.width, label.fittingSize.width, "\(name) readout fits at 756")
            chart.hover(at: nil)
        }
    }
}

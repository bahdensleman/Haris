import XCTest
import AppKit
import BatteryBarCore
@testable import BatteryBar

/// HIG fix 2 (Issue #191): charts and numbers read the same way everywhere.
/// Readings are synthetic; nothing reads the owner's sensors, battery or history.
final class ChartsNumbersTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private static let day = DateInterval(start: start, duration: 86_400)
    private func samples(_ values: [Double]) -> [[ReportsSample]] {
        [values.enumerated().map { ReportsSample(at: Self.start.addingTimeInterval(Double($0.offset) * 3_600), value: $0.element) }]
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func chart(_ view: NSView, _ id: String) throws -> ReportsChartView {
        try XCTUnwrap(descendants(view).first { $0.accessibilityIdentifier() == id } as? ReportsChartView, id)
    }
    private func reportsView() -> ReportsView {
        var model = ReportsPageModel()
        model.range = Self.day
        model.charge = samples([80, 70, 60]); model.cpu = samples([20, 40, 30]); model.memory = samples([50, 55, 52])
        model.temperature = samples([40, 45, 42])
        model.healthRange = Self.day; model.health = samples([98, 99])
        let view = ReportsView()
        view.apply(model)
        return view
    }

    // MARK: - M2: gridline labels describe the data

    func testANarrowScaleLabelsItsMiddleGridlineWithItsRealValue() throws {
        let health = try chart(reportsView(), "reports.chart.health")
        XCTAssertEqual(health.gridLabels, ["97%", "98.5%", "100%"], "The middle of 97–100% is 98.5%, never 99%")
        let usage = try chart(reportsView(), "reports.chart.cpu")
        XCTAssertEqual(usage.gridLabels, ["0%", "50%", "100%"], "Whole values keep no decimal")
        XCTAssertEqual(health.chartModel.yAxis.map(\.label), health.gridLabels, "The hosted chart receives the actual grid labels")
        XCTAssertEqual(usage.chartModel.yAxis.map(\.label), usage.gridLabels, "The usage chart receives the actual grid labels")
    }

    // MARK: - M3: axis labels are readable

    private static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                            .accessibilityHighContrastDarkAqua]
    private static func isDark(_ name: NSAppearance.Name) -> Bool {
        name == .darkAqua || name == .accessibilityHighContrastDarkAqua
    }
    private static func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    private static func luminance(_ c: NSColor) -> CGFloat {
        0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }
    /// WCAG contrast of `color` drawn over the opaque `background`, resolved in `name`.
    private static func contrast(_ color: NSColor, over background: NSColor, in name: NSAppearance.Name) -> CGFloat {
        var ratio: CGFloat = 0
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            let f = color.usingColorSpace(.sRGB)!, b = background.usingColorSpace(.sRGB)!, a = f.alphaComponent
            let shown = NSColor(srgbRed: f.redComponent * a + b.redComponent * (1 - a),
                                green: f.greenComponent * a + b.greenComponent * (1 - a),
                                blue: f.blueComponent * a + b.blueComponent * (1 - a), alpha: 1)
            let x = luminance(shown), y = luminance(b)
            ratio = (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        return ratio
    }

    func testChartAxisLabelsReachTextContrastOnCardsInEveryAppearance() {
        for name in Self.appearances {
            let dark = Self.isDark(name)
            for (place, background) in [("card", OverviewPalette.card(dark)), ("pane", OverviewPalette.pane(dark))] {
                let ratio = Self.contrast(ReportsChartView.labelColor, over: background, in: name)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name.rawValue) \(place): \(ratio)")
            }
        }
    }

    func testTheChartDrawsWithTheMeasuredColors() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let reports = try String(contentsOf: root.appendingPathComponent("Sources/BatteryBar/Reports/ReportsView.swift"), encoding: .utf8)
        XCTAssertFalse(reports.contains("tertiaryLabelColor"), "Reports draws no text in the faintest label color")
        let usage = try chart(reportsView(), "reports.chart.memory")
        XCTAssertEqual(usage.chartModel.labelColor, ReportsChartView.labelColor, "Axis labels use the measured color")
        // Issue #442: no Reports chart shares two lines any more; the hosted chart still draws a dashed line dashed.
        let dashed = ReportsChartView(id: "dashed")
        dashed.show(range: Self.day, lines: [ReportsChartLine(samples([1, 2]), .black), ReportsChartLine(samples([3, 4]), .black, dashed: true)],
                    bands: [], scale: nil, suffix: "", empty: nil)
        XCTAssertEqual(dashed.chartModel.series.map(\.dashed), [false, true], "The chart draws a dashed line dashed")
    }

    // MARK: - S6: one color per reading

    private func sparklineColors() -> [String: NSColor] {
        let sources = SourceID.allCases.map { FakeSource($0) }
        var now = 0.0
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { now }),
                                            startPulse: { _ in {} }, clock: { now })
        let controller = OverviewController(runtime: runtime, clock: { now })
        now = 1
        var colors: [String: NSColor] = [:]
        for case let line as SparklineView in descendants(controller.view) {
            if let id = line.accessibilityIdentifier().split(separator: ".").last { colors[String(id)] = line.strokeColor }
        }
        return colors
    }

    func testOverviewAndReportsGiveEachReadingTheSameColor() throws {
        let view = reportsView()
        let overview = sparklineColors()
        XCTAssertEqual(try chart(view, "reports.chart.cpu").lines.map(\.color), [OverviewPalette.cpu])
        XCTAssertEqual(try chart(view, "reports.chart.memory").lines.map(\.color), [OverviewPalette.memory])
        XCTAssertEqual(try chart(view, "reports.chart.temperature").lines.map(\.color), [OverviewPalette.temperature])
        XCTAssertEqual(try chart(view, "reports.chart.charge").lines.map(\.color), [OverviewPalette.charge])
        XCTAssertEqual(try chart(view, "reports.chart.health").lines.map(\.color), [OverviewPalette.charge])
        XCTAssertEqual(overview["cpu"], OverviewPalette.cpu)
        XCTAssertEqual(overview["memory"], OverviewPalette.memory)
        XCTAssertNil(overview["temperature"], "No temperature chart on the Overview since Issue #491")
        XCTAssertEqual(overview["download"], OverviewPalette.network)
        XCTAssertEqual(overview["upload"], OverviewPalette.network)
    }

    func testNoColorMeansTwoReadings() {
        let colors = [OverviewPalette.cpu, OverviewPalette.memory, OverviewPalette.temperature,
                      OverviewPalette.network, OverviewPalette.charge].map { $0.usingColorSpace(.sRGB)! }
        for i in colors.indices { for j in colors.indices where i < j {
            let a = colors[i], b = colors[j]
            let distance = abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                + abs(a.blueComponent - b.blueComponent)
            XCTAssertGreaterThan(distance, 0.3, "Readings \(i) and \(j) look alike")
        } }
    }

    // MARK: - S7: one temperature format

    func testEveryPlaceWritesATemperatureTheSameWay() {
        XCTAssertEqual(Fmt.temperature(30.5, unit: .celsius), "31 °C")
        XCTAssertEqual(Fmt.temperature(30.4, unit: .celsius), "30 °C")
        XCTAssertEqual(Fmt.temperature(30.5, unit: .fahrenheit), "87 °F")
        XCTAssertEqual(Fmt.temperature(nil, unit: .celsius), "–")
        for unit in [TemperatureUnit.celsius, .fahrenheit] {
            let overview = OverviewFormat(temperatureUnit: unit)
            for celsius in [-0.4, 0, 30.5, 31.5, 64.6, 99.5] {
                let reading = OverviewReading.value(celsius, displayTime: Self.start, isStale: false)
                let shared = Fmt.temperature(celsius, unit: unit)
                XCTAssertEqual(overview.text(reading, unit: .celsius), shared, "Overview \(celsius) \(unit)")
                XCTAssertEqual(ReportsText.temperature(celsius, unit: unit), shared, "Reports \(celsius) \(unit)")
            }
        }
    }

    // MARK: - S8: the plug-in card is a count

    func testThePlugInCardCountsTimes() {
        XCTAssertEqual(ReportsText.times(0), "0 times")
        XCTAssertEqual(ReportsText.times(1), "1 time")
        XCTAssertEqual(ReportsText.times(3), "3 times")
    }

    // MARK: - S9: lines differ by more than color

    /// Issue #442: CPU and Memory each have their own titled chart, so every Reports chart has one solid line.
    func testEveryReportsChartHasOneSolidLine() throws {
        let view = reportsView()
        for id in ["reports.chart.charge", "reports.chart.cpu", "reports.chart.memory", "reports.chart.temperature", "reports.chart.health"] {
            XCTAssertEqual(try chart(view, id).lines.map(\.dashed), [false], id)
        }
    }
}

import AppKit
import SwiftUI
import ObjectiveC
import XCTest
import BatteryBarCore
@testable import BatteryBar

// Issue #257: synthetic observations only. The model is the input to the hosted
// Chart, not a second test-only reconstruction of its data. No windows/app launch.
private protocol ChartHostingView {}
extension NSHostingView: ChartHostingView {}

final class SwiftChartsTests: XCTestCase {
    private let blue = NSColor(srgbRed: 0.05, green: 0.35, blue: 0.95, alpha: 1)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func observation(_ time: Double, _ value: Double, segment: UInt64 = 0,
                             unit: MetricUnit = .percent) -> HistoryObservation {
        let id = MetricCatalog.standard.resolve(unit == .percent ? "cpu.usage" : "network.download-rate")!
        let sample = MetricSample(id: id, unit: unit, state: .available(FiniteNumber(value)!),
                                  capturedAt: time, displayTime: Date(timeIntervalSince1970: time))!
        return HistoryObservation(at: time, segment: segment, content: .value(sample))
    }

    private func spark(_ observations: [HistoryObservation]? = nil, window: HistoryWindow = .oneMinute,
                       now: Double = 400) -> SparklineView {
        let view = SparklineView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        view.strokeColor = blue
        view.update(observations: observations ?? [observation(345, 20), observation(370, 70), observation(395, 40)],
                    window: window, now: now)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func hosts(_ view: NSView) -> [NSView] {
        view.subviews.filter { $0 is ChartHostingView }
    }

    private func samples(_ values: [Double], offset: Double = 0) -> [ReportsSample] {
        values.enumerated().map { ReportsSample(at: start.addingTimeInterval(offset + Double($0.offset) * 300), value: $0.element) }
    }

    private func report(_ lines: [ReportsChartLine]? = nil, bands: [DateInterval] = [],
                        scale: ClosedRange<Double>? = nil, suffix: String = "%", empty: String? = nil,
                        range: DateInterval? = nil, calendar: Calendar? = nil) -> ReportsChartView {
        let view = ReportsChartView(id: "reports.chart.synthetic")
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 160)
        if let calendar { view.calendar = calendar }
        view.show(range: range ?? DateInterval(start: start, duration: 86_400),
                  lines: lines ?? [ReportsChartLine([samples([20, 70, 40])], blue)],
                  bands: bands, scale: scale, suffix: suffix, empty: empty)
        view.layoutSubtreeIfNeeded()
        return view
    }

    // Issue #426 (owner, 2026-10-25): Overview sparklines moved to Core Animation layers; see SparklineLayersTests.
    func testSparklineKeepsItsIdentifierAndHostsNoChart() {
        let view = spark()
        XCTAssertEqual(hosts(view).count, 0, "Overview sparklines draw with layers, not a Swift Charts host")
        XCTAssertEqual(view.accessibilityIdentifier(), "overview.sparkline")
    }

    func testReportsHostsOneChart() {
        let view = report()
        XCTAssertEqual(hosts(view).count, 1, "Reports must contain one NSHostingView for Swift Charts")
        XCTAssertEqual(view.accessibilityIdentifier(), "reports.chart.synthetic")
    }

    func testSparklineSeriesNeverJoinGapsSegmentChangesOrBackwardTime() {
        let input = [observation(341, 10), observation(342, 20),
                     HistoryObservation(at: 343, segment: 0, content: .gap(.missing)),
                     observation(344, 30), observation(345, 40, segment: 1),
                     observation(344, 50, segment: 1), observation(346, 60, segment: 1)]
        let view = spark(input)
        let expected: [[SparklinePoint]] = [[.init(at: 341, value: 10), .init(at: 342, value: 20)],
            [.init(at: 344, value: 30)], [.init(at: 345, value: 40)],
            [.init(at: 344, value: 50), .init(at: 346, value: 60)]]
        XCTAssertEqual(view.chartModel.series.map(\.points), expected, "Each contiguous run needs its own chart series")
        XCTAssertEqual(view.chartModel.series.map(\.points), view.segments, "Hosted data must match the admitted observations")
        XCTAssertEqual(Set(view.chartModel.series.map(\.id)).count, 4, "Distinct runs need distinct Swift Charts series IDs")
        XCTAssertEqual(view.chartModel.series.map(\.mark), [.line, .point, .point, .line])
        for series in view.chartModel.series {
            if series.points.count == 1 {
                XCTAssertEqual(series.areaFill, .none, "Singleton runs do not invent filled spans")
            } else if case let .verticalGradient(top, bottom) = series.areaFill {
                XCTAssertTrue(top > bottom && top < 1 && bottom >= 0, "Every line segment needs a soft fading fill")
            } else {
                XCTFail("Every line segment needs its own gradient fill, without filling gaps")
            }
        }
    }

    func testSingleSparklineSampleUsesPointWithoutArea() {
        let model = spark([observation(370, 42)]).chartModel
        XCTAssertEqual(model.series.map(\.mark), [.point], "A single sample must produce a PointMark")
        XCTAssertEqual(model.series.map(\.areaFill), [.none], "A single sample must not invent an area or a connecting line")
        XCTAssertEqual(model.series.flatMap(\.points), [.init(at: 370, value: 42)])
    }

    func testPercentSparklineDomainIsAlwaysZeroToOneHundred() {
        for values in [[20.0, 30], [42, 42], [0, 100]] {
            let model = spark(values.enumerated().map { observation(350 + Double($0.offset), $0.element) }).chartModel
            XCTAssertEqual(model.yDomain, 0...100, "Percent scale must not auto-zoom: \(values)")
        }
    }

    func testNonPercentSparklineUsesMeasuredMinimumAndMaximum() {
        let model = spark([observation(350, 120, unit: .bytesPerSecond),
                           observation(380, 480, unit: .bytesPerSecond)]).chartModel
        XCTAssertEqual(model.yDomain, 120...480, "Non-percent charts use the observed min...max")
    }

    func testConstantNonPercentSparklineHasFiniteNonzeroDomainContainingValue() {
        for value in [0.0, -5, 42, 1e20] {
            let model = spark([observation(350, value, unit: .bytesPerSecond),
                               observation(380, value, unit: .bytesPerSecond)]).chartModel
            XCTAssertTrue(model.yDomain.contains(value), "Degenerate domain must contain \(value)")
            XCTAssertTrue(model.yDomain.lowerBound.isFinite && model.yDomain.upperBound.isFinite,
                          "Degenerate domain endpoints must be finite: \(value)")
            XCTAssertGreaterThan(model.yDomain.upperBound, model.yDomain.lowerBound,
                                 "Degenerate range must be widened for Swift Charts: \(value)")
        }
    }

    func testSparklineXDomainIsSelectedWindowAndExcludesOutsideSamples() {
        for (window, lower) in [(HistoryWindow.oneMinute, 340.0), (.fiveMinutes, 100.0)] {
            let model = spark([observation(lower - 1, 1), observation(lower, 2),
                               observation(400, 3), observation(401, 4)], window: window).chartModel
            XCTAssertEqual(model.xDomain, lower...400, "Use the selected window, not the first/last sample")
            XCTAssertEqual(model.series.flatMap(\.points).map(\.at), [lower, 400], "Both window edges are included; outside data is excluded")
            let sparse = spark([observation(lower + 10, 2), observation(390, 3)], window: window).chartModel
            XCTAssertEqual(sparse.xDomain, lower...400, "Sparse data must not shrink either selected window")
        }
    }

    func testSparklineChartInputKeepsThreeHundredObservationBound() {
        let input = (0..<400).map { observation(100 + Double($0) / 2, Double($0)) }
        let model = spark(input, window: .fiveMinutes).chartModel
        XCTAssertEqual(model.series.flatMap(\.points).count, 300, "Hosting must not bypass the 300-observation work bound")
        XCTAssertEqual(model.series.flatMap(\.points).first?.at, 150)
        XCTAssertEqual(model.series.flatMap(\.points).last?.at, 299.5)
    }

    func testSparklineUsesSmoothLinesVerticalAreaFillHiddenAxesAndConfiguredColor() throws {
        let view = spark()
        let model = view.chartModel
        XCTAssertTrue([SparklineInterpolation.catmullRom, .monotone].contains(model.interpolation), "Sparkline interpolation must be smooth")
        XCTAssertTrue(model.axesHidden, "Card sparklines have no axes")
        XCTAssertEqual(model.strokeColor, blue, "Line and gradient use the supplied strokeColor")
        XCTAssertEqual(model.series.map(\.mark), [.line], "Multiple samples produce a LineMark series")
        let series = try XCTUnwrap(model.series.first, "A nonempty sparkline needs an area-bearing series")
        guard case let .verticalGradient(top, bottom) = series.areaFill else {
            return XCTFail("A sparkline line needs a vertical gradient area fill")
        }
        XCTAssertGreaterThan(top, bottom, "Area fades toward the baseline")
        XCTAssertGreaterThan(top, 0); XCTAssertLessThan(top, 1, "Fill stays soft, not opaque")
        XCTAssertGreaterThanOrEqual(bottom, 0)
        view.strokeColor = .systemOrange
        XCTAssertEqual(view.chartModel.strokeColor, .systemOrange, "Changing strokeColor updates the chart model without new data")
    }

    func testOneHundredUpdatesReuseTheSameLayers() {
        let view = spark()
        let originalLayers = [view.contentLayer, view.lineLayer, view.areaLayer, view.dotLayer].map(ObjectIdentifier.init)
        let originalSubviews = view.subviews.map(ObjectIdentifier.init)
        var changedHost = false, staleUpdates = 0
        for index in 0..<100 {
            let now = 401 + Double(index)
            view.update(observations: [observation(now - 1, Double(index))], window: .oneMinute, now: now)
            view.layoutSubtreeIfNeeded()
            if view.subviews.map(ObjectIdentifier.init) != originalSubviews
                || [view.contentLayer, view.lineLayer, view.areaLayer, view.dotLayer].map(ObjectIdentifier.init) != originalLayers {
                changedHost = true
            }
            if view.chartModel.series.flatMap(\.points) != [.init(at: now - 1, value: Double(index))] || view.chartModel.xDomain != (now - 60)...now {
                staleUpdates += 1
            }
        }
        XCTAssertFalse(changedHost, "All 100 data updates reuse the same layers and subviews")
        XCTAssertEqual(staleUpdates, 0, "The model must receive every replacement value and window")
    }

    func testReportsSeriesPreserveEachLineSegmentStyleAndSinglePoint() {
        let a = samples([20, 30]), b = samples([40], offset: 3_600), c = samples([60, 80]), d = samples([90], offset: 7_200)
        let model = report([ReportsChartLine([a, [], b], blue),
                            ReportsChartLine([c, d], .systemOrange, dashed: true)]).chartModel
        XCTAssertEqual(model.series.map(\.points), [a, b, c, d], "Each nonempty line/segment is a separate chart series")
        XCTAssertEqual(model.series.map(\.lineIndex), [0, 0, 1, 1])
        XCTAssertEqual(model.series.map(\.segmentIndex), [0, 2, 0, 1])
        XCTAssertEqual(Set(model.series.map(\.id)).count, 4, "Series IDs cannot collide across lines or gaps")
        XCTAssertEqual(model.series.map(\.mark), [.line, .point, .line, .point], "Singleton segments use PointMarks")
        XCTAssertEqual(model.series.map(\.dashed), [false, false, true, true], "Dashed style belongs to every segment of its line")
        XCTAssertEqual(model.series.map(\.color), [blue, blue, .systemOrange, .systemOrange])
    }

    func testReportsExposeChargingRectangleBandsAndSelectedDomain() {
        let range = DateInterval(start: start, duration: 86_400)
        let bands = [DateInterval(start: start.addingTimeInterval(600), duration: 1_200),
                     DateInterval(start: start.addingTimeInterval(3_600), duration: 600)]
        let model = report(bands: bands, scale: 0...100, range: range).chartModel
        XCTAssertEqual(model.bands, bands, "Charging spans must become RectangleMarks, not joined line data")
        XCTAssertEqual(model.xDomain, range, "Reports plot the selected period, not just observed times")
        XCTAssertTrue(model.showsChart, "Nonempty Reports data must show the chart")
    }

    func testReportsFixedScaleAndGridValuesAreUnchanged() {
        let view = report(scale: 0...100)
        XCTAssertEqual(view.chartModel.yDomain, 0...100)
        XCTAssertEqual(view.chartModel.yAxis.map(\.value), [0, 50, 100], "Exactly three axis marks at the existing grid values")
        XCTAssertEqual(view.chartModel.yAxis.map(\.label), ["0%", "50%", "100%"])
        XCTAssertEqual(view.chartModel.yAxis.map(\.label), view.gridLabels)
        XCTAssertEqual(view.chartModel.labelColor, ReportsChartView.labelColor, "Axis marks keep the existing readable label color")
    }

    func testReportsPaddedScaleAndFractionalGridLabelsAreUnchanged() {
        let cases: [([Double], String, ClosedRange<Double>, [Double], [String])] = [
            ([98, 99], "%", 97...100, [97, 98.5, 100], ["97%", "98.5%", "100%"]),
            ([40, 60], " °C", 37...63, [37, 50, 63], ["37 °C", "50 °C", "63 °C"]),
            ([42, 42], " °C", 41...43, [41, 42, 43], ["41 °C", "42 °C", "43 °C"])
        ]
        for (values, suffix, scale, ticks, labels) in cases {
            let view = report([ReportsChartLine([samples(values)], blue)], suffix: suffix)
            XCTAssertEqual(view.chartModel.yDomain, scale, "Preserve 15%/minimum-one padding for \(values)")
            XCTAssertEqual(view.chartModel.yAxis.map(\.value), ticks, "Grid values for \(values)")
            XCTAssertEqual(view.chartModel.yAxis.map(\.label), labels, "Grid labels for \(values)")
            XCTAssertEqual(view.chartModel.yAxis.map(\.label), view.gridLabels)
        }
    }

    func testReportsPercentPaddingClampsAtZeroAndTwoHundred() {
        let view = report([ReportsChartLine([samples([1, 199])], blue)])
        XCTAssertEqual(view.chartModel.yDomain, 0...200, "Raw capacity padding clamps to 0...200%, not 0...100%")
        XCTAssertEqual(view.chartModel.yAxis.map(\.value), [0, 100, 200])
        XCTAssertEqual(view.chartModel.yAxis.map(\.label), ["0%", "100%", "200%"])
        let fixed = report([ReportsChartLine([samples([1, 199])], blue)], scale: 20...180)
        XCTAssertEqual(fixed.chartModel.yDomain, 20...180, "Explicit scales take priority over automatic percentage padding")
    }

    func testReportsEmptyDataRetainsFallbackScale() {
        let model = report([], suffix: "").chartModel
        XCTAssertEqual(model.yDomain, 0...100, "No values retains the existing fallback scale")
        XCTAssertEqual(model.yAxis.map(\.value), [0, 50, 100])
    }

    private func calendarFixture() -> Calendar {
        var calendar = Calendar(identifier: .buddhist)
        calendar.timeZone = TimeZone(secondsFromGMT: 20_700)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func date(_ day: Int, hour: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: 2569, month: 10, day: day, hour: hour))!
    }

    private func labels(_ dates: [Date], format: String, calendar: Calendar) -> [String] {
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format
        return dates.map(formatter.string(from:))
    }

    func testReportsOneDayAxisUsesSixHourLabelsInSuppliedCalendar() {
        let calendar = calendarFixture(), first = date(10, hour: 3, calendar: calendar)
        let range = DateInterval(start: first, duration: 86_400)
        let expected = [3, 9, 15, 21].map { date(10, hour: $0, calendar: calendar) }
        let model = report(range: range, calendar: calendar).chartModel
        XCTAssertEqual(model.xAxis.map(\.date), expected, "One-day labels start at the range start and advance six hours")
        XCTAssertEqual(model.xAxis.map(\.label), labels(expected, format: "HH:mm", calendar: calendar), "Use the injected calendar/time zone")
    }

    func testReportsMultiDayAxisUsesDayStartsInSuppliedCalendar() {
        let calendar = calendarFixture(), first = date(10, hour: 3, calendar: calendar)
        let range = DateInterval(start: first, duration: 7 * 86_400)
        let expected = [11, 13, 15, 17].map { date($0, hour: 0, calendar: calendar) }
        let model = report(range: range, calendar: calendar).chartModel
        XCTAssertEqual(model.xAxis.map(\.date), expected, "Seven-day labels start at the next local midnight, every two days")
        XCTAssertEqual(model.xAxis.map(\.label), labels(expected, format: "d MMM", calendar: calendar), "Use the injected calendar/time zone")
    }

    func testReportsEmptyTextReplacesChartAndCanReturnToData() {
        let view = report(empty: "No synthetic history")
        XCTAssertEqual(view.chartModel.emptyText, "No synthetic history", "Empty text must reach the hosted presentation")
        XCTAssertFalse(view.chartModel.showsChart, "Empty text replaces the chart even if stale data exists")
        XCTAssertTrue(view.chartModel.series.isEmpty, "No marks behind the empty message")
        view.show(range: DateInterval(start: start, duration: 86_400), lines: [ReportsChartLine([samples([20, 30])], blue)],
                  bands: [], scale: 0...100, suffix: "%", empty: nil)
        XCTAssertNil(view.chartModel.emptyText)
        XCTAssertTrue(view.chartModel.showsChart, "New data replaces the empty message")
        XCTAssertEqual(view.chartModel.series.count, 1)
        view.show(range: DateInterval(start: start, duration: 86_400), lines: [], bands: [], scale: nil, suffix: "", empty: "")
        XCTAssertEqual(view.chartModel.emptyText, "", "An empty string is distinct from no empty-state override")
        XCTAssertFalse(view.chartModel.showsChart)
    }

    // Capture an entire subtree (including NSHostingView), never just draw(_:).
    private func bluePixels(_ rep: NSBitmapImageRep) -> Int {
        var count = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.1 else { continue }
            if c.blueComponent > c.redComponent + 0.2 && c.blueComponent > c.greenComponent + 0.2 { count += 1 }
        } }
        return count
    }

    private func assertRender(_ appearanceName: NSAppearance.Name, file: StaticString = #filePath, line: UInt = #line) throws {
        let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
        let view = spark()
        view.appearance = appearance
        appearance.performAsCurrentDrawingAppearance {
            guard let rep = ovBitmap(of: view) else { return XCTFail("Populated chart bitmap missing", file: file, line: line) }
            XCTAssertGreaterThan(bluePixels(rep), 0, "\(appearanceName.rawValue): populated sparkline paints stroke-family pixels inside its frame", file: file, line: line)
            view.update(observations: [], window: .oneMinute, now: 400)
            view.layoutSubtreeIfNeeded()
            guard let empty = ovBitmap(of: view) else { return XCTFail("Empty chart bitmap missing", file: file, line: line) }
            XCTAssertEqual(bluePixels(empty), 0, "\(appearanceName.rawValue): empty sparkline paints no stale line or fill", file: file, line: line)
        }
    }

    func testOffscreenSparklineAndEmptyStateInLightAppearance() throws { try assertRender(.aqua) }
    func testOffscreenSparklineAndEmptyStateInDarkAppearance() throws { try assertRender(.darkAqua) }

    // A chart wrapper delegates rendering to its hosting subview. Compare the
    // Objective-C draw implementation with NSView, without calling legacy draw
    // or coupling acceptance to a particular path/pixel layout.
    private func assertInheritsDrawing(_ type: NSView.Type, _ message: String,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        let selector = #selector(NSView.draw(_:))
        let method = try XCTUnwrap(class_getInstanceMethod(type, selector))
        let inherited = try XCTUnwrap(class_getInstanceMethod(NSView.self, selector))
        let actual = unsafeBitCast(method_getImplementation(method), to: UnsafeRawPointer.self)
        let expected = unsafeBitCast(method_getImplementation(inherited), to: UnsafeRawPointer.self)
        XCTAssertTrue(actual == expected, message, file: file, line: line)
    }

    func testSparklineDoesNotAlsoStrokeItsOwnLegacyPath() throws {
        try assertInheritsDrawing(SparklineView.self, "Sparkline draws through its layers, never its own draw(_:)")
    }

    func testReportsDoesNotAlsoStrokeItsOwnLegacyPath() throws {
        try assertInheritsDrawing(ReportsChartView.self, "Reports must delegate chart drawing to its Swift Charts host")
    }

    func testReportsUpdatesDisableAnimations() {
        let view = report()
        var animatedUpdates = 0
        for value in [20.0, 40, 60] {
            view.show(range: DateInterval(start: start, duration: 86_400),
                      lines: [ReportsChartLine([samples([value])], blue)], bands: [], scale: 0...100, suffix: "%", empty: nil)
            if !view.chartUpdateTransaction.disablesAnimations || view.chartUpdateTransaction.animation != nil { animatedUpdates += 1 }
        }
        XCTAssertEqual(animatedUpdates, 0, "Reports updates must also disable animations with animation nil")
    }
}

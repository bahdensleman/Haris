import AppKit
import SwiftUI
import XCTest
@testable import BatteryBar

// Issue #368: the Reports charts' hover readout. Synthetic samples and an
// injected calendar only; the tests call hover(at:) directly, with no windows,
// run loops or real mouse events.
private protocol HoverChartHost {}
extension NSHostingView: HoverChartHost {}

final class ReportsChartHoverTests: XCTestCase {
    private let blue = NSColor(srgbRed: 0.05, green: 0.35, blue: 0.95, alpha: 1)
    private let red = NSColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1)

    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }()
    /// 2026-10-10 03:00:00 in the fixture calendar.
    private var start: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 10, hour: 3))! }
    private var day: DateInterval { DateInterval(start: start, duration: 86_400) }

    private func samples(_ values: [Double], step: Double = 300, offset: Double = 0) -> [ReportsSample] {
        values.enumerated().map { ReportsSample(at: start.addingTimeInterval(offset + Double($0.offset) * step), value: $0.element) }
    }

    private func report(lines: [ReportsChartLine]? = nil, bands: [DateInterval] = [],
                        scale: ClosedRange<Double>? = 0...100, suffix: String = "%", empty: String? = nil,
                        range: DateInterval? = nil, tolerance: TimeInterval? = nil,
                        showsTime: Bool? = nil) -> ReportsChartView {
        let view = ReportsChartView(id: "reports.chart.synthetic")
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 160)
        view.calendar = calendar
        if let tolerance { view.hoverTolerance = tolerance }
        if let showsTime { view.hoverShowsTime = showsTime }
        view.show(range: range ?? day, lines: lines ?? [ReportsChartLine([samples([20, 70, 40])], blue)],
                  bands: bands, scale: scale, suffix: suffix, empty: empty)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func hosts(_ view: NSView) -> [NSView] {
        view.subviews.filter { $0 is HoverChartHost }
    }

    private func assertDots(_ hover: ReportsChartHover?, _ expected: [ReportsChartHover.Dot],
                            file: StaticString = #filePath, line: UInt = #line) {
        let dots = hover?.dots ?? []
        XCTAssertEqual(dots.count, expected.count, "One dot per shown entry", file: file, line: line)
        for (dot, want) in zip(dots, expected) {
            XCTAssertEqual(dot.at, want.at, "A dot sits on its sample's time", file: file, line: line)
            XCTAssertEqual(dot.y, want.y, accuracy: 0.001, "A dot sits on its sample's value", file: file, line: line)
            XCTAssertEqual(dot.color, want.color, "A dot has its line's colour", file: file, line: line)
        }
    }

    // MARK: - Lookup and text

    func testHoveringNearASampleShowsItsTimeAndValueAndMarksIt() {
        let view = report()
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertEqual(view.readout?.text, "03:05 · 70%", "The header shows the nearest sample's time and value")
        XCTAssertEqual(view.readout?.entries.count, 1, "One line gives one entry")
        let entry = view.readout?.entries.first
        XCTAssertEqual(entry?.sample, ReportsSample(at: start.addingTimeInterval(300), value: 70), "The nearest sample is shown")
        XCTAssertNil(entry?.name, "A single-line chart names no line")
        XCTAssertEqual(entry?.valueText, "70%", "The value carries the chart's unit")
        XCTAssertEqual(view.readout?.ruleTime, start.addingTimeInterval(300), "The rule snaps to the shown sample")
        XCTAssertEqual(view.readout?.hovered, start.addingTimeInterval(310), "The pointer's own time is kept")
        XCTAssertEqual(view.chartModel.hover?.ruleTime, start.addingTimeInterval(300), "The hosted chart draws the rule at the sample")
        assertDots(view.chartModel.hover, [.init(at: start.addingTimeInterval(300), y: 0.7, color: blue)])
    }

    func testValuesUseTheGridlineStyle() {
        XCTAssertEqual(ReportsChartView.valueText(41.26, suffix: "°C"), "41.3°C", "A fractional value keeps one decimal")
        XCTAssertEqual(ReportsChartView.valueText(100, suffix: "%"), "100%", "A whole value keeps no decimal")
        XCTAssertEqual(ReportsChartView.valueText(0.5, suffix: "%"), "0.5%", "A small fraction is not rounded away")
        let view = report(lines: [ReportsChartLine([samples([41.26, 43])], blue)], scale: nil, suffix: "°C")
        view.hover(at: start)
        XCTAssertEqual(view.readout?.text, "03:00 · 41.3°C", "The chart's readout uses the gridline style and unit")
    }

    func testLongerRangesShowTheDateBeforeTheTime() {
        let view = report(range: DateInterval(start: start, duration: 7 * 86_400))
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertEqual(view.readout?.text, "10 Oct 03:05 · 70%", "Ranges longer than a day name the date too")
    }

    func testADailyChartShowsOnlyTheDate() {
        let view = report(lines: [ReportsChartLine([samples([95, 97, 96], step: 86_400)], blue)],
                          range: DateInterval(start: start, duration: 30 * 86_400), tolerance: 43_200, showsTime: false)
        view.hover(at: start.addingTimeInterval(86_400 + 10 * 3_600))
        XCTAssertEqual(view.readout?.text, "11 Oct · 97%", "Daily readings show only their date")
        XCTAssertEqual(view.readout?.ruleTime, start.addingTimeInterval(86_400), "The rule snaps to the nearest day")
    }

    func testTwoLinesAreNamedInLineOrderAndAMissingOneIsLeftOut() {
        let view = report(lines: [ReportsChartLine([samples([20, 70, 40])], blue, name: "CPU"),
                                  ReportsChartLine([samples([50, 61])], red, dashed: true, name: "Memory")])
        view.hover(at: start.addingTimeInterval(300))
        XCTAssertEqual(view.readout?.text, "03:05 · CPU 70% · Memory 61%", "Both lines are named, in line order")
        XCTAssertEqual(view.readout?.entries.map(\.lineIndex), [0, 1], "Entries follow line order")
        XCTAssertEqual(view.readout?.entries.map(\.name), ["CPU", "Memory"])
        assertDots(view.chartModel.hover, [.init(at: start.addingTimeInterval(300), y: 0.7, color: blue),
                                           .init(at: start.addingTimeInterval(300), y: 0.61, color: red)])
        view.hover(at: start.addingTimeInterval(600))
        XCTAssertEqual(view.readout?.text, "03:10 · CPU 40%", "A line with nothing near the time is left out")
        XCTAssertEqual(view.readout?.entries.count, 1)
        assertDots(view.chartModel.hover, [.init(at: start.addingTimeInterval(600), y: 0.4, color: blue)])
    }

    func testHoveringAGapSaysNoReadingHere() {
        let view = report(lines: [ReportsChartLine([samples([20, 70, 40]), samples([30, 35], offset: 3_600)], blue)])
        view.hover(at: start.addingTimeInterval(1_800))
        XCTAssertEqual(view.readout?.text, "03:30 · No reading here", "A gap is not bridged to the nearest run")
        XCTAssertEqual(view.readout?.entries.isEmpty, true, "No entry inside a gap")
        XCTAssertEqual(view.readout?.ruleTime, start.addingTimeInterval(1_800), "The rule stays at the pointer in a gap")
        XCTAssertEqual(view.chartModel.hover, ReportsChartHover(ruleTime: start.addingTimeInterval(1_800), dots: []),
                       "A gap draws the rule with no dots")
    }

    func testTheToleranceReachesHalfAStepPastARunsEnd() {
        XCTAssertEqual(ReportsChartView(id: "x").hoverTolerance, 150, "Half the 5-minute step by default")
        let view = report()
        view.hover(at: start.addingTimeInterval(750))
        XCTAssertEqual(view.readout?.text, "03:10 · 40%", "Half a step past the last sample still reads it")
        view.hover(at: start.addingTimeInterval(751))
        XCTAssertEqual(view.readout?.text, "03:12 · No reading here", "Beyond half a step nothing was recorded")
        let wide = report(tolerance: 600)
        wide.hover(at: start.addingTimeInterval(751))
        XCTAssertEqual(wide.readout?.text, "03:10 · 40%", "A wider tolerance reaches further")
    }

    // MARK: - Clearing

    func testLeavingOrHoveringOutsideTheRangeClearsEverything() {
        let view = report()
        var calls: [ReportsChartReadout?] = []
        view.onReadoutChange = { calls.append($0) }
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertNotNil(view.readout, "Hovering a sample sets the readout")
        XCTAssertNotNil(view.chartModel.hover, "Hovering a sample draws the rule")
        view.hover(at: nil)
        XCTAssertNil(view.readout, "Leaving the chart clears the readout")
        XCTAssertNil(view.chartModel.hover, "Leaving the chart removes the rule")
        view.hover(at: start.addingTimeInterval(-1))
        XCTAssertNil(view.readout, "Before the range there is no readout")
        XCTAssertNil(view.chartModel.hover)
        view.hover(at: day.end.addingTimeInterval(1))
        XCTAssertNil(view.readout, "After the range there is no readout")
        XCTAssertNil(view.chartModel.hover)
        XCTAssertEqual(calls.map { $0 != nil }, [true, false], "Called on set and on clear only, not again while already nil")
        XCTAssertEqual(calls.first??.text, "03:05 · 70%", "The callback carries the new readout")
    }

    func testAnEmptyChartHasNoReadout() {
        let view = report(empty: "No synthetic history")
        var calls = 0
        view.onReadoutChange = { _ in calls += 1 }
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertNil(view.readout, "An empty chart has nothing to read")
        XCTAssertNil(view.chartModel.hover, "An empty chart draws no rule")
        XCTAssertEqual(calls, 0, "No change, no callback")
        // The same chart with data reads normally, so the nil above comes from the empty text.
        view.show(range: day, lines: [ReportsChartLine([samples([20, 70, 40])], blue)], bands: [],
                  scale: 0...100, suffix: "%", empty: nil)
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertEqual(view.readout?.text, "03:05 · 70%", "Once data is shown, hovering reads it")
    }

    func testNewDataWhileHoveringRecomputesTheReadout() {
        let view = report()
        var calls: [ReportsChartReadout?] = []
        view.onReadoutChange = { calls.append($0) }
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertEqual(view.readout?.text, "03:05 · 70%")
        view.show(range: day, lines: [ReportsChartLine([samples([20, 80, 40])], blue)], bands: [],
                  scale: 0...100, suffix: "%", empty: nil)
        XCTAssertEqual(view.readout?.text, "03:05 · 80%", "New data under a still pointer updates the readout")
        XCTAssertEqual(view.chartModel.hover?.dots.first?.y ?? -1, 0.8, accuracy: 0.001, "The dot follows the new value")
        XCTAssertEqual(calls.last??.text, "03:05 · 80%", "The header is told about the new readout")
        view.show(range: day, lines: [ReportsChartLine([samples([20, 80, 40])], blue)], bands: [],
                  scale: 0...100, suffix: "%", empty: "Gone")
        XCTAssertNil(view.readout, "Empty text clears the readout")
        XCTAssertNil(view.chartModel.hover, "Empty text removes the rule")
    }

    func testAnInvalidRangeWhileHoveringClearsTheReadout() {
        let view = report()
        var calls: [Bool] = []
        view.onReadoutChange = { calls.append($0 != nil) }
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertEqual(view.readout?.text, "03:05 · 70%")
        view.show(range: DateInterval(start: start, duration: 0), lines: [ReportsChartLine([samples([20, 70, 40])], blue)],
                  bands: [], scale: 0...100, suffix: "%", empty: nil)
        XCTAssertNil(view.readout, "A zero-length range clears the readout")
        XCTAssertNil(view.chartModel.hover, "A zero-length range removes the rule and dots")
        XCTAssertFalse(view.chartModel.showsChart, "A zero-length range shows no chart")
        XCTAssertEqual(calls, [true, false], "The header is told once that the readout is gone")
        view.hover(at: start.addingTimeInterval(310))
        XCTAssertNil(view.readout, "Hovering an invalid chart reads nothing")
        XCTAssertEqual(calls, [true, false], "No further callback while the readout stays nil")
    }

    func testLeavingTheWindowClearsTheReadout() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = report()
        window.contentView?.addSubview(view)
        var calls: [Bool] = []
        view.onReadoutChange = { calls.append($0 != nil) }
        view.hover(at: start + 310)
        XCTAssertEqual(view.readout?.text, "03:05 · 70%")
        view.removeFromSuperview()
        XCTAssertNil(view.readout, "A chart that leaves its window forgets the pointer")
        XCTAssertNil(view.chartModel.hover, "A chart that leaves its window removes the rule and dots")
        XCTAssertEqual(calls, [true, false], "The header is told once that the readout is gone")
        view.show(range: day, lines: [ReportsChartLine([samples([20, 70, 40])], blue)], bands: [],
                  scale: 0...100, suffix: "%", empty: nil)
        XCTAssertNil(view.readout, "Showing data again does not bring the old readout back")
        XCTAssertEqual(calls, [true, false], "No further callback after the chart left its window")
    }

    func testReadoutsWithTheSameContentAreEqualWhateverThePointerTime() {
        let entry = ReportsChartReadout.Entry(lineIndex: 0, name: nil, sample: ReportsSample(at: start + 300, value: 70),
                                              valueText: "70%")
        let first = ReportsChartReadout(hovered: start + 310, ruleTime: start + 300, timeText: "03:05", entries: [entry])
        let samePointerElsewhere = ReportsChartReadout(hovered: start + 290, ruleTime: start + 300, timeText: "03:05",
                                                       entries: [entry])
        let otherRule = ReportsChartReadout(hovered: start + 310, ruleTime: start + 310, timeText: "03:05", entries: [entry])
        XCTAssertEqual(first, samePointerElsewhere, "Readouts that show the same content are equal whatever the pointer time")
        XCTAssertNotEqual(first, otherRule, "Readouts whose rule differs are not equal")
    }

    func testMovingWithinTheSameSampleDoesNotCallTheHeaderAgain() {
        let view = report()
        var calls: [Bool] = []
        view.onReadoutChange = { calls.append($0 != nil) }
        view.hover(at: start + 310)
        view.hover(at: start + 320)
        view.hover(at: start + 290)
        XCTAssertEqual(calls, [true], "Moving within the same sample does not call the header again")
        XCTAssertEqual(view.readout?.hovered, start + 290, "The pointer's own time is still updated")
        view.hover(at: start + 610)
        XCTAssertEqual(calls, [true, true], "Reaching another sample calls the header")
    }

    func testHoverUpdatesReuseTheHostAndDisableAnimations() {
        let view = report()
        let originalHosts = hosts(view).map(ObjectIdentifier.init)
        XCTAssertEqual(originalHosts.count, 1, "A stable hosting view must exist before hovering")
        var changedHost = false, animatedUpdates = 0
        // 100 hovers cycling +600, +0, +300; the hundredth (index 99: 101 % 3 == 2) lands on +600.
        for index in 0..<100 {
            view.hover(at: start.addingTimeInterval(Double((index + 2) % 3) * 300))
            view.layoutSubtreeIfNeeded()
            if hosts(view).map(ObjectIdentifier.init) != originalHosts { changedHost = true }
            if !view.chartUpdateTransaction.disablesAnimations || view.chartUpdateTransaction.animation != nil { animatedUpdates += 1 }
        }
        XCTAssertFalse(changedHost, "All 100 hover updates reuse the same host")
        XCTAssertEqual(hosts(view).count, 1)
        XCTAssertEqual(animatedUpdates, 0, "Hover updates use a transaction with animations disabled")
        XCTAssertEqual(view.chartModel.hover?.ruleTime, start.addingTimeInterval(600), "The last hover reaches the hosted chart")
    }

    // MARK: - The Reports page

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testTheReportsPageWiresAReadoutLabelToEachChart() throws {
        var model = ReportsPageModel()
        model.calendar = calendar
        model.range = day
        model.charge = [samples([80, 70, 60])]
        model.cpu = [samples([20, 70, 40])]
        model.memory = [samples([50, 61])]
        model.temperature = [samples([40, 45, 42])]
        model.healthRange = DateInterval(start: start, duration: 30 * 86_400)
        model.health = [samples([98, 99], step: 86_400)]
        let page = ReportsView()
        page.apply(model)
        let all = descendants(page)
        let names = ["charge", "cpu", "memory", "temperature", "health"]
        var charts: [String: ReportsChartView] = [:]
        for name in names {
            charts[name] = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "reports.chart.\(name)" } as? ReportsChartView,
                                         "reports.chart.\(name)")
        }
        for name in ["charge", "cpu", "memory", "temperature"] {
            XCTAssertEqual(charts[name]?.hoverTolerance, 150, "\(name): half a 5-minute step")
            XCTAssertEqual(charts[name]?.hoverShowsTime, true, "\(name): shows the time")
        }
        XCTAssertEqual(charts["health"]?.hoverTolerance, 43_200, "The daily chart reaches half a day")
        XCTAssertEqual(charts["health"]?.hoverShowsTime, false, "The daily chart shows only the date")
        // Issue #442: CPU and Memory each have a chart of one line, so the readout names no line.
        XCTAssertEqual(charts["cpu"]?.lines.map(\.name), [nil], "A chart of one line names none")
        XCTAssertEqual(charts["memory"]?.lines.map(\.name), [nil], "A chart of one line names none")

        var labels: [String: NSTextField] = [:]
        for name in names {
            let id = "reports.chart.\(name).readout"
            labels[name] = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == id } as? NSTextField, id)
            XCTAssertEqual(labels[name]?.isHidden, false, "\(id) keeps its row before hovering")
            XCTAssertEqual(labels[name]?.stringValue, "", "\(id) is empty before hovering")
        }
        let usage = try XCTUnwrap(charts["cpu"]), label = try XCTUnwrap(labels["cpu"])
        usage.hover(at: start.addingTimeInterval(300))
        XCTAssertFalse(label.isHidden, "Hovering keeps the CPU readout shown")
        XCTAssertTrue(label.stringValue.hasSuffix(" · 70%"), "The readout shows the CPU value: \(label.stringValue)")
        XCTAssertEqual(label.stringValue, usage.readout?.text, "The label shows the chart's readout")
        usage.hover(at: nil)
        XCTAssertFalse(label.isHidden, "Leaving the chart keeps the readout's row")
        XCTAssertEqual(label.stringValue, "", "Leaving the chart empties the readout")
    }

    func testTheReadoutRowSitsBetweenTheTitleAndTheChartAndIsNeverCutOff() throws {
        var model = ReportsPageModel()
        model.calendar = calendar
        model.range = DateInterval(start: start, duration: 7 * 86_400)
        model.charge = [samples([80, 70, 60])]
        // Four hours of 5-minute samples, so the hover below reads the CPU chart (Issue #442: one line each).
        model.cpu = [samples(Array(repeating: 55, count: 48))]
        model.memory = [samples(Array(repeating: 63, count: 48))]
        model.temperature = [samples([40, 45, 42])]
        model.healthRange = DateInterval(start: start, duration: 30 * 86_400)
        model.health = [samples([98, 99], step: 86_400)]
        let page = ReportsView()
        page.frame = NSRect(x: 0, y: 0, width: 756, height: 900)
        page.apply(model)
        page.layoutSubtreeIfNeeded()
        let all = descendants(page)
        let titles = ["charge": "Battery charge", "cpu": "CPU", "memory": "Memory", "temperature": "Temperature (°C)",
                      "health": "Battery capacity"]
        var charts: [String: ReportsChartView] = [:], labels: [String: NSTextField] = [:]
        for name in ["charge", "cpu", "memory", "temperature", "health"] {
            // The CPU and Memory chart cards (Issue #442) are named apart from the "CPU average" summary card.
            let cardID = name == "cpu" || name == "memory" ? "reports.card.\(name)Usage" : "reports.card.\(name)"
            let card = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == cardID }, cardID)
            let chart = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "reports.chart.\(name)" } as? ReportsChartView,
                                      "reports.chart.\(name)")
            let label = try XCTUnwrap(all.first { $0.accessibilityIdentifier() == "reports.chart.\(name).readout" } as? NSTextField,
                                      "reports.chart.\(name).readout")
            charts[name] = chart
            labels[name] = label
            XCTAssertTrue(card.isFlipped, "\(name): the card's y grows downward")
            let title = try XCTUnwrap(descendants(card).first { ($0 as? NSTextField)?.stringValue == titles[name] } as? NSTextField,
                                      "\(name): the card's title \(titles[name] ?? "")")
            XCTAssertTrue(chart.isDescendant(of: card), "\(name): the chart is inside its card")
            guard label.isDescendant(of: card) else {
                XCTFail("\(name): the readout label is inside its card")
                continue
            }
            XCTAssertFalse(label.isHidden, "\(name): the readout row is reserved before hovering")
            let labelRect = card.convert(label.bounds, from: label)
            let chartRect = card.convert(chart.bounds, from: chart)
            let titleRect = card.convert(title.bounds, from: title)
            XCTAssertLessThanOrEqual(labelRect.maxY, chartRect.minY,
                                     "\(name): the readout sits above the chart (label \(labelRect), chart \(chartRect))")
            XCTAssertGreaterThanOrEqual(labelRect.minY, titleRect.maxY,
                                        "\(name): the readout sits below the title row (label \(labelRect), title \(titleRect))")
            XCTAssertGreaterThanOrEqual(label.frame.width, chart.frame.width - 1,
                                        "\(name): the readout has the full row (label \(label.frame.width), chart \(chart.frame.width))")
        }

        let usage = try XCTUnwrap(charts["cpu"]), label = try XCTUnwrap(labels["cpu"])
        let chartFrame = usage.frame
        usage.hover(at: start.addingTimeInterval(3 * 3600 + 400))
        page.layoutSubtreeIfNeeded()
        XCTAssertTrue(label.stringValue.hasSuffix(" · 55%"), "The readout shows the CPU value: \(label.stringValue)")
        XCTAssertEqual(label.stringValue, usage.readout?.text, "The label shows the chart's readout")
        XCTAssertGreaterThanOrEqual(label.frame.width, label.fittingSize.width,
                                    "The whole readout fits at the minimum width (\(label.frame.width) < \(label.fittingSize.width))")
        XCTAssertEqual(usage.frame, chartFrame, "Hovering does not move the chart")
        usage.hover(at: nil)
        page.layoutSubtreeIfNeeded()
        XCTAssertEqual(usage.frame, chartFrame, "Leaving the chart does not move it")
    }
}

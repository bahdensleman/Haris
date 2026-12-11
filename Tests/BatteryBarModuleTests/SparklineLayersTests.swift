import AppKit
import SwiftUI
import XCTest
import BatteryBarCore
@testable import BatteryBar

/// Issue #426: Overview sparklines drawn with Core Animation layers, with smooth motion and a live dot.
/// Synthetic observations only; nothing reads the owner's Mac.
final class SparklineLayersTests: XCTestCase {
    private let width: CGFloat = 200, height: CGFloat = 60

    private func observation(_ time: Double, _ value: Double, segment: UInt64 = 0) -> HistoryObservation {
        let id = MetricCatalog.standard.resolve("cpu.usage")!
        let sample = MetricSample(id: id, unit: .percent, state: .available(FiniteNumber(value)!),
                                  capturedAt: time, displayTime: Date(timeIntervalSince1970: time))!
        return HistoryObservation(at: time, segment: segment, content: .value(sample))
    }
    private func run(_ times: [Double], segment: UInt64 = 0) -> [HistoryObservation] {
        times.map { observation($0, 20 + $0.truncatingRemainder(dividingBy: 50), segment: segment) }
    }
    private func spark() -> SparklineView {
        let view = SparklineView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        view.strokeColor = .systemBlue
        return view
    }
    private func show(_ view: SparklineView, _ observations: [HistoryObservation], now: Double, window: HistoryWindow = .oneMinute) {
        view.update(observations: observations, window: window, now: now)
        view.layoutSubtreeIfNeeded()
    }
    private func subpaths(_ path: CGPath?) -> Int {
        var count = 0
        path?.applyWithBlock { if $0.pointee.type == .moveToPoint { count += 1 } }
        return count
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func slide(_ view: SparklineView) -> CABasicAnimation? { view.contentLayer.animation(forKey: "slide") as? CABasicAnimation }

    // MARK: - Criterion 1: layers, not Swift Charts

    func testSparklineHostsNoSwiftUIViewAndDrawsItsLineAndAreaWithLayers() {
        let view = spark()
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))), now: 400)
        XCTAssertFalse(descendants(view).contains { $0 is NSHostingView<AnyView> || String(describing: type(of: $0)).contains("NSHostingView") },
                       "Overview sparklines host no SwiftUI view")
        XCTAssertTrue(sequence(first: view.contentLayer, next: \.superlayer).contains { $0 === view.layer },
                      "The content layer is in the view's layer tree")
        XCTAssertEqual(subpaths(view.lineLayer.path), 1, "One run draws one line")
        XCTAssertEqual(subpaths(view.areaLayer.path), 1, "One run draws one area")
        XCTAssertNil(view.lineLayer.fillColor, "The line layer only strokes")
    }

    // MARK: - Criterion 2: model semantics drawn faithfully

    func testRunsStayApartAndSingleSamplesArePointsWithoutArea() {
        let view = spark()
        // Two runs of several samples, then a lone sample in a third segment.
        show(view, run([340, 342, 344]) + run([360, 362, 364], segment: 1) + run([390], segment: 2), now: 400)
        XCTAssertEqual(view.chartModel.series.map(\.mark), [.line, .line, .point])
        XCTAssertEqual(subpaths(view.lineLayer.path), 2, "Separate runs are never joined")
        XCTAssertEqual(subpaths(view.areaLayer.path), 2, "Only runs with several samples get an area")
        XCTAssertEqual(subpaths(view.pointsLayer.path), 1, "A lone sample is drawn as a point")
    }

    func testEmptyHistoryDrawsNothingAndHidesTheDot() {
        let view = spark()
        show(view, run([390, 392]), now: 400)
        show(view, [], now: 402)
        XCTAssertEqual(subpaths(view.lineLayer.path), 0)
        XCTAssertEqual(subpaths(view.areaLayer.path), 0)
        XCTAssertEqual(subpaths(view.pointsLayer.path), 0)
        XCTAssertTrue(view.dotLayer.isHidden, "No data, no live dot")
    }

    // MARK: - Criterion 3: live dot

    func testLiveDotSitsOnTheNewestPointAndPulses() throws {
        let view = spark()
        show(view, [observation(380, 10), observation(400, 50)], now: 400)
        XCTAssertFalse(view.dotLayer.isHidden)
        let position = view.contentLayer.convert(view.dotLayer.position, to: view.layer)
        XCTAssertEqual(position.x, width - SparklineView.trailingRoom, accuracy: 0.5,
                       "The newest sample is at the right edge, with room for the whole dot")
        XCTAssertEqual(position.y, height / 2, accuracy: 3, "50 % sits halfway up")
        let pulse = try XCTUnwrap(view.dotLayer.animationKeys()?.compactMap { view.dotLayer.animation(forKey: $0) as? CABasicAnimation }
            .first { $0.repeatCount == .infinity }, "The dot pulses through a repeating render-server animation")
        XCTAssertTrue(pulse.autoreverses)
    }

    // MARK: - Criterion 4: smooth motion

    func testANewReadingSlidesTheChartOverTheIntervalAndGrowsTheTip() throws {
        let view = spark()
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))), now: 400)
        XCTAssertNil(slide(view), "Nothing slides on the first update")
        show(view, run(Array(stride(from: 350.0, through: 402, by: 2))), now: 402)
        let animation = try XCTUnwrap(slide(view), "A new reading slides the chart")
        XCTAssertEqual(animation.keyPath, "position.x")
        XCTAssertEqual(animation.duration, 2, accuracy: 0.001, "The slide lasts as long as the time between readings")
        let distance = (animation.fromValue as? CGFloat ?? 0) - (animation.toValue as? CGFloat ?? 0)
        XCTAssertEqual(distance, (width - SparklineView.trailingRoom) * 2 / 60, accuracy: 0.01, "It slides by exactly one interval of the 1-minute window")
        XCTAssertNotNil(view.lineLayer.animation(forKey: "tip"), "The line's tip grows into place")
        XCTAssertNotNil(view.areaLayer.animation(forKey: "tip"), "The area grows with it")
        XCTAssertNotNil(view.dotLayer.animation(forKey: "tip"), "The dot rides the tip")
    }

    func testLongGapsAndWindowChangesJumpInsteadOfSliding() {
        let view = spark()
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))), now: 400)
        show(view, run(Array(stride(from: 350.0, through: 410, by: 2))), now: 410)
        XCTAssertNil(slide(view), "A gap longer than \(SparklineView.slideLimit) s jumps")
        show(view, run(Array(stride(from: 150.0, through: 412, by: 2))), now: 412, window: .fiveMinutes)
        XCTAssertNil(slide(view), "A window change jumps")
    }

    // MARK: - Criterion 5: colours

    func testLayersUseTheCardColourAndFollowItWithoutNewData() throws {
        let view = spark()
        show(view, run([390, 392, 394]), now: 400)
        func rgb(_ color: CGColor?) -> [CGFloat] {
            (color.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB)).map { [$0.redComponent, $0.greenComponent, $0.blueComponent] } ?? []
        }
        func expected(_ color: NSColor) -> [CGFloat] {
            var result: [CGFloat] = []
            view.effectiveAppearance.performAsCurrentDrawingAppearance { result = rgb(color.cgColor) }
            return result
        }
        XCTAssertEqual(rgb(view.lineLayer.strokeColor), expected(.systemBlue))
        view.strokeColor = .systemOrange
        XCTAssertEqual(rgb(view.lineLayer.strokeColor), expected(.systemOrange), "A new card colour shows without new data")
        XCTAssertEqual(rgb(view.dotLayer.fillColor), expected(.systemOrange), "The dot uses the card colour too")
    }

    // MARK: - Review r1 on 34451fe

    func testReadingsThatArriveALittleLateStillSlide() throws {
        // Temperature reads every 5 s, and timers fire late, never early.
        let view = spark()
        show(view, run(Array(stride(from: 345.0, through: 395, by: 5))), now: 395)
        show(view, run(Array(stride(from: 345.0, through: 395, by: 5))) + [observation(400.3, 40)], now: 400.3)
        let animation = try XCTUnwrap(slide(view), "5.3 s after the last reading still slides")
        XCTAssertEqual(animation.duration, 5.3, accuracy: 0.001)
    }

    func testASilentChartFollowingTheClockSlidesWithoutGrowingATip() throws {
        let view = spark()
        let points = run(Array(stride(from: 350.0, through: 390, by: 2)))
        show(view, points, now: 394)
        show(view, points, now: 400)
        XCTAssertNotNil(slide(view), "A chart that moves with the clock every 6 s slides")
        XCTAssertNil(view.lineLayer.animation(forKey: "tip"), "No new reading, no growing tip")
    }

    func testAGapOfTwelveSecondsJumps() {
        let view = spark()
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))), now: 400)
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))) + [observation(412, 30)], now: 412)
        XCTAssertNil(slide(view))
    }

    func testANewSegmentOrALonePointSlidesWithoutGrowingATip() {
        let view = spark()
        let first = run(Array(stride(from: 350.0, through: 400, by: 2)))
        show(view, first, now: 400)
        show(view, first + [observation(402, 30, segment: 1)], now: 402)
        XCTAssertNotNil(slide(view))
        XCTAssertNil(view.lineLayer.animation(forKey: "tip"), "A reading in a new segment is not joined to the old line")
    }

    func testAnOlderDomainDoesNotSlide() {
        let view = spark()
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))), now: 400)
        show(view, run(Array(stride(from: 350.0, through: 398, by: 2))), now: 398)
        XCTAssertNil(slide(view))
    }

    func testAColourChangeKeepsARunningSlide() {
        let view = spark()
        show(view, run(Array(stride(from: 350.0, through: 400, by: 2))), now: 400)
        show(view, run(Array(stride(from: 350.0, through: 402, by: 2))), now: 402)
        XCTAssertNotNil(slide(view))
        view.strokeColor = .systemOrange
        XCTAssertNotNil(slide(view), "Changing colour does not stop the motion")
        XCTAssertNotNil(view.lineLayer.animation(forKey: "tip"))
    }

    /// The dot is 3 pt in radius with a 3 pt glow, so it needs 6 pt above and below.
    func testLowValuesSitLowAndTheDotFitsAtBothExtremes() {
        let view = spark()
        show(view, [observation(380, 10), observation(390, 100)], now: 390)
        var first = CGPoint.zero
        view.lineLayer.path?.applyWithBlock { if $0.pointee.type == .moveToPoint { first = $0.pointee.points[0] } }
        XCTAssertLessThan(first.y, height / 3, "10 % is drawn near the bottom")
        let top = view.contentLayer.convert(view.dotLayer.position, to: view.layer)
        XCTAssertLessThanOrEqual(top.y + 6, height + 0.5, "The dot and its glow fit at 100 %")
        show(view, [observation(380, 50), observation(392, 0)], now: 392)
        let bottom = view.contentLayer.convert(view.dotLayer.position, to: view.layer)
        XCTAssertGreaterThanOrEqual(bottom.y - 6, -0.5, "The dot and its glow fit at 0 %")
    }

    func testDarkAppearanceUsesTheDarkCardColour() {
        let view = spark()
        view.appearance = NSAppearance(named: .darkAqua)
        view.strokeColor = .systemBlue
        show(view, run([390, 392, 394]), now: 400)
        var dark: [CGFloat] = [], light: [CGFloat] = []
        func rgb(_ c: CGColor) -> [CGFloat] {
            NSColor(cgColor: c)?.usingColorSpace(.sRGB).map { [$0.redComponent, $0.greenComponent, $0.blueComponent] } ?? []
        }
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { dark = rgb(NSColor.systemBlue.cgColor) }
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { light = rgb(NSColor.systemBlue.cgColor) }
        XCTAssertNotEqual(dark, light, "The fixture colour differs between appearances")
        XCTAssertEqual(view.lineLayer.strokeColor.map(rgb), dark)
    }

    func testTheDotsGlowHasAFixedShapeAndAGentlePulse() throws {
        let view = spark()
        show(view, run([390, 392, 394]), now: 400)
        XCTAssertNotNil(view.dotLayer.shadowPath, "A fixed shadow shape avoids an offscreen pass on every frame")
        let pulse = try XCTUnwrap(view.dotLayer.animation(forKey: "pulse"))
        let range = pulse.preferredFrameRateRange
        XCTAssertTrue(range.maximum > 0 && range.maximum <= 30, "The pulse needs no more than 30 frames a second")
    }
}

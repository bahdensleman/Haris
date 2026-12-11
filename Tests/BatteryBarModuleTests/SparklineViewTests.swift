import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBar

// T028 prospective behavior: bounded 1/5-minute display, explicit gaps, accessibility, verified-only process details.
// Synthetic fixtures only; no NSApplication, window, sampling or real metrics.

final class SparklineViewTests: XCTestCase {
    private let cpu = MetricCatalog.standard.resolve("cpu.usage")!

    private func sample(_ t: Double, _ state: SampleState? = nil) -> MetricSample {
        let s = state ?? .available(FiniteNumber(t / 10)!)
        return MetricSample(id: cpu, unit: .percent, state: s, capturedAt: t, displayTime: Date(timeIntervalSince1970: t))!
    }
    private func fill(_ buffer: HistoryBuffer, _ times: [Double], now: Double) {
        for t in times { buffer.append(sample(t), now: t, effectiveInterval: 10) }
    }
    private func view(_ buffer: HistoryBuffer, _ window: HistoryWindow, now: Double,
                      processes: ProcessDetail? = nil, verified: Bool = false) -> SparklineView {
        let v = SparklineView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        v.update(observations: buffer.observations(for: cpu, window: window, now: now), window: window, now: now,
                 processes: processes, processCapabilityVerified: verified)
        return v
    }
    private func times(_ v: SparklineView) -> [[Double]] { v.segments.map { $0.map(\.at) } }
    private func processes() -> ProcessDetail {
        ProcessDetail(records: [ProcessRecord(rawExecutableName: "synthetic-proc", cpuPercent: FiniteNumber(42)!)!])!
    }

    func testOneMinuteShowsOnlyLastSixtySeconds() {
        let b = HistoryBuffer()
        fill(b, Array(stride(from: 100.0, through: 400.0, by: 10)), now: 400)
        let v = view(b, .oneMinute, now: 400)
        XCTAssertEqual(times(v), [Array(stride(from: 340.0, through: 400.0, by: 10))])
    }

    func testFiveMinutesShowsWholeBoundedHistory() {
        let b = HistoryBuffer()
        fill(b, Array(stride(from: 100.0, through: 400.0, by: 10)), now: 400)
        let v = view(b, .fiveMinutes, now: 400)
        XCTAssertEqual(times(v), [Array(stride(from: 100.0, through: 400.0, by: 10))])
    }

    func testUnavailableGapSplitsLine() {
        let b = HistoryBuffer()
        fill(b, [300, 310, 320, 330], now: 330)
        b.append(sample(340, .unavailable(.failed)), now: 340, effectiveInterval: 10)
        fill(b, [350, 360, 370], now: 370)
        let v = view(b, .oneMinute, now: 370)
        XCTAssertEqual(times(v), [[310, 320, 330], [350, 360, 370]])
    }

    func testSleepGapSplitsLine() {
        let b = HistoryBuffer()
        fill(b, [300, 310, 320], now: 320)
        b.wake(epoch: 1, at: 325)
        fill(b, [330, 340], now: 340)
        let v = view(b, .oneMinute, now: 340)
        XCTAssertEqual(times(v), [[300, 310, 320], [330, 340]])
    }

    func testMissingSamplesGapSplitsLineWithoutInterpolation() {
        let b = HistoryBuffer()
        fill(b, [300, 310, 320], now: 320)
        fill(b, [380, 390], now: 390)
        let v = view(b, .fiveMinutes, now: 390)
        XCTAssertEqual(times(v), [[300, 310, 320], [380, 390]])
    }

    func testGraphIsIdentifiedAndDescribedAccessibly() {
        let b = HistoryBuffer()
        fill(b, [340, 350, 360], now: 360)
        let v = view(b, .oneMinute, now: 360)
        XCTAssertEqual(v.accessibilityIdentifier(), "overview.sparkline")
        XCTAssertTrue(v.isAccessibilityElement())
        XCTAssertEqual(v.accessibilityRole(), .image)
        let one = v.accessibilityLabel() ?? ""
        XCTAssertTrue(one.localizedCaseInsensitiveContains("1 minute"), "label: \(one)")
        let five = view(b, .fiveMinutes, now: 360).accessibilityLabel() ?? ""
        XCTAssertTrue(five.localizedCaseInsensitiveContains("5 minutes"), "label: \(five)")
    }

    func testProcessDetailsDoNotOverlayTheChartRegardlessOfCapability() {
        // Option A moves verified rows below the CPU chart. Unverified data
        // still cannot leak into it; the end-to-end tests check card admission.
        let b = HistoryBuffer()
        fill(b, [340, 350, 360], now: 360)
        for verified in [false, true] {
            let chart = view(b, .oneMinute, now: 360, processes: processes(), verified: verified)
            XCTAssertFalse(ovAll(chart).compactMap { $0 as? NSTextField }.contains {
                ovShown($0) && ($0.stringValue.contains("synthetic-proc") || $0.stringValue.hasPrefix("Top:"))
            }, "Process rows belong below the chart, never in a names-only chart overlay (verified=\(verified))")
            XCTAssertEqual(chart.segments.flatMap { $0 }.map(\.value), [34, 35, 36], "Capability does not change CPU history")
        }
    }

    // MARK: Regression: rendered geometry (Astra r1 P2 findings)

    private let rate = MetricCatalog.standard.resolve("network.download-rate")!

    private func rateView(_ values: [Double], processes: ProcessDetail? = nil, verified: Bool = false) -> SparklineView {
        let b = HistoryBuffer()
        let start = 340.0
        for (i, value) in values.enumerated() {
            let t = start + Double(i) * 10
            let s = MetricSample(id: rate, unit: .bytesPerSecond, state: .available(FiniteNumber(value)!),
                                 capturedAt: t, displayTime: Date(timeIntervalSince1970: t))!
            b.append(s, now: t, effectiveInterval: 10)
        }
        let now = start + Double(max(values.count - 1, 0)) * 10
        let v = SparklineView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        v.update(observations: b.observations(for: rate, window: .oneMinute, now: now), window: .oneMinute, now: now,
                 processes: processes, processCapabilityVerified: verified)
        v.layoutSubtreeIfNeeded()
        return v
    }

    /// Capture the whole view tree, including the sparkline's layers.
    private func render(_ v: SparklineView) -> NSBitmapImageRep {
        v.layoutSubtreeIfNeeded()
        return ovBitmap(of: v)!
    }

    private func isAccent(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> Bool {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0.5,
              let a = NSColor.controlAccentColor.usingColorSpace(.deviceRGB) else { return false }
        return abs(c.redComponent - a.redComponent) < 0.15 && abs(c.greenComponent - a.greenComponent) < 0.15
            && abs(c.blueComponent - a.blueComponent) < 0.15
    }

    /// Accent pixel count inside a rect given in view (bottom-left origin) coordinates; nil rect counts everything.
    private func accentCount(_ rep: NSBitmapImageRep, in rect: NSRect?, viewSize: NSSize) -> Int {
        let scale = Double(rep.pixelsWide) / Double(viewSize.width)
        var count = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let rect {
                    let vx = (Double(x) + 0.5) / scale
                    let vy = Double(viewSize.height) - (Double(y) + 0.5) / scale
                    guard rect.contains(NSPoint(x: vx, y: vy)) else { continue }
                }
                if isAccent(rep, x, y) { count += 1 }
            }
        }
        return count
    }

    func testConstantLargeFiniteNonPercentSeriesPaintsVisibleSparkline() {
        let v = rateView([1e20, 1e20, 1e20, 1e20, 1e20, 1e20, 1e20])
        XCTAssertEqual(v.segments.count, 1)
        let n = accentCount(render(v), in: nil, viewSize: v.bounds.size)
        XCTAssertGreaterThan(n, 50, "constant 1e20 series must paint a visible accent line, got \(n) accent pixels")
    }

    func testOppositeSignExtremeFiniteValuesPaintVisibleSparkline() {
        let big = Double.greatestFiniteMagnitude
        let v = rateView([-big, big, -big, big, -big, big, -big])
        XCTAssertEqual(v.segments.count, 1)
        let n = accentCount(render(v), in: nil, viewSize: v.bounds.size)
        XCTAssertGreaterThan(n, 50, "opposite finite extremes must paint a visible accent line, got \(n) accent pixels")
    }

    func testVerifiedProcessesLeaveTheCPUChartVisibleWithoutAnOverlayLabel() {
        let b = HistoryBuffer()
        fill(b, [340, 350, 360], now: 360)
        let chart = view(b, .oneMinute, now: 360, processes: processes(), verified: true)
        XCTAssertEqual(chart.segments.flatMap { $0 }.map(\.at), [340, 350, 360], "Verified process data must retain the chart samples")
        XCTAssertFalse(ovAll(chart).compactMap { $0 as? NSTextField }.contains {
            ovShown($0) && $0.stringValue.contains("synthetic-proc")
        }, "Process details must no longer cover the sparkline")
    }
}

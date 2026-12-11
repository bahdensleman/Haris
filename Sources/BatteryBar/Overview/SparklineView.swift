import AppKit
import BatteryBarCore
import SwiftUI
import QuartzCore

// The value model is the sole input to the sparkline's layers.
enum ChartSeriesMark: Equatable { case line, point }
enum SparklineInterpolation: Equatable { case linear, catmullRom, monotone }
enum SparklineAreaFill: Equatable {
    case none
    case verticalGradient(topOpacity: Double, bottomOpacity: Double)
}
struct SparklineChartSeries: Equatable {
    let id: Int
    let points: [SparklinePoint]
    let mark: ChartSeriesMark
    let areaFill: SparklineAreaFill
}
struct SparklineChartModel: Equatable {
    var series: [SparklineChartSeries] = []
    var xDomain: ClosedRange<Double> = 0...1
    var yDomain: ClosedRange<Double> = 0...1
    // The layers always draw monotone with no axes; these two record that for the model tests.
    var interpolation: SparklineInterpolation = .linear
    var axesHidden = false
    var strokeColor: NSColor = .clear
}

// T028 sparkline presentation. Pure rendering of bounded observations passed in; no acquisition or polling.

/// One plotted value. Points in different segments must never be joined by a line.
struct SparklinePoint: Equatable {
    let at: Double
    let value: Double
}

final class SparklineView: NSView {
    private(set) var chartModel = SparklineChartModel()
    /// Passive inspection count of chart models actually drawn (Issue #388 tests).
    private(set) var modelPublishCount = 0
    /// Presentation color supplied by the composing card.
    var strokeColor: NSColor = .controlAccentColor {
        didSet {
            var model = chartModel
            model.strokeColor = strokeColor
            publish(model)
        }
    }
    private static let maxPoints = 300
    /// Core Animation drawing (Issue #426): the chart slides inside `contentLayer`; the dot marks the newest point.
    let contentLayer = CALayer(), areaLayer = CAShapeLayer(), lineLayer = CAShapeLayer()
    let pointsLayer = CAShapeLayer(), dotLayer = CAShapeLayer()
    /// Updates further apart than this (seconds) jump instead of sliding.
    /// Readings come at most every 5 s (temperature) and timers fire late, so allow half an interval of lateness.
    static let slideLimit = 7.5
    private let holder = CALayer(), fade = CAGradientLayer(), areaGradient = CAGradientLayer()
    /// Room above and below for the dot (3 pt) and its glow (3 pt), so neither is cut at 0 % or 100 %.
    private static let inset: CGFloat = 6, fadeWidth: CGFloat = 14, dotRadius: CGFloat = 3
    /// Room at the right edge so the live dot and its glow are never cut in half.
    static let trailingRoom: CGFloat = 6

    /// Contiguous drawn runs of value points inside the selected window; gaps always split runs.
    private(set) var segments: [[SparklinePoint]] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        layer?.masksToBounds = true
        // The holder stays put and fades the left edge; the content inside it slides.
        fade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor]
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        areaGradient.mask = areaLayer
        areaGradient.startPoint = CGPoint(x: 0.5, y: 1)
        areaGradient.endPoint = CGPoint(x: 0.5, y: 0)
        areaLayer.fillColor = NSColor.black.cgColor
        lineLayer.fillColor = nil
        lineLayer.lineWidth = 1.5
        lineLayer.lineJoin = .round
        lineLayer.lineCap = .round
        dotLayer.path = CGPath(ellipseIn: CGRect(x: -Self.dotRadius, y: -Self.dotRadius,
                                                 width: Self.dotRadius * 2, height: Self.dotRadius * 2), transform: nil)
        dotLayer.shadowPath = dotLayer.path // A fixed glow shape: no offscreen pass on each pulse frame.
        dotLayer.shadowOpacity = 0.8
        dotLayer.shadowRadius = 3
        dotLayer.shadowOffset = .zero
        dotLayer.isHidden = true
        for sublayer in [areaGradient, lineLayer, pointsLayer, dotLayer] { contentLayer.addSublayer(sublayer) }
        holder.mask = fade
        holder.addSublayer(contentLayer)
        layer?.addSublayer(holder)
        setAccessibilityIdentifier("overview.sparkline")
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Sparkline graph, last 1 minute, no data")
        applyColors()
    }

    override var isFlipped: Bool { false }

    override func layout() {
        super.layout()
        guard holder.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sublayer in [holder, contentLayer, areaGradient, areaLayer, lineLayer, pointsLayer] { sublayer.frame = bounds }
        fade.frame = bounds
        fade.endPoint = CGPoint(x: bounds.width > 0 ? min(1, Self.fadeWidth / bounds.width) : 0, y: 0.5)
        CATransaction.commit()
        redraw(previous: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Replaces the presented history. `observations` come from `HistoryBuffer.observations`.
    func update(observations: [HistoryObservation], window: HistoryWindow, now: Double,
                processes _: ProcessDetail? = nil, processCapabilityVerified _: Bool = false) {
        let span: Double = window == .oneMinute ? 60 : 300
        let durationText = window == .oneMinute ? "1 minute" : "5 minutes"
        var runs: [[SparklinePoint]] = []
        var current: [SparklinePoint] = []
        var currentSegment: UInt64?
        var percent = true

        func close() {
            if !current.isEmpty { runs.append(current) }
            current = []
            currentSegment = nil
        }

        let windowEnd = now.isFinite && (now - span).isFinite && now - span < now ? now : 1
        let windowStart = windowEnd - span
        if windowEnd == now {
            let lower = windowStart
            // Bounded work: only the newest 300 observations are considered.
            for observation in observations.suffix(Self.maxPoints) {
                guard observation.at.isFinite, observation.at >= lower, observation.at <= now else { continue }
                switch observation.content {
                case .gap:
                    close()
                case .value(let sample):
                    guard case .available(let number) = sample.state, number.value.isFinite else { close(); continue }
                    if let segment = currentSegment, segment != observation.segment { close() }
                    if let last = current.last, observation.at < last.at { close() }
                    currentSegment = observation.segment
                    current.append(SparklinePoint(at: observation.at, value: number.value))
                    if sample.unit != .percent { percent = false }
                }
            }
            close()
        }

        segments = runs
        let values = runs.flatMap { $0.map(\.value) }
        let domain = percent ? 0...100 : ChartDomain.nonzero(values.min() ?? 0, values.max() ?? 1)
        let series = runs.enumerated().map { index, points in
            SparklineChartSeries(id: index, points: points, mark: points.count == 1 ? .point : .line,
                                 areaFill: points.count == 1 ? .none : .verticalGradient(topOpacity: 0.22, bottomOpacity: 0.02))
        }
        publish(SparklineChartModel(series: series, xDomain: windowStart...windowEnd, yDomain: domain,
                                    interpolation: .monotone, axesHidden: true, strokeColor: strokeColor))

        let pointCount = runs.reduce(0) { $0 + $1.count }
        let detail = pointCount == 0 ? "no data" : "\(pointCount) samples in \(runs.count) \(runs.count == 1 ? "segment" : "segments")"
        setAccessibilityLabel("Sparkline graph, last \(durationText), \(detail)")
    }

    private func publish(_ model: SparklineChartModel) {
        guard model != chartModel else { return }
        let previous = chartModel
        chartModel = model
        modelPublishCount += 1
        if model.strokeColor != previous.strokeColor || Self.areaFill(model) != Self.areaFill(previous) { applyColors() }
        var sameDrawing = model
        sameDrawing.strokeColor = previous.strokeColor
        // A colour-only change recolours the layers and leaves any running motion alone.
        if sameDrawing != previous { redraw(previous: previous) }
    }

    private static func areaFill(_ model: SparklineChartModel) -> SparklineAreaFill {
        model.series.first { $0.areaFill != .none }?.areaFill ?? .verticalGradient(topOpacity: 0.22, bottomOpacity: 0.02)
    }

    private func applyColors() {
        var stroke: CGColor = NSColor.clear.cgColor, top: CGColor = stroke, bottom: CGColor = stroke
        var area = (0.22, 0.02)
        if case let .verticalGradient(top, bottom) = Self.areaFill(chartModel) { area = (top, bottom) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            stroke = strokeColor.cgColor
            top = strokeColor.withAlphaComponent(strokeColor.alphaComponent * area.0).cgColor
            bottom = strokeColor.withAlphaComponent(strokeColor.alphaComponent * area.1).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.strokeColor = stroke
        pointsLayer.fillColor = stroke
        dotLayer.fillColor = stroke
        dotLayer.shadowColor = stroke
        areaGradient.colors = [top, bottom]
        CATransaction.commit()
    }

    // MARK: - Drawing

    private func position(_ point: SparklinePoint, in model: SparklineChartModel) -> CGPoint {
        CGPoint(x: ChartDomain.fraction(point.at, in: model.xDomain) * plotWidth,
                y: Self.inset + ChartDomain.fraction(point.value, in: model.yDomain) * max(0, bounds.height - Self.inset * 2))
    }

    private var plotWidth: CGFloat { max(0, bounds.width - Self.trailingRoom) }

    /// Draws the model; when a new reading extends the line soon after the last one, slides by that interval
    /// and grows the tip, so the motion is continuous and done by the render server.
    private func redraw(previous: SparklineChartModel?) {
        let model = chartModel
        // Where an unfinished slide has reached, read before anything below resets it.
        let shown = contentLayer.presentation()?.position.x ?? bounds.midX
        let line = CGMutablePath(), area = CGMutablePath(), points = CGMutablePath()
        var tips: [CGPoint] = []
        for series in model.series {
            let mapped = series.points.map { position($0, in: model) }
            if series.mark == .point || mapped.count < 2 {
                for p in mapped { points.addEllipse(in: CGRect(x: p.x - 1.75, y: p.y - 1.75, width: 3.5, height: 3.5)) }
            } else {
                Self.addRun(mapped, line: line, area: area)
            }
            tips = mapped
        }
        let newest = tips.last
        let interval = previous.map { model.xDomain.upperBound - $0.xDomain.upperBound } ?? 0
        let span = model.xDomain.upperBound - model.xDomain.lowerBound
        let slides = previous.map { !$0.series.isEmpty && $0.xDomain.upperBound - $0.xDomain.lowerBound == span } ?? false
            && interval > 0 && interval <= Self.slideLimit && span > 0 && bounds.width > 0 && newest != nil
        // The tip grows only when the newest run gained exactly one reading after the previous newest one.
        let previousNewest = previous?.series.last?.points.last
        let grows = slides && tips.count >= 2 && model.series.last?.mark == .line
            && model.series.last.map { $0.points.count >= 2 && $0.points[$0.points.count - 2] == previousNewest } ?? false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.path = line
        areaLayer.path = area
        pointsLayer.path = points
        dotLayer.isHidden = newest == nil
        if let newest { dotLayer.position = newest }
        contentLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()

        contentLayer.removeAnimation(forKey: "slide")
        for sublayer in [lineLayer, areaLayer, dotLayer] { sublayer.removeAnimation(forKey: "tip") }
        if newest != nil, dotLayer.animation(forKey: "pulse") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.45
            pulse.duration = 1
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            pulse.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20)
            dotLayer.add(pulse, forKey: "pulse")
        }
        guard slides else { return }
        let distance = CGFloat(interval / span) * plotWidth
        // Continue from wherever an unfinished slide had reached, so irregular readings never snap.
        let start = shown + distance
        let slide = Self.linear("position.x", from: start, to: bounds.midX, duration: interval)
        contentLayer.add(slide, forKey: "slide")
        guard grows else { return }
        // The same runs with the newest point folded onto the one before it, so the paths have equal elements.
        var collapsedTips = tips
        collapsedTips[collapsedTips.count - 1] = tips[tips.count - 2]
        let fromLine = CGMutablePath(), fromArea = CGMutablePath()
        for series in model.series.dropLast() where series.mark == .line && series.points.count >= 2 {
            Self.addRun(series.points.map { position($0, in: model) }, line: fromLine, area: fromArea)
        }
        Self.addRun(collapsedTips, line: fromLine, area: fromArea)
        lineLayer.add(Self.linear("path", from: fromLine, to: line, duration: interval), forKey: "tip")
        areaLayer.add(Self.linear("path", from: fromArea, to: area, duration: interval), forKey: "tip")
        dotLayer.add(Self.linear("position", from: NSValue(point: collapsedTips[collapsedTips.count - 1]),
                                 to: NSValue(point: tips[tips.count - 1]), duration: interval), forKey: "tip")
    }

    private static func linear(_ keyPath: String, from: Any, to: Any, duration: Double) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        return animation
    }

    /// A monotone cubic (Fritsch–Carlson) run, the same smooth shape Swift Charts drew, plus its area to the baseline.
    /// Always one curve per pair of points, even for equal x, so two runs of equal length can be animated between.
    private static func addRun(_ p: [CGPoint], line: CGMutablePath, area: CGMutablePath) {
        guard let first = p.first, let last = p.last, p.count >= 2 else { return }
        let n = p.count
        let slopes = (0..<n - 1).map { i -> CGFloat in
            let h = p[i + 1].x - p[i].x
            return h > 0 ? (p[i + 1].y - p[i].y) / h : 0
        }
        var tangents = [CGFloat](repeating: 0, count: n)
        tangents[0] = slopes[0]
        tangents[n - 1] = slopes[n - 2]
        for i in 1..<max(1, n - 1) where slopes[i - 1] * slopes[i] > 0 {
            tangents[i] = 2 / (1 / slopes[i - 1] + 1 / slopes[i])
        }
        let run = CGMutablePath()
        run.move(to: first)
        for i in 0..<n - 1 {
            let h = max(0, p[i + 1].x - p[i].x) / 3
            run.addCurve(to: p[i + 1], control1: CGPoint(x: p[i].x + h, y: p[i].y + tangents[i] * h),
                         control2: CGPoint(x: p[i + 1].x - h, y: p[i + 1].y - tangents[i + 1] * h))
        }
        line.addPath(run)
        area.addPath(run)
        area.addLine(to: CGPoint(x: last.x, y: 0))
        area.addLine(to: CGPoint(x: first.x, y: 0))
        area.closeSubpath()
    }
}

/// One observable object per host; an unchanged value never invalidates SwiftUI.
/// The same transaction exposed by the wrapper is applied to the actual publish.
final class ChartState<Model: Equatable>: ObservableObject {
    @Published private(set) var model: Model
    init(_ model: Model) { self.model = model }

    static var updateTransaction: Transaction {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        return transaction
    }

    @discardableResult
    func replace(_ model: Model, transaction: Transaction) -> Bool {
        guard self.model != model else { return false }
        withTransaction(transaction) { self.model = model }
        return true
    }
}

/// Finite, nonzero domains, including constants whose ULP is larger than one.
/// Normalized coordinates keep Charts' internal scale arithmetic finite even
/// for opposite Double extremes. The model retains the original values/domain.
enum ChartDomain {
    static func nonzero(_ low: Double, _ high: Double) -> ClosedRange<Double> {
        guard low.isFinite, high.isFinite else { return 0...1 }
        if high > low { return low...high }
        let pad = max(abs(low) * 0.01, 1)
        let lower = (low - pad).isFinite ? low - pad : low
        let upper = (low + pad).isFinite ? low + pad : low
        return lower...upper
    }

    static func fraction(_ value: Double, in domain: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return 0.5 }
        let low = domain.lowerBound, high = domain.upperBound
        let width = high - low
        let fraction = width.isFinite && width > 0
            ? (value - low) / width
            : (value / 2 - low / 2) / (high / 2 - low / 2)
        return fraction.isFinite ? min(max(fraction, 0), 1) : (value <= low ? 0 : 1)
    }
}


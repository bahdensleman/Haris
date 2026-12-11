import AppKit
import SwiftUI
import Charts

enum ReportsPageRequest: Equatable {
    case period(ReportsPeriod)
    case exportCSV
}

/// What the Reports page shows for one period.
struct ReportsPageModel: Equatable {
    var period = ReportsPeriod.today
    var range = DateInterval()
    /// On battery, plugged in, CPU average, hottest.
    var cards = ["—", "—", "—", "—"]
    /// Why the page has nothing (or can't save); nil when all is well.
    var note: String?
    var exportAvailable = false
    var exportToolTip: String? = "Nothing recorded yet"
    var charge: [[ReportsSample]] = []
    var chargingBands: [DateInterval] = []
    /// Shown inside the charge chart instead of a line.
    var chargeNote: String?
    var cpu: [[ReportsSample]] = []
    var memory: [[ReportsSample]] = []
    var usageNote: String?
    /// In the chosen unit.
    var temperature: [[ReportsSample]] = []
    var temperatureNote: String?
    var temperatureUnit = TemperatureUnit.celsius
    var healthRange = DateInterval()
    var health: [[ReportsSample]] = []
    var healthText = "No health readings yet"
    /// Axis times and dates follow the page's calendar.
    var calendar = Calendar.current
}

/// Reports page: a period's charge, use and temperature, and the battery's
/// health over 30 days, drawn in the Overview style. Main thread only.
final class ReportsView: NSView, TabLoopPage {
    var onRequest: (ReportsPageRequest) -> Void = { _ in }
    var firstControl: NSView? { period }
    weak var exitKeyView: NSView? { didSet { export.nextKeyView = exitKeyView } }
    private(set) var model: ReportsPageModel?

    private let period = NSSegmentedControl(labels: ReportsPeriod.allCases.map(\.title), trackingMode: .selectOne,
                                            target: nil, action: nil)
    private let export = NSButton(title: "Export CSV…", target: nil, action: nil)
    private let exportError = ReportsView.label("", id: "reports.export.error", size: 13, color: .systemRed)
    private let note = ReportsView.label("", id: "reports.note", size: 13, color: .secondaryLabelColor)
    private let cardValues = (0..<4).map { _ in ReportsView.label("—", id: "", size: 20, weight: .semibold) }
    private let chargeChart = ReportsChartView(id: "reports.chart.charge")
    private let cpuChart = ReportsChartView(id: "reports.chart.cpu")
    private let memoryChart = ReportsChartView(id: "reports.chart.memory")
    private let temperatureChart = ReportsChartView(id: "reports.chart.temperature")
    private let healthChart = ReportsChartView(id: "reports.chart.health")
    private let healthText = ReportsView.label("", id: "reports.health.text", size: 12, color: .secondaryLabelColor)
    private let temperatureTitle = ReportsView.label("Temperature", id: "reports.temperature.title", size: 13, weight: .semibold)
    private let chargeReadout = ReportsView.readoutLabel("charge")
    private let cpuReadout = ReportsView.readoutLabel("cpu")
    private let memoryReadout = ReportsView.readoutLabel("memory")
    private let temperatureReadout = ReportsView.readoutLabel("temperature")
    private let healthReadout = ReportsView.readoutLabel("health")

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("reports.root")
        build()
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    func apply(_ model: ReportsPageModel) {
        self.model = model
        period.selectedSegment = model.period.rawValue
        export.isEnabled = model.exportAvailable
        export.toolTip = model.exportToolTip
        note.stringValue = model.note ?? ""
        note.isHidden = model.note == nil
        for (label, text) in zip(cardValues, model.cards) { label.stringValue = text }
        let charge = OverviewPalette.charge, cpu = OverviewPalette.cpu, memory = OverviewPalette.memory
        for chart in [chargeChart, cpuChart, memoryChart, temperatureChart, healthChart] { chart.calendar = model.calendar }
        chargeChart.show(range: model.range, lines: [ReportsChartLine(model.charge, charge)], bands: model.chargingBands,
                         scale: 0...100, suffix: "%", empty: model.chargeNote)
        cpuChart.show(range: model.range, lines: [ReportsChartLine(model.cpu, cpu)], bands: [],
                      scale: 0...100, suffix: "%", empty: model.usageNote)
        memoryChart.show(range: model.range, lines: [ReportsChartLine(model.memory, memory)], bands: [],
                         scale: 0...100, suffix: "%", empty: model.usageNote)
        temperatureChart.show(range: model.range, lines: [ReportsChartLine(model.temperature, OverviewPalette.temperature)], bands: [],
                              scale: nil, suffix: model.temperatureUnit.symbol, empty: model.temperatureNote)
        healthChart.show(range: model.healthRange, lines: [ReportsChartLine(model.health, charge)], bands: [], scale: nil, suffix: "%",
                         empty: model.health.isEmpty ? "" : nil)
        healthText.stringValue = model.healthText
        temperatureTitle.stringValue = "Temperature (\(model.temperatureUnit.symbol))"
    }

    /// Keeps the export action disabled during an outstanding sheet or chooser.
    func setExportEnabled(_ enabled: Bool) { export.isEnabled = enabled }

    /// Export errors are independent of persistence warnings on the Reports page.
    func showExportError(_ message: String?) {
        exportError.stringValue = message ?? ""
        exportError.isHidden = message == nil
    }

    // MARK: - Building

    private func build() {
        let title = Self.label("Reports", id: "reports.header.title", size: 28, weight: .bold)
        let subtitle = Self.label("Recorded on this Mac every 5 minutes while Haris runs", id: "reports.header.subtitle",
                                  size: 15, color: .secondaryLabelColor)
        period.setAccessibilityIdentifier("reports.period")
        period.setAccessibilityLabel("Period")
        period.selectedSegment = 0
        period.target = self
        period.action = #selector(periodChanged(_:))
        note.isHidden = true

        export.setAccessibilityIdentifier("reports.export")
        export.bezelStyle = .rounded
        export.target = self
        export.action = #selector(exportRequested(_:))
        export.isEnabled = false
        period.nextKeyView = export
        exportError.isHidden = true

        // Keep the heading intact at the minimum window width. The period and
        // its export action share a separate row, with Export next in Tab order.
        let controls = NSStackView(views: [period, export])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 12
        let heading = NSStackView(views: [title, subtitle]).vertical(spacing: 4)
        let header = NSStackView(views: [heading, controls]).vertical(spacing: 14)

        let names = [("On battery", "battery"), ("Plugged in", "plugins"), ("CPU average", "cpu"), ("Hottest", "hottest")]
        let cards = zip(names, cardValues).map { name, value -> NSView in
            value.setAccessibilityIdentifier("reports.card.\(name.1).value")
            value.setAccessibilityLabel(name.0)
            return card(id: "reports.card.\(name.1)", [Self.label(name.0, id: "", size: 11, color: .secondaryLabelColor), value])
        }
        let cardRow = row(cards)

        healthChart.hoverTolerance = 43_200
        healthChart.hoverShowsTime = false
        for (chart, readout) in [(chargeChart, chargeReadout), (cpuChart, cpuReadout), (memoryChart, memoryReadout),
                                 (temperatureChart, temperatureReadout), (healthChart, healthReadout)] {
            chart.onReadoutChange = { [weak readout] value in readout?.stringValue = value?.text ?? "" }
        }

        let chargeLegend = legend([("Charging", OverviewPalette.charge.withAlphaComponent(0.25), false)])
        let chargeCard = card(id: "reports.card.charge", [
            NSStackView(views: [Self.label("Battery charge", id: "", size: 13, weight: .semibold), NSView(), chargeLegend]).horizontal(),
            chargeReadout, chargeChart], chartHeight: (chargeChart, 150))
        // CPU and Memory each have their own card where the shared one was (Issue #442). The cards are named
        // apart from the "CPU average" summary card, reports.card.cpu.
        let cpuCard = card(id: "reports.card.cpuUsage", [Self.label("CPU", id: "", size: 13, weight: .semibold), cpuReadout, cpuChart],
                           chartHeight: (cpuChart, 110))
        let memoryCard = card(id: "reports.card.memoryUsage", [Self.label("Memory", id: "", size: 13, weight: .semibold),
                                                                memoryReadout, memoryChart], chartHeight: (memoryChart, 110))
        let usageRow = row([cpuCard, memoryCard])
        let temperatureCard = card(id: "reports.card.temperature", [temperatureTitle, temperatureReadout, temperatureChart],
                                   chartHeight: (temperatureChart, 110))
        // Saved points carry no source, so one title and one line cover macOS's figure and Haris's estimate.
        let explanation = NSTextField(wrappingLabelWithString:
            "Apple's maximum capacity when macOS gives it, otherwise Haris's raw estimate. Read once a day.")
        explanation.font = .systemFont(ofSize: 11)
        explanation.textColor = .secondaryLabelColor
        let healthCard = card(id: "reports.card.health", [
            Self.label("Battery capacity", id: "", size: 13, weight: .semibold), explanation, healthText,
            healthReadout, healthChart],
            chartHeight: (healthChart, 60))

        let content = NSStackView(views: [header, exportError, note, cardRow, chargeCard, row([usageRow, temperatureCard]), healthCard])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.setCustomSpacing(16, after: header)
        content.edgeInsets = NSEdgeInsets(top: 44, left: 32, bottom: 32, right: 32)
        content.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.addSubview(content)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        var constraints = [
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ]
        for view in [header, exportError, note, cardRow, chargeCard, healthCard] {
            constraints.append(view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64))
        }
        constraints.append(usageRow.superview!.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64))
        // Each readout has its chart's full row, so the stack's leading alignment never shrinks it to its text.
        for (readout, chart) in [(chargeReadout, chargeChart), (cpuReadout, cpuChart), (memoryReadout, memoryChart),
                                 (temperatureReadout, temperatureChart), (healthReadout, healthChart)] {
            constraints.append(readout.widthAnchor.constraint(equalTo: chart.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.distribution = .fillEqually
        stack.spacing = 12
        return stack
    }

    private func legend(_ items: [(String, NSColor, Bool)]) -> NSStackView {
        let views = items.flatMap { name, color, dashed -> [NSView] in
            let swatch = ReportsSwatch(color: color, dashed: dashed)
            return [swatch, Self.label(name, id: "", size: 11, color: .secondaryLabelColor)]
        }
        return NSStackView(views: views).horizontal(spacing: 4)
    }

    private func card(id: String, _ rows: [NSView], chartHeight: (NSView, CGFloat)? = nil) -> NSView {
        let card = OverviewCardView(id: id)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12)
        ]
        constraints += rows.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) }
        if let (chart, height) = chartHeight { constraints.append(chart.heightAnchor.constraint(equalToConstant: height)) }
        NSLayoutConstraint.activate(constraints)
        return card
    }

    static func label(_ text: String, id: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if !id.isEmpty { label.setAccessibilityIdentifier(id) }
        return label
    }

    /// A chart's hover readout on its own row right above the chart; the row is always reserved
    /// and stays empty until the pointer is over the chart.
    private static func readoutLabel(_ chart: String) -> NSTextField {
        label("", id: "reports.chart.\(chart).readout", size: 11, color: .secondaryLabelColor)
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    @objc private func exportRequested(_ sender: NSButton) {
        guard sender.isEnabled else { return }
        onRequest(.exportCSV)
    }

    @objc private func periodChanged(_ sender: NSSegmentedControl) {
        guard let choice = ReportsPeriod(rawValue: sender.selectedSegment) else { return }
        onRequest(.period(choice))
    }
}

/// The export scope is explained before asking for a destination.
final class ReportsExportSheet: NSPanel {
    var onSave: () -> Void = {}
    var onCancel: () -> Void = {}

    init(dailyOnly: Bool) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200),
                   styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        let title = ReportsView.label("Export Reports", id: "", size: 20, weight: .semibold)
        let scope = dailyOnly ? ["Battery health only, the last 30 days"]
            : ["The selected period's readings, every 5 minutes", "Battery health, the last 30 days"]
        let scopeLabels = scope.map { ReportsView.label($0, id: "", size: 13) }
        let scopeStack = NSStackView(views: scopeLabels).vertical(spacing: 6)
        let help = NSTextField(wrappingLabelWithString:
            "Times in UTC, temperature in °C. An empty cell means the Mac gave no reading. No device names or process names.")
        help.font = .systemFont(ofSize: 13)
        help.textColor = .secondaryLabelColor
        help.toolTip = "Battery health days are saved as the start of each day in the time zone you had then. That time zone isn't stored, so it can't be shown."
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelExport(_:)))
        let save = NSButton(title: "Save…", target: self, action: #selector(saveExport(_:)))
        for button in [cancel, save] { button.bezelStyle = .rounded }
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        cancel.nextKeyView = save; save.nextKeyView = cancel
        initialFirstResponder = save
        let buttons = NSStackView(views: [NSView(), cancel, save]).horizontal(spacing: 8)
        let stack = NSStackView(views: [title, scopeStack, help, buttons]).vertical(spacing: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            help.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        // Fit the sheet to its copy, with no empty band above the buttons.
        content.frame.size.width = 480
        content.layoutSubtreeIfNeeded()
        setContentSize(NSSize(width: 480, height: ceil(stack.fittingSize.height) + 44))
    }

    required init?(coder: NSCoder) { nil }
    @objc private func saveExport(_ sender: NSButton) { onSave() }
    @objc private func cancelExport(_ sender: NSButton) { onCancel() }
}

private extension NSStackView {
    func vertical(spacing: CGFloat) -> NSStackView {
        orientation = .vertical; alignment = .leading; self.spacing = spacing; return self
    }
    func horizontal(spacing: CGFloat = 8) -> NSStackView {
        orientation = .horizontal; alignment = .centerY; self.spacing = spacing; return self
    }
}

/// A legend key: a filled square, or a short dashed stroke for a dashed line.
final class ReportsSwatch: NSView {
    let color: NSColor
    let dashed: Bool
    init(color: NSColor, dashed: Bool = false) {
        self.color = color
        self.dashed = dashed
        super.init(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 10), heightAnchor.constraint(equalToConstant: 10)])
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard dashed else {
            color.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
            return
        }
        color.setStroke()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 0, y: bounds.midY)); path.line(to: NSPoint(x: bounds.maxX, y: bounds.midY))
        path.lineWidth = 2
        path.setLineDash([3, 2], count: 2, phase: 0)
        path.stroke()
    }
}

/// One line of a chart: its samples, broken where nothing was recorded.
struct ReportsChartLine {
    let samples: [[ReportsSample]]
    let color: NSColor
    /// Told apart by more than color when two lines share a chart.
    let dashed: Bool
    /// Named in the hover readout when a chart has more than one line.
    let name: String?
    init(_ samples: [[ReportsSample]], _ color: NSColor, dashed: Bool = false, name: String? = nil) {
        self.samples = samples; self.color = color; self.dashed = dashed; self.name = name
    }
}

// Precomputed inputs for the hosted chart, including the existing axis labels.
struct ReportsChartSeries: Equatable {
    let id: Int
    let lineIndex: Int
    let segmentIndex: Int
    let points: [ReportsSample]
    let color: NSColor
    let dashed: Bool
    let mark: ChartSeriesMark
}
struct ReportsChartModel: Equatable {
    var series: [ReportsChartSeries] = []
    var bands: [DateInterval] = []
    var xDomain = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 1)
    var yDomain: ClosedRange<Double> = 0...1
    var yAxis: [(value: Double, label: String)] = []
    var xAxis: [(date: Date, label: String)] = []
    var labelColor: NSColor = .clear
    var emptyText: String?
    var showsChart = false
    /// The rule and dots drawn while the pointer is over the chart.
    var hover: ReportsChartHover?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.series == rhs.series && lhs.bands == rhs.bands && lhs.xDomain == rhs.xDomain
            && lhs.yDomain == rhs.yDomain && lhs.yAxis.elementsEqual(rhs.yAxis, by: { $0 == $1 })
            && lhs.xAxis.elementsEqual(rhs.xAxis, by: { $0 == $1 }) && lhs.labelColor == rhs.labelColor
            && lhs.emptyText == rhs.emptyText && lhs.showsChart == rhs.showsChart && lhs.hover == rhs.hover
    }
}

/// A time chart: lines broken where nothing was recorded, and shaded spans.
final class ReportsChartView: NSView {
    private let chartState = ChartState(ReportsChartModel())
    private var hostingView: NSHostingView<ReportsChart>!
    var chartModel: ReportsChartModel { chartState.model }
    private(set) var chartUpdateTransaction = ChartState<ReportsChartModel>.updateTransaction
    /// Axis labels: at least 4.5:1 on the cards in light and dark (secondaryLabelColor is 3.9:1 on white).
    static let labelColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55) : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.58)
    }
    private(set) var range = DateInterval()
    private(set) var lines: [ReportsChartLine] = []
    private(set) var bands: [DateInterval] = []
    /// Shown instead of the chart; "" draws nothing.
    private(set) var emptyText: String?
    private var scale: ClosedRange<Double>?
    private var suffix = ""
    var calendar = Calendar.current {
        didSet { if calendar != oldValue { rebuildModel() } }
    }
    private let axisFormatter = DateFormatter()
    private var cachedAxisRange: DateInterval?
    private var cachedAxisCalendar: Calendar?
    private var cachedAxisLabels: [(String, Date)] = []
    /// Every `axisStride`-th time label is shown, so labels never touch on a narrow chart (Issue #442).
    private var axisStride = 1
    /// How far past a run's ends a hovered time still reads that run: half the 5-minute step.
    var hoverTolerance: TimeInterval = 150
    /// False shows only the date in the readout (the daily capacity chart).
    var hoverShowsTime = true
    /// What the card header shows for the hovered time; nil when not hovering.
    private(set) var readout: ReportsChartReadout?
    /// Called whenever `readout` changes, including to nil.
    var onReadoutChange: ((ReportsChartReadout?) -> Void)?
    /// The pointer's time, kept so new data under a still pointer updates the readout.
    private var hoveredTime: Date?
    /// Separate from the axis formatter; configured on every use.
    private let readoutFormatter = DateFormatter()

    override var isFlipped: Bool { true }

    init(id: String) {
        super.init(frame: .zero)
        hostingView = NSHostingView(rootView: ReportsChart(state: chartState, onHover: { [weak self] in self?.hover(at: $0) }))
        hostingView.sizingOptions = []
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
        setAccessibilityIdentifier(id)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { nil }

    func show(range: DateInterval, lines: [ReportsChartLine], bands: [DateInterval],
              scale: ClosedRange<Double>?, suffix: String, empty: String?) {
        self.range = range; self.lines = lines; self.bands = bands
        self.scale = scale; self.suffix = suffix; emptyText = empty
        let drawn = lines.flatMap(\.samples).filter { !$0.isEmpty }.count
        setAccessibilityValue(empty ?? "\(drawn) line\(drawn == 1 ? "" : "s")")
        rebuildModel()
    }

    /// A chart that leaves its window forgets the pointer, as if it had left the chart.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { hover(at: nil) }
    }

    /// The pointer's time over the chart, or nil when it leaves.
    func hover(at date: Date?) {
        hoveredTime = date
        var model = chartModel
        let readout = applyHover(to: &model)
        publish(model)
        setReadout(readout)
    }

    /// A value in the gridline style: one decimal when it isn't whole, then the unit.
    static func valueText(_ value: Double, suffix: String) -> String {
        let format = abs(value) > 1e12 ? "%.3g" : (value.rounded() == value ? "%.0f" : "%.1f")
        return String(format: format, value) + suffix
    }

    /// Sets `model.hover` for the kept pointer time and returns the matching readout.
    /// Forgets the pointer when nothing can be read there (no chart, or outside the range).
    private func applyHover(to model: inout ReportsChartModel) -> ReportsChartReadout? {
        let found = hoveredTime.flatMap { lookup(at: $0, in: model) }
        if found == nil { hoveredTime = nil }
        model.hover = found?.hover
        return found?.readout
    }

    /// Always keeps the newest readout (so `hovered` is current) but tells the header only
    /// when what it shows changes.
    private func setReadout(_ newValue: ReportsChartReadout?) {
        let changed = newValue != readout
        readout = newValue
        if changed { onReadoutChange?(newValue) }
    }

    /// Each line's nearest sample in a drawn run that reaches the hovered time; gaps are never bridged.
    private func lookup(at date: Date, in model: ReportsChartModel)
        -> (readout: ReportsChartReadout, hover: ReportsChartHover)? {
        guard model.showsChart, Self.validDate(date), range.contains(date) else { return nil }
        let tolerance = hoverTolerance.isFinite ? max(hoverTolerance, 0) : 0
        func distance(_ sample: ReportsSample) -> TimeInterval { abs(sample.at.timeIntervalSince(date)) }
        var entries: [ReportsChartReadout.Entry] = []
        for (lineIndex, line) in lines.enumerated() {
            var best: ReportsSample?
            for series in model.series where series.lineIndex == lineIndex {
                guard let first = series.points.first, let last = series.points.last,
                      first.at.addingTimeInterval(-tolerance) <= date,
                      date <= last.at.addingTimeInterval(tolerance) else { continue }
                for sample in series.points where best.map({ distance(sample) < distance($0) }) ?? true {
                    best = sample
                }
            }
            guard let best else { continue }
            entries.append(.init(lineIndex: lineIndex, name: line.name, sample: best,
                                 valueText: Self.valueText(best.value, suffix: suffix)))
        }
        let ruleTime = entries.min { distance($0.sample) < distance($1.sample) }?.sample.at ?? date
        let formatter = readoutFormatter
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = !hoverShowsTime ? "d MMM" : (range.duration <= 1.01 * 86_400 ? "HH:mm" : "d MMM HH:mm")
        let readout = ReportsChartReadout(hovered: date, ruleTime: ruleTime, timeText: formatter.string(from: ruleTime),
                                          entries: entries)
        let dots = entries.map { entry in
            ReportsChartHover.Dot(at: entry.sample.at, y: ChartDomain.fraction(entry.sample.value, in: model.yDomain),
                                  color: lines[entry.lineIndex].color)
        }
        return (readout, ReportsChartHover(ruleTime: ruleTime, dots: dots))
    }

    private static func validDate(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite && date >= .distantPast && date <= .distantFuture
    }

    private func rebuildModel() {
        var model = ReportsChartModel()
        model.labelColor = Self.labelColor
        model.emptyText = emptyText
        guard Self.validDate(range.start), Self.validDate(range.end), range.duration > 0 else {
            model.emptyText = emptyText ?? ""
            let readout = applyHover(to: &model)
            publish(model)
            setReadout(readout)
            return
        }
        model.xDomain = range
        model.yDomain = shownScale
        model.yAxis = gridLines
        axisStride = fittingAxisStride()
        model.xAxis = axisLabels().enumerated().filter { $0.offset % axisStride == 0 }.map { (date: $0.element.1, label: $0.element.0) }
        model.showsChart = emptyText == nil
        if model.showsChart {
            for (lineIndex, line) in lines.enumerated() {
                for (segmentIndex, samples) in line.samples.enumerated() {
                    var run: [ReportsSample] = []
                    func closeRun() {
                        guard !run.isEmpty else { return }
                        model.series.append(ReportsChartSeries(id: model.series.count, lineIndex: lineIndex,
                            segmentIndex: segmentIndex, points: run, color: line.color, dashed: line.dashed,
                            mark: run.count == 1 ? .point : .line))
                        run = []
                    }
                    for sample in samples {
                        // Invalid observations break a run rather than bridging missing data.
                        guard sample.value.isFinite, Self.validDate(sample.at) else { closeRun(); continue }
                        if let last = run.last, sample.at < last.at { closeRun() }
                        run.append(sample)
                    }
                    closeRun()
                }
            }
            model.bands = bands.compactMap { band in
                guard Self.validDate(band.start), Self.validDate(band.end) else { return nil }
                let left = max(band.start, range.start), right = min(band.end, range.end)
                return right > left ? DateInterval(start: left, end: right) : nil
            }
        }
        let readout = applyHover(to: &model)
        publish(model)
        setReadout(readout)
    }

    private func publish(_ model: ReportsChartModel) {
        if chartState.replace(model, transaction: chartUpdateTransaction) {
            hostingView?.needsLayout = true
            needsLayout = true
        }
    }

    /// The vertical scale: fixed, or the values' own range with some room.
    private var shownScale: ClosedRange<Double> {
        if let scale, scale.lowerBound.isFinite, scale.upperBound.isFinite {
            return ChartDomain.nonzero(scale.lowerBound, scale.upperBound)
        }
        let values = lines.flatMap { $0.samples.flatMap { $0 } }
            .filter { $0.value.isFinite && Self.validDate($0.at) }.map(\.value)
        guard let low = values.min(), let high = values.max() else { return 0...100 }
        let pad = max((high / 2 - low / 2) * 0.3, 1)
        var lower = ((low - pad).isFinite ? low - pad : low).rounded(.down)
        var upper = ((high + pad).isFinite ? high + pad : high).rounded(.up)
        // Fixed charge/use charts use 0...100; raw capacity estimates may reach 200%.
        if suffix == "%" { lower = max(lower, 0); upper = min(upper, 200) }
        return ChartDomain.nonzero(lower, max(upper, lower + 1))
    }

    /// The gridlines' labels, bottom to top.
    var gridLabels: [String] { gridLines.map(\.label) }

    /// Bottom, middle and top, each labeled with its real value: one decimal when it isn't whole.
    private var gridLines: [(value: Double, label: String)] {
        let yScale = shownScale
        return [yScale.lowerBound, yScale.lowerBound / 2 + yScale.upperBound / 2, yScale.upperBound].map { value in
            (value, Self.valueText(value, suffix: suffix))
        }
    }

    /// A narrower chart shows fewer time labels when a new width changes how many fit.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if fittingAxisStride() != axisStride { rebuildModel() }
    }

    /// The smallest step through the evenly spaced time labels that keeps the widest of them, with
    /// 8 pt of room, apart. The plot is the chart less the scale's labels and their 8 pt margin.
    private func fittingAxisStride() -> Int {
        let labels = axisLabels()
        guard labels.count > 1, bounds.width > 0, range.duration > 0 else { return 1 }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10)]
        func width(_ text: String) -> CGFloat { ceil(NSAttributedString(string: text, attributes: attributes).size().width) }
        let plot = bounds.width - (gridLabels.map(width).max() ?? 0) - 8
        let spacing = plot * CGFloat(labels[1].1.timeIntervalSince(labels[0].1) / range.duration)
        guard plot > 0, spacing > 0 else { return labels.count }
        let needed = (labels.map { width($0.0) }.max() ?? 0) + 8
        return max(1, Int((needed / spacing).rounded(.up)))
    }

    /// Every 6 hours for a day or less, otherwise at the start of days.
    private func axisLabels() -> [(String, Date)] {
        guard range.duration > 0, Self.validDate(range.start), Self.validDate(range.end) else { return [] }
        if cachedAxisRange == range && cachedAxisCalendar == calendar { return cachedAxisLabels }
        let formatter = axisFormatter
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let days = range.duration / 86_400
        let short = days <= 1.01
        formatter.dateFormat = short ? "HH:mm" : "d MMM"
        let step: DateComponents = short ? DateComponents(hour: 6) : DateComponents(day: max(1, Int((days / 6).rounded(.up))))
        var date = short ? range.start : calendar.startOfDay(for: range.start)
        if date < range.start, let next = calendar.date(byAdding: .day, value: 1, to: date) { date = next }
        var labels: [(String, Date)] = []
        while date < range.end, labels.count < 8 {
            labels.append((formatter.string(from: date), date))
            guard let next = calendar.date(byAdding: step, to: date), next > date else { break }
            date = next
        }
        cachedAxisRange = range
        cachedAxisCalendar = calendar
        cachedAxisLabels = labels
        return labels
    }
}

private struct ReportsChart: View {
    @ObservedObject var state: ChartState<ReportsChartModel>
    /// The pointer's time over the plot, or nil when it leaves or can't be read.
    let onHover: (Date?) -> Void

    var body: some View {
        let model = state.model
        Group {
            if model.showsChart {
                chart(model)
            } else {
                Text(model.emptyText ?? "")
                    .font(.system(size: 12))
                    .foregroundColor(Color(nsColor: .secondaryLabelColor))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chart(_ model: ReportsChartModel) -> some View {
        Chart {
            ForEach(model.bands.indices, id: \.self) { index in
                RectangleMark(xStart: .value("Start", model.bands[index].start),
                              xEnd: .value("End", model.bands[index].end),
                              yStart: .value("Bottom", 0.0), yEnd: .value("Top", 1.0))
                    .foregroundStyle(Color(nsColor: .systemGreen).opacity(0.18))
            }
            ForEach(model.series, id: \.id) { series in
                ForEach(series.points.indices, id: \.self) { index in
                    let sample = series.points[index]
                    let y = ChartDomain.fraction(sample.value, in: model.yDomain)
                    if series.mark == .point {
                        PointMark(x: .value("Time", sample.at), y: .value("Value", y))
                            .symbolSize(9)
                            .foregroundStyle(Color(nsColor: series.color))
                    } else {
                        LineMark(x: .value("Time", sample.at), y: .value("Value", y), series: .value("Segment", series.id))
                            .lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round, dash: series.dashed ? [5, 3] : []))
                            .foregroundStyle(Color(nsColor: series.color))
                    }
                }
            }
            // Drawn after the lines so the rule and dots sit on top.
            if let hover = model.hover {
                RuleMark(x: .value("Time", hover.ruleTime))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .foregroundStyle(Color(nsColor: model.labelColor))
                ForEach(hover.dots.indices, id: \.self) { index in
                    let dot = hover.dots[index]
                    PointMark(x: .value("Time", dot.at), y: .value("Value", dot.y))
                        .symbolSize(28)
                        .foregroundStyle(Color(nsColor: dot.color))
                }
            }
        }
        .chartXScale(domain: model.xDomain.start...model.xDomain.end)
        .chartYScale(domain: 0.0...1.0)
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: model.yAxis.map { ChartDomain.fraction($0.value, in: model.yDomain) }) { tick in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Color(nsColor: .separatorColor))
                AxisValueLabel {
                    if tick.index < model.yAxis.count {
                        Text(model.yAxis[tick.index].label)
                            .font(.system(size: 10))
                            .foregroundColor(Color(nsColor: model.labelColor))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: model.xAxis.map(\.date)) { tick in
                AxisValueLabel {
                    if tick.index < model.xAxis.count {
                        Text(model.xAxis[tick.index].label)
                            .font(.system(size: 10))
                            .foregroundColor(Color(nsColor: model.labelColor))
                    }
                }
            }
        }
        // macOS 13: map the pointer to a time; the overlay adds no other gesture.
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            let x = point.x - geometry[proxy.plotAreaFrame].origin.x
                            onHover(proxy.value(atX: x, as: Date.self))
                        case .ended:
                            onHover(nil)
                        }
                    }
            }
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
    }
}

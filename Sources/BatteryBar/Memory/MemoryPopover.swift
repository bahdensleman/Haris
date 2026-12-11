import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What the memory popover shows, as text, from accepted readings only (1.2).
/// Missing values are left out; nothing is estimated here.
struct MemoryPopoverContent: Equatable {
    typealias Level = MemoryPressurePresentation.Level
    struct Segment: Equatable {
        var name: String
        var value: String
        var fraction: Double
    }
    struct App: Equatable {
        var name: String
        var value: String
        var trail: [Double]
        /// The row's group key (B7).
        var key = ""
        /// "System", "Tool" or nil.
        var mark: String? = nil
        var icon: NSImage? = nil
    }
    var word = ""
    var level = Level.unknown
    var pressure = "–"
    var chart: [PopoverChartPoint] = []
    var usedTotal = ""
    /// App, Wired, Compressed, Cached files, as fractions of the total.
    var breakdown: [Segment] = []
    /// "" when macOS gives no swap reading.
    var swap = ""
    var apps: [App] = []
    /// What the apps list says while it has no rows.
    var appsStatus = "Measuring…"

    static let chartMinutes: Double = 5
    /// Process readings kept per trail: about 200 s at the 10 s process pace (#429).
    static let trailLength = 20

    static func make(memory frames: [MonitoringDelivery], history: [HistoryObservation], now: Double, unit: ByteUnit,
                     trails: [String: [Double]], identify: (ProcessRecord) -> ProcessIdentity = PopoverParts.rawIdentity) -> MemoryPopoverContent {
        var content = MemoryPopoverContent()
        let size = { (bytes: UInt64) in SystemInfo.format(bytes, style: unit.countStyle) }
        let reading = ModuleDisplay.detail(.memory, in: frames)
        if case .memory(let detail)? = reading.value {
            content.level = Level(detail.pressureLevel)
            content.word = word(detail.pressureLevel)
            if reading.stale { content.word += " · out of date" }
            // 100 minus the free level macOS reports; without it, no %.
            if let free = detail.freePercent { content.pressure = Fmt.percent((100 - free.value).rounded()) }
            content.usedTotal = "\(size(detail.used)) used · \(size(detail.total)) total"
            content.breakdown = breakdown(detail, size: size)
            if let swap = detail.swap {
                content.swap = swap.total == 0 ? "Swap used: 0 MB" : "Swap used: \(size(swap.used)) of \(size(swap.total))"
            }
        } else {
            content.word = PopoverParts.waitingText(reading.sample)
        }
        let processes = ModuleDisplay.detail(.processes, in: frames)
        if case .processes(let detail)? = processes.value {
            content.apps = apps(detail.memoryRecords, trails: trails, size: size, identify: identify)
            content.appsStatus = "No processes reported"
        } else {
            content.appsStatus = PopoverParts.waitingText(processes.sample)
        }
        content.chart = PopoverParts.chart(history, now: now, minutes: chartMinutes)
        return content
    }

    /// Adds the newest resident size to each process's trail (shared keying in `PopoverParts`).
    static func trails(_ old: [String: [Double]], records: [ProcessRecord]) -> [String: [Double]] {
        PopoverParts.trails(old, records: records, length: trailLength) { Double($0.rssBytes ?? 0) }
    }

    /// The state word, as the text menu says it.
    private static func word(_ level: Int32?) -> String {
        switch level {
        case 1?: return "Normal"
        case 2?: return "Warning"
        case 4?: return "Critical"
        case let level?: return "Level \(level)"
        case nil: return "–"
        }
    }

    private static func breakdown(_ detail: MemoryDetail, size: (UInt64) -> String) -> [Segment] {
        let parts: [(String, UInt64)] = [("App", detail.app), ("Wired", detail.wired), ("Compressed", detail.compressed),
                                         ("Cached files", detail.cached)]
        return parts.map { name, bytes in
            Segment(name: name, value: size(bytes), fraction: detail.total == 0 ? 0 : Double(bytes) / Double(detail.total))
        }
    }

    /// The five largest by resident size; macOS's ranking is already largest first.
    private static func apps(_ records: [ProcessRecord], trails: [String: [Double]], size: (UInt64) -> String,
                             identify: (ProcessRecord) -> ProcessIdentity) -> [App] {
        let rows = zip(records, PopoverParts.trailKeys(records)).compactMap { record, key -> App? in
            guard let bytes = record.rssBytes, let row = PopoverParts.shown(record, identify) else { return nil }
            return App(name: row.name, value: size(bytes), trail: key.flatMap { trails[$0] } ?? [], key: row.key, mark: row.mark,
                       icon: row.icon)
        }
        return Array(rows.prefix(5))
    }
}

/// A thin bar split into the memory segments, left to right, as fractions of the total.
final class MemoryBreakdownBarView: NSView {
    var segments: [MemoryPopoverContent.Segment] = [] { didSet { needsDisplay = true } }
    /// App, Wired, Compressed, Cached files.
    static let colors: [NSColor] = [.systemBlue, .systemPurple, .systemOrange, .systemGray]

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.quaternaryLabelColor.setFill()
        track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        var x: CGFloat = 0
        for (index, segment) in segments.enumerated() {
            let width = bounds.width * CGFloat(min(max(segment.fraction, 0), 1))
            guard width > 0 else { continue }
            Self.colors[index % Self.colors.count].setFill()
            NSRect(x: x, y: 0, width: min(width, bounds.width - x), height: bounds.height).fill()
            x += width
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A small coloured square for the breakdown legend.
private final class MemorySwatchView: NSView {
    var color: NSColor = .clear { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
    }
}

/// The memory popover in the approved layout (Mac Performance Monitor's, with a breakdown bar
/// added): header, pressure chart, used and total, breakdown, swap, top apps, then actions.
final class MemoryPopoverView: NSView {
    var actions = PopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 380
    private static let trailWidth: CGFloat = 34, valueWidth: CGFloat = 60
    /// What an app row's name and badge share: the row less its icon, trail, value and gaps.
    static let nameRoom = width - 24 - 16 - trailWidth - valueWidth - 3 * 8
    private let summary = PopoverParts.ClickArea()
    private let icon = NSImageView()
    private let word = PopoverParts.label("", id: "memory.popover.word", size: 13, weight: .medium)
    private let pressure = PopoverParts.label("–", id: "memory.popover.pressure", size: 22, weight: .semibold)
    private let chart = PopoverChartView()
    private let caption = PopoverParts.label("Last 5 minutes", id: "memory.popover.chart.caption", size: 11, color: .secondaryLabelColor)
    private let usedTotal = PopoverParts.label("", id: "memory.popover.usedTotal", size: 11, color: .secondaryLabelColor)
    private let bar = MemoryBreakdownBarView()
    private var legend: NSStackView!
    private var legendItems: [(item: NSStackView, name: NSTextField, value: NSTextField)] = []
    private let swap = PopoverParts.label("", id: "memory.popover.swap", size: 11, color: .secondaryLabelColor)
    private let appsTitle = PopoverParts.label("Top memory", id: "memory.popover.apps.title", size: 11, color: .secondaryLabelColor)
    private let appsEmpty = PopoverParts.label("Measuring…", id: "memory.popover.apps.empty", size: 13, color: .secondaryLabelColor)
    private let note = PopoverParts.label("Resident size, not Activity Monitor's footprint", id: "memory.popover.apps.note",
                                          size: 10, color: .tertiaryLabelColor)
    private var appRows: [(row: NSStackView, label: PopoverParts.AppLabel, trail: CPUTrailView, value: NSTextField)] = []
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 480))
        setAccessibilityIdentifier("memory.popover.root")
        build(version: version)
        render(MemoryPopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    func render(_ content: MemoryPopoverContent) {
        let color = MemoryPressurePresentation.color(content.level)
        icon.image = NSImage(systemSymbolName: MemoryPressurePresentation.symbol(content.level), accessibilityDescription: nil)
        icon.contentTintColor = color
        word.stringValue = content.word
        word.textColor = color
        pressure.stringValue = content.pressure
        chart.points = content.chart
        chart.color = color
        usedTotal.stringValue = content.usedTotal
        usedTotal.isHidden = content.usedTotal.isEmpty
        bar.segments = content.breakdown
        bar.isHidden = content.breakdown.isEmpty
        legend.isHidden = content.breakdown.isEmpty
        for (index, parts) in legendItems.enumerated() {
            let segment = index < content.breakdown.count ? content.breakdown[index] : nil
            parts.item.isHidden = segment == nil
            parts.name.stringValue = segment?.name ?? ""
            parts.value.stringValue = segment?.value ?? ""
        }
        swap.stringValue = content.swap
        swap.isHidden = content.swap.isEmpty
        appsEmpty.stringValue = content.appsStatus
        appsEmpty.isHidden = !content.apps.isEmpty
        for (index, parts) in appRows.enumerated() {
            let app = index < content.apps.count ? content.apps[index] : nil
            parts.row.isHidden = app == nil
            parts.label.show(app.map { ($0.name, $0.mark, $0.icon) }, room: Self.nameRoom)
            parts.value.stringValue = app?.value ?? ""
            parts.trail.values = app?.trail ?? []
        }
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow() { footer.refreshUpdateRow(actions.updates()) }

    // MARK: - Building

    private func build(version: String) {
        icon.setAccessibilityIdentifier("memory.popover.icon")
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        pressure.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        pressure.alignment = .right
        pressure.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = PopoverParts.row([icon, word, spacer, pressure], spacing: 8)
        header.alignment = .firstBaseline
        chart.setAccessibilityIdentifier("memory.popover.chart")
        chart.minutes = MemoryPopoverContent.chartMinutes
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 52).isActive = true
        usedTotal.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        bar.setAccessibilityIdentifier("memory.popover.breakdown")
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 8).isActive = true
        legend = buildLegend()
        swap.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        for index in 0..<5 {
            let label = PopoverParts.AppLabel(id: "memory.popover.app.\(index)")
            let trail = CPUTrailView()
            trail.setAccessibilityIdentifier("memory.popover.app.\(index).trail")
            trail.translatesAutoresizingMaskIntoConstraints = false
            trail.widthAnchor.constraint(equalToConstant: Self.trailWidth).isActive = true
            trail.heightAnchor.constraint(equalToConstant: 14).isActive = true
            let value = PopoverParts.label("", id: "memory.popover.app.\(index).value", size: 11, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: Self.valueWidth).isActive = true
            let row = PopoverParts.row([label.icon, label.stack, trail, value], spacing: 8)
            row.alignment = .centerY
            appRows.append((row, label, trail, value))
        }
        let apps = PopoverParts.column([appsTitle, appsEmpty] + appRows.map(\.row) + [note], spacing: 4)

        let summaryStack = PopoverParts.column([header, chart, caption, usedTotal, bar, legend, swap,
                                                PopoverParts.separator(), apps], spacing: 8)
        summaryStack.setCustomSpacing(4, after: caption)
        summaryStack.setCustomSpacing(6, after: bar)
        summary.setAccessibilityIdentifier("memory.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open the Overview")
        summary.onClick = { [weak self] in self?.openOverview() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])

        // Haris has no memory page; the Overview holds the memory card and graph.
        footer = PopoverFooter(prefix: "memory.popover", openTitle: "Open Overview", openSymbol: "macwindow", version: version)
        footer.onOpen = { [weak self] in self?.openOverview() }
        footer.onSettings = { [weak self] in self?.dismiss(); self?.actions.openSettings() }
        footer.onUpdates = { [weak self] in self?.dismiss(); self?.actions.updates()?.checkNow() }
        footer.onQuit = { [weak self] in self?.dismiss(); self?.actions.quit() }

        let content = PopoverParts.column([summary, PopoverParts.separator(), footer.stack], spacing: 8)
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 10, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        var constraints = [
            widthAnchor.constraint(equalToConstant: Self.width),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor)]
        for view in [summary, footer.stack] {
            constraints.append(view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24))
        }
        for view in [header, chart, caption, usedTotal, bar, legend!, swap, apps] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints += appRows.map { $0.row.widthAnchor.constraint(equalTo: apps.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    /// One coloured square with "Name size" per segment, in the bar's colours, two to a row.
    private func buildLegend() -> NSStackView {
        for index in 0..<4 {
            let swatch = MemorySwatchView()
            swatch.color = MemoryBreakdownBarView.colors[index]
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatch.widthAnchor.constraint(equalToConstant: 8).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 8).isActive = true
            let name = PopoverParts.label("", id: "memory.popover.breakdown.\(index).name", size: 10, color: .secondaryLabelColor)
            let value = PopoverParts.label("", id: "memory.popover.breakdown.\(index).value", size: 10)
            value.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            let item = PopoverParts.row([swatch, name, value], spacing: 3)
            item.alignment = .centerY
            item.setCustomSpacing(5, after: swatch)
            legendItems.append((item, name, value))
        }
        // Two rows of two, so sizes such as "12.34 GB" never crowd one line.
        let rows = [legendItems[0...1], legendItems[2...3]].map { pair -> NSStackView in
            let row = PopoverParts.row(pair.map(\.item), spacing: 8)
            row.distribution = .fillEqually
            return row
        }
        let legend = PopoverParts.column(rows, spacing: 4)
        legend.setAccessibilityIdentifier("memory.popover.breakdown.legend")
        NSLayoutConstraint.activate(rows.map { $0.widthAnchor.constraint(equalTo: legend.widthAnchor) })
        return legend
    }

    private func openOverview() { dismiss(); actions.openPage(.overview) }
}

/// Binds the memory popover to the shared runtime while it is open: the memory reading the
/// item already takes, the shared process list and the live pressure history. It never
/// starts a CPU reading of its own; closing stops the process list and clears the trails,
/// but keeps the last list for a quick reopen (#531).
final class MemoryPopoverController: ModulePopover {
    let view: MemoryPopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let identify: (ProcessRecord) -> ProcessIdentity
    private let commands: () -> (any TopbarCommands)?
    private var token: UInt64?
    /// The process list only: a CPU-category subscription narrowed to no CPU source.
    private var processToken: UInt64?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0
    private var trails: [String: [Double]] = [:]
    /// When the process reading last added to the trails was taken.
    private var trailCapture: Double?
    private var kept = KeptProcessList()

    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         actions: PopoverActions = PopoverActions(), version: String = "",
         identify: @escaping (ProcessRecord) -> ProcessIdentity = PopoverParts.rawIdentity) {
        self.identify = identify
        self.runtime = runtime
        self.commands = commands
        view = MemoryPopoverView(version: version)
        view.actions = actions
        view.dismiss = { [weak self] in self?.dismiss() }
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the popover drops them at once.
        let receive: ([MonitoringDelivery]) -> Void = { [weak self] _ in
            guard let self, self.attached, self.generation == current else { return }
            self.render()
        }
        if let token = runtime.subscribe(category: .ram, receiveInvalidations: true, receive: receive) {
            self.token = token
            // A read already running for the item also reaches the popover.
            runtime.joinInFlight(token)
        }
        // The shared process list runs while open, without a CPU reading of its own.
        if let token = runtime.subscribe(category: .cpu, sources: [], receiveInvalidations: true, receive: receive) {
            processToken = token
            runtime.setMenuOpen(token, open: true)
        }
        // A check that ends or finds an update while the popover is open shows at once.
        if let shared = view.actions.updates() {
            updates = shared
            updatesObserver = shared.observe { [weak self] in
                guard let self, self.attached, self.generation == current else { return }
                self.view.refreshUpdateRow()
            }
        }
        view.refreshUpdateRow()
        render()
    }

    func detach() {
        guard attached else { return }
        attached = false; generation &+= 1
        if let updatesObserver { updates?.removeObserver(updatesObserver) }
        updatesObserver = nil; updates = nil
        if let processToken {
            runtime.setMenuOpen(processToken, open: false)
            runtime.unsubscribe(processToken)
        }
        if let token { runtime.unsubscribe(token) }
        token = nil; processToken = nil
        // The kept list's reading stays in `trailCapture`, so showing it again adds no trail point.
        trails = [:]
    }

    /// Reads the runtime's current frames and history each time, so their age is up to date.
    private func render() {
        let frames = kept.frames([token, processToken].compactMap { $0 }.flatMap(runtime.frames(for:)), runtime: runtime)
        let processes = ModuleDisplay.detail(.processes, in: frames)
        if let sample = processes.sample, sample.capturedAt != trailCapture, case .processes(let detail)? = processes.value {
            trailCapture = sample.capturedAt
            trails = MemoryPopoverContent.trails(trails, records: detail.memoryRecords)
        }
        let now = runtime.now
        let history = MetricCatalog.standard.resolve("memory.pressure").map {
            runtime.history.observations(for: $0, window: .fiveMinutes, now: now)
        } ?? []
        let unit = commands()?.snapshot.byteUnits.memory ?? .binary
        view.render(MemoryPopoverContent.make(memory: frames, history: history, now: now, unit: unit, trails: trails,
                                              identify: identify))
    }
}

import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What the CPU popover shows, as text, from accepted readings only (1.2).
/// Missing values are left out; nothing is estimated here.
struct CPUPopoverContent: Equatable {
    enum Level: Equatable { case light, busy, heavy, unknown }
    struct Cluster: Equatable {
        var name: String
        var caption: String
        /// Each core's busy %; nil when it was not measured.
        var cores: [Double?]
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
    var total = "–"
    var level = Level.unknown
    var word = ""
    var load = ""
    var chart: [PopoverChartPoint] = []
    var chip = ""
    var clusters: [Cluster] = []
    var apps: [App] = []
    /// What the apps list says while it has no rows.
    var appsStatus = "Measuring…"

    static let chartMinutes: Double = 5
    /// Process readings kept per trail: about 200 s at the 10 s process pace (#429).
    static let trailLength = 20

    static func make(cpu frames: [MonitoringDelivery], history: [HistoryObservation], now: Double, chip: String?,
                     trails: [String: [Double]], identify: (ProcessRecord) -> ProcessIdentity = PopoverParts.rawIdentity) -> CPUPopoverContent {
        var content = CPUPopoverContent()
        let reading = ModuleDisplay.detail(.cpu, in: frames)
        var cores = ""
        if case .cpu(let detail)? = reading.value {
            let busy = detail.userPercent.value + detail.systemPercent.value
            content.total = Fmt.percent(busy)
            content.level = busy < 60 ? .light : busy < 85 ? .busy : .heavy
            content.word = busy < 60 ? "Light" : busy < 85 ? "Busy" : "Heavy"
            if reading.stale { content.word += " · out of date" }
            content.load = load(detail.loadAverages)
            cores = coreCount(detail)
            content.clusters = clusters(detail, busy: busy)
        } else {
            content.word = PopoverParts.waitingText(reading.sample)
        }
        content.chip = [chip.flatMap(PopoverParts.processName), cores.isEmpty ? nil : cores].compactMap { $0 }.joined(separator: " · ")
        let processes = ModuleDisplay.detail(.processes, in: frames)
        if case .processes(let detail)? = processes.value {
            content.apps = apps(detail.records, trails: trails, identify: identify)
            content.appsStatus = "No processes reported"
        } else {
            content.appsStatus = PopoverParts.waitingText(processes.sample)
        }
        content.chart = chart(history, now: now)
        return content
    }

    /// Adds the newest CPU % to each process's trail (shared keying in `PopoverParts`).
    static func trails(_ old: [String: [Double]], records: [ProcessRecord]) -> [String: [Double]] {
        PopoverParts.trails(old, records: records, length: trailLength) { max(0, $0.cpuPercent.value) }
    }

    /// "load 1.23 · 1.10 · 0.98"; with one missing, the others say which they are.
    private static func load(_ averages: [FiniteNumber?]) -> String {
        if averages.allSatisfy({ $0 != nil }) {
            return "load " + averages.map { String(format: "%.2f", $0!.value) }.joined(separator: " · ")
        }
        let known = zip(["1m", "5m", "15m"], averages).compactMap { label, value in
            value.map { "\(label) " + String(format: "%.2f", $0.value) }
        }
        return known.isEmpty ? "" : "load " + known.joined(separator: " · ")
    }

    /// "18 cores (6 Super + 12 Performance)", with macOS's own cluster names and only
    /// when macOS's core-to-cluster map was verified.
    private static func coreCount(_ detail: CPUDetail) -> String {
        let count = detail.levels.reduce(0) { $0 + $1.cpuIndices.count }
        guard count > 0 else { return "" }
        let total = "\(count) core\(count == 1 ? "" : "s")"
        guard detail.topologyVerified, detail.levels.count > 1 else { return total }
        return total + " (" + detail.levels.map { "\($0.cpuIndices.count) \(Fmt.sanitized($0.name))" }.joined(separator: " + ") + ")"
    }

    private static func clusters(_ detail: CPUDetail, busy: Double) -> [Cluster] {
        func values(_ level: CPULevel) -> [Double?] {
            level.coreBusyPercents.count == level.cpuIndices.count ? level.coreBusyPercents.map { $0?.value }
                : Array(repeating: nil, count: level.cpuIndices.count)
        }
        guard !detail.levels.isEmpty else { return [] }
        guard detail.topologyVerified else {
            let cores = detail.levels.flatMap(values)
            return [Cluster(name: "Cores", caption: "Cores · \(cores.count) · \(Fmt.percent(busy))", cores: cores)]
        }
        return detail.levels.map { level in
            let name = Fmt.sanitized(level.name)
            let parts = [name, "\(level.cpuIndices.count)"] + (level.busyPercent.map { [Fmt.percent($0.value)] } ?? [])
            return Cluster(name: name, caption: parts.joined(separator: " · "), cores: values(level))
        }
    }

    /// The busiest five; CPU % is of one core.
    private static func apps(_ records: [ProcessRecord], trails: [String: [Double]],
                             identify: (ProcessRecord) -> ProcessIdentity) -> [App] {
        let named = zip(records, PopoverParts.trailKeys(records)).compactMap { record, key -> (row: ProcessIdentity, cpu: Double, key: String?)? in
            PopoverParts.shown(record, identify).map { ($0, max(0, record.cpuPercent.value), key) }
        }
        let top = named.enumerated().sorted {
            $0.element.cpu == $1.element.cpu ? $0.offset < $1.offset : $0.element.cpu > $1.element.cpu
        }.prefix(5).map(\.element)
        return top.map {
            App(name: $0.row.name, value: PopoverParts.cpuText($0.cpu), trail: $0.key.flatMap { trails[$0] } ?? [], key: $0.row.key,
                mark: $0.row.mark, icon: $0.row.icon)
        }
    }

    /// The live CPU history of the last 5 minutes, oldest first; a gap starts a new segment.
    private static func chart(_ history: [HistoryObservation], now: Double) -> [PopoverChartPoint] {
        PopoverParts.chart(history, now: now, minutes: chartMinutes)
    }
}

/// One bar per core, grouped by cluster, each group captioned under its bars.
final class CPUCoreGridView: NSView {
    var clusters: [CPUPopoverContent.Cluster] = [] { didSet { needsDisplay = true } }
    private static let colors: [NSColor] = [.systemBlue, .systemTeal, .systemIndigo, .systemPurple]
    private static let captionHeight: CGFloat = 16

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let total = clusters.reduce(0) { $0 + $1.cores.count }
        guard total > 0 else { return }
        let gap: CGFloat = 8, spacing: CGFloat = 2
        let barHeight = bounds.height - Self.captionHeight
        let available = bounds.width - gap * CGFloat(clusters.count - 1)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        var x: CGFloat = 0
        for (index, cluster) in clusters.enumerated() where !cluster.cores.isEmpty {
            let width = available * CGFloat(cluster.cores.count) / CGFloat(total)
            let barWidth = max(1, (width - spacing * CGFloat(cluster.cores.count - 1)) / CGFloat(cluster.cores.count))
            let color = Self.colors[index % Self.colors.count]
            for (i, core) in cluster.cores.enumerated() {
                let left = x + CGFloat(i) * (barWidth + spacing)
                NSColor.quaternaryLabelColor.setFill()
                NSBezierPath(roundedRect: NSRect(x: left, y: 0, width: barWidth, height: barHeight), xRadius: 2, yRadius: 2).fill()
                guard let core else { continue }
                let height = max(2, barHeight * CGFloat(min(max(core, 0), 100) / 100))
                color.setFill()
                NSBezierPath(roundedRect: NSRect(x: left, y: barHeight - height, width: barWidth, height: height), xRadius: 2, yRadius: 2).fill()
            }
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: barHeight + 6, width: 6, height: 6), xRadius: 1.5, yRadius: 1.5).fill()
            let caption = NSAttributedString(string: cluster.caption, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
            caption.draw(with: NSRect(x: x + 9, y: barHeight + 3, width: max(0, width - 9), height: 13),
                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            x += width + gap
        }
    }
}

/// A small trend line of one process's recent CPU, scaled to its own range.
final class CPUTrailView: NSView {
    var values: [Double] = [] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard values.count > 1, let low = values.min(), let high = values.max() else { return }
        let path = NSBezierPath()
        path.lineWidth = 1
        path.lineJoinStyle = .round
        for (index, value) in values.enumerated() {
            let x = bounds.width * CGFloat(index) / CGFloat(values.count - 1)
            let y = high > low ? 1 + (bounds.height - 2) * CGFloat((value - low) / (high - low)) : bounds.height / 2
            if index == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
        }
        NSColor.secondaryLabelColor.setStroke()
        path.stroke()
    }
}

/// The CPU popover in the approved layout (Mac Performance Monitor's, with macOS's own
/// cluster names): header, chart, chip caption, core grid, top apps, then actions.
final class CPUPopoverView: NSView {
    var actions = PopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 380
    private static let trailWidth: CGFloat = 34, valueWidth: CGFloat = 44
    /// What an app row's name and badge share: the row less its icon, trail, value and gaps.
    static let nameRoom = width - 24 - 16 - trailWidth - valueWidth - 3 * 8
    private let summary = PopoverParts.ClickArea()
    private let icon = NSImageView()
    private let total = PopoverParts.label("–", id: "cpu.popover.total", size: 22, weight: .semibold)
    private let word = PopoverParts.label("", id: "cpu.popover.word", size: 13, weight: .medium)
    private let load = PopoverParts.label("", id: "cpu.popover.load", size: 11, color: .secondaryLabelColor)
    private let chart = PopoverChartView()
    private let chip = PopoverParts.label("", id: "cpu.popover.chip", size: 11, color: .secondaryLabelColor)
    private let caption = PopoverParts.label("Last 5 minutes", id: "cpu.popover.chart.caption", size: 11, color: .secondaryLabelColor)
    private let grid = CPUCoreGridView()
    private let coresEmpty = PopoverParts.label("Measuring cores…", id: "cpu.popover.cores.empty", size: 11, color: .secondaryLabelColor)
    private let appsTitle = PopoverParts.label("Top CPU", id: "cpu.popover.apps.title", size: 11, color: .secondaryLabelColor)
    private let appsEmpty = PopoverParts.label("Measuring…", id: "cpu.popover.apps.empty", size: 13, color: .secondaryLabelColor)
    private let note = PopoverParts.label("100% is one core", id: "cpu.popover.apps.note", size: 10, color: .tertiaryLabelColor)
    private var appRows: [(row: NSStackView, label: PopoverParts.AppLabel, trail: CPUTrailView, value: NSTextField)] = []
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 480))
        setAccessibilityIdentifier("cpu.popover.root")
        build(version: version)
        render(CPUPopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    func render(_ content: CPUPopoverContent) {
        let color = Self.color(content.level)
        total.stringValue = content.total
        word.stringValue = content.word
        word.textColor = color
        icon.contentTintColor = color
        load.stringValue = content.load
        load.isHidden = content.load.isEmpty
        chart.points = content.chart
        chart.color = color
        chip.stringValue = content.chip
        grid.clusters = content.clusters
        grid.isHidden = content.clusters.isEmpty
        coresEmpty.isHidden = !content.clusters.isEmpty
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
        icon.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        total.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        total.setContentHuggingPriority(.required, for: .horizontal)
        load.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        load.alignment = .right
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = PopoverParts.row([icon, total, word, spacer, load], spacing: 8)
        header.alignment = .firstBaseline
        chart.setAccessibilityIdentifier("cpu.popover.chart")
        chart.minutes = CPUPopoverContent.chartMinutes
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 52).isActive = true
        chip.lineBreakMode = .byTruncatingMiddle
        chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        grid.setAccessibilityIdentifier("cpu.popover.cores")
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.heightAnchor.constraint(equalToConstant: 54).isActive = true

        for index in 0..<5 {
            let label = PopoverParts.AppLabel(id: "cpu.popover.app.\(index)")
            let trail = CPUTrailView()
            trail.setAccessibilityIdentifier("cpu.popover.app.\(index).trail")
            trail.translatesAutoresizingMaskIntoConstraints = false
            trail.widthAnchor.constraint(equalToConstant: Self.trailWidth).isActive = true
            trail.heightAnchor.constraint(equalToConstant: 14).isActive = true
            let value = PopoverParts.label("", id: "cpu.popover.app.\(index).value", size: 11, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: Self.valueWidth).isActive = true
            let row = PopoverParts.row([label.icon, label.stack, trail, value], spacing: 8)
            row.alignment = .centerY
            appRows.append((row, label, trail, value))
        }
        let apps = PopoverParts.column([appsTitle, appsEmpty] + appRows.map(\.row) + [note], spacing: 4)

        let summaryStack = PopoverParts.column([header, chart, caption, chip, PopoverParts.separator(), grid, coresEmpty,
                                                PopoverParts.separator(), apps], spacing: 8)
        summary.setAccessibilityIdentifier("cpu.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open the Overview")
        summary.onClick = { [weak self] in self?.openOverview() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])

        // Haris has no CPU page; the Overview holds the CPU card and graph.
        footer = PopoverFooter(prefix: "cpu.popover", openTitle: "Open Overview", openSymbol: "macwindow", version: version)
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
        for view in [header, chart, caption, chip, grid, apps] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints += appRows.map { $0.row.widthAnchor.constraint(equalTo: apps.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    private func openOverview() { dismiss(); actions.openPage(.overview) }

    private static func color(_ level: CPUPopoverContent.Level) -> NSColor {
        switch level {
        case .light: return .systemGreen
        case .busy: return .systemOrange
        case .heavy: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }
}

/// Binds the CPU popover to the shared runtime while it is open: the CPU reading the
/// item already takes, the shared process list and the live CPU history. It never
/// starts a reader of its own; closing stops the process list and clears the trails, but
/// keeps the last list for a quick reopen (#531).
final class CPUPopoverController: ModulePopover {
    let view: CPUPopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let identify: (ProcessRecord) -> ProcessIdentity
    private let chip: () -> String?
    /// The chip name, read once on first open.
    private var chipName: String??
    private var token: UInt64?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0
    private var trails: [String: [Double]] = [:]
    /// When the process reading last added to the trails was taken.
    private var trailCapture: Double?
    private var kept = KeptProcessList()

    init(runtime: MenuMonitoringRuntime, chip: @escaping () -> String? = { nil },
         actions: PopoverActions = PopoverActions(), version: String = "",
         identify: @escaping (ProcessRecord) -> ProcessIdentity = PopoverParts.rawIdentity) {
        self.identify = identify
        self.runtime = runtime
        self.chip = chip
        view = CPUPopoverView(version: version)
        view.actions = actions
        view.dismiss = { [weak self] in self?.dismiss() }
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        if chipName == nil { chipName = .some(chip()) }
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the popover drops them at once.
        let receive: ([MonitoringDelivery]) -> Void = { [weak self] _ in
            guard let self, self.attached, self.generation == current else { return }
            self.render()
        }
        if let token = runtime.subscribe(category: .cpu, receiveInvalidations: true, receive: receive) {
            self.token = token
            // A read already running for the item also reaches the popover; the process list runs while open.
            runtime.joinInFlight(token)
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
        if let token {
            runtime.setMenuOpen(token, open: false)
            runtime.unsubscribe(token)
        }
        token = nil
        // The kept list's reading stays in `trailCapture`, so showing it again adds no trail point.
        trails = [:]
    }

    /// Reads the runtime's current frames and history each time, so their age is up to date.
    private func render() {
        let frames = kept.frames(token.map(runtime.frames(for:)) ?? [], runtime: runtime)
        let processes = ModuleDisplay.detail(.processes, in: frames)
        if let sample = processes.sample, sample.capturedAt != trailCapture, case .processes(let detail)? = processes.value {
            trailCapture = sample.capturedAt
            trails = CPUPopoverContent.trails(trails, records: detail.records)
        }
        let now = runtime.now
        let history = MetricCatalog.standard.resolve("cpu.usage").map {
            runtime.history.observations(for: $0, window: .fiveMinutes, now: now)
        } ?? []
        view.render(CPUPopoverContent.make(cpu: frames, history: history, now: now, chip: chipName ?? nil, trails: trails,
                                           identify: identify))
    }
}

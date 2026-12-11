import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What the GPU popover shows, as text, from accepted readings only (1.2, Issue #365).
/// Missing values say so; nothing is estimated here.
struct GPUPopoverContent: Equatable {
    enum Level: Equatable { case light, busy, heavy, unknown }
    struct Bar: Equatable {
        var name: String
        var value: String
        /// percent / 100; nil when it was not measured.
        var fraction: Double?
    }
    struct App: Equatable {
        /// The busiest process of the row.
        var pid: Int32
        /// What the identity source names the row (B7).
        var name: String
        var value: String
        /// The row's group key (B7).
        var key = ""
        /// "System", "Tool" or nil.
        var mark: String? = nil
        var icon: NSImage? = nil
    }
    var caption = "GPU"
    var chip = ""
    var percent = "–"
    var level = Level.unknown
    var word = ""
    var chart: [PopoverChartPoint] = []
    /// Device, Renderer and Tiler.
    var bars: [Bar] = []
    var memory = ""
    var apps: [App] = []
    /// What the apps list says while it has no rows.
    var appsStatus: String?
    var note = "Share of GPU time"

    static let chartMinutes: Double = 5
    /// The busiest apps shown.
    static let appLimit = 3

    /// `apps` nil: the sampler has not started yet.
    static func make(gpu frames: [MonitoringDelivery], history: [HistoryObservation], now: Double, unit: ByteUnit,
                     apps: GPUAppsSample?, identify: (Int32, String) -> ProcessIdentity = PopoverParts.rawIdentity(pid:name:))
                     -> GPUPopoverContent {
        var content = GPUPopoverContent()
        let reading = ModuleDisplay.detail(.gpu, in: frames)
        if case .gpu(let detail)? = reading.value {
            content.chip = [detail.model.flatMap(PopoverParts.processName), detail.cores.map { "\($0)-core" }]
                .compactMap { $0 }.joined(separator: " · ")
            let outOfDate = reading.stale ? " · out of date" : ""
            if let device = detail.devicePercent?.value {
                content.percent = Fmt.percent(device)
                content.level = device < 60 ? .light : device < 85 ? .busy : .heavy
                content.word = (device < 60 ? "Light" : device < 85 ? "Busy" : "Heavy") + outOfDate
            } else {
                // A reading without the device figure: nothing is guessed.
                content.word = "Not available" + outOfDate
            }
            content.bars = bars(detail.devicePercent, detail.rendererPercent, detail.tilerPercent)
            content.memory = "Memory in use: " + (detail.memoryBytes.map { Fmt.bytes($0, unit: unit) } ?? "–")
        } else {
            content.word = PopoverParts.waitingText(reading.sample)
            content.bars = bars(nil, nil, nil)
            content.memory = "Memory in use: –"
        }
        content.chart = PopoverParts.chart(history, now: now, minutes: chartMinutes)
        switch apps {
        case nil, .measuring?:
            content.appsStatus = "Measuring…"
        case .unavailable?:
            content.appsStatus = "Not available"
        case .rates(let rates)?:
            content.apps = top(rates, identify: identify)
            content.appsStatus = content.apps.isEmpty ? "No GPU activity" : nil
        }
        return content
    }

    private static func bars(_ device: FiniteNumber?, _ renderer: FiniteNumber?, _ tiler: FiniteNumber?) -> [Bar] {
        [("Device", device), ("Renderer", renderer), ("Tiler", tiler)].map { name, value in
            Bar(name: name, value: value.map { Fmt.percent($0.value) } ?? "–", fraction: value.map { min(max($0.value / 100, 0), 1) })
        }
    }

    /// The busiest three with a share above 0, by share, once an app's processes are one row (B7);
    /// ties keep the sampler's order.
    private static func top(_ rates: [GPUAppRate], identify: (Int32, String) -> ProcessIdentity) -> [App] {
        typealias Row = (pid: Int32, row: ProcessIdentity, percent: Double, busiest: Double)
        let busy = rates.compactMap { rate -> Row? in
            guard rate.percent.isFinite, rate.percent > 0, let row = PopoverParts.shown(pid: rate.pid, name: rate.name, identify) else { return nil }
            return (rate.pid, row, rate.percent, rate.percent)
        }
        // Grouped before the cut, so two helpers of one app can outrank a single busier process.
        let grouped = ProcessGrouping.merge(busy, key: { $0.row.key }) { a, b -> Row? in
            (b.busiest > a.busiest ? b.pid : a.pid, a.row, a.percent + b.percent, max(a.busiest, b.busiest))
        }
        return grouped.enumerated().sorted {
            $0.element.percent == $1.element.percent ? $0.offset < $1.offset : $0.element.percent > $1.element.percent
        }.prefix(appLimit).map(\.element).map {
            App(pid: $0.pid, name: $0.row.name, value: PopoverParts.cpuText($0.percent), key: $0.row.key, mark: $0.row.mark, icon: $0.row.icon)
        }
    }
}

/// The GPU popover in the approved layout (Mac Performance Monitor's): the device % with the
/// chip, its chart on 0–100, the Device, Renderer and Tiler bars, memory in use, the top GPU
/// apps, then actions.
final class GPUPopoverView: NSView {
    var actions = PopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 380
    /// What an app row's name and grey badge share.
    private(set) var nameRoom: CGFloat = 0
    private let summary = PopoverParts.ClickArea()
    private let icon = NSImageView()
    private let caption = PopoverParts.label("GPU", id: "gpu.popover.caption", size: 11, color: .secondaryLabelColor)
    private let chip = PopoverParts.label("", id: "gpu.popover.chip", size: 13, weight: .medium)
    private let percent = PopoverParts.label("–", id: "gpu.popover.percent", size: 22, weight: .semibold)
    private let word = PopoverParts.label("", id: "gpu.popover.word", size: 11, weight: .medium)
    private let chart = PopoverChartView()
    private let memory = PopoverParts.label("", id: "gpu.popover.memory", size: 11, color: .secondaryLabelColor)
    private let appsTitle = PopoverParts.label("Top GPU", id: "gpu.popover.apps.title", size: 11, color: .secondaryLabelColor)
    private let appsStatus = PopoverParts.label("Measuring…", id: "gpu.popover.apps.status", size: 13, color: .secondaryLabelColor)
    private let note = PopoverParts.label("Share of GPU time", id: "gpu.popover.apps.note", size: 10, color: .tertiaryLabelColor)
    private var bars: [(name: NSTextField, bar: PopoverParts.BarView, value: NSTextField)] = []
    private var barRows: [NSStackView] = []
    private var appRows: [(row: NSStackView, label: PopoverParts.AppLabel, badge: PopoverParts.BadgeView, value: NSTextField)] = []
    private static let valueWidth: CGFloat = 44
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 480))
        setAccessibilityIdentifier("gpu.popover.root")
        build(version: version)
        render(GPUPopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    static func color(_ level: GPUPopoverContent.Level) -> NSColor {
        switch level {
        case .light: return .systemGreen
        case .busy: return .systemOrange
        case .heavy: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }

    func render(_ content: GPUPopoverContent) {
        let color = Self.color(content.level)
        icon.contentTintColor = color
        caption.stringValue = content.caption
        chip.stringValue = content.chip
        chip.isHidden = content.chip.isEmpty
        percent.stringValue = content.percent
        percent.textColor = color
        word.stringValue = content.word
        word.textColor = color
        chart.points = content.chart
        chart.color = color
        for (index, parts) in bars.enumerated() {
            let bar = index < content.bars.count ? content.bars[index] : nil
            barRows[index].isHidden = bar == nil
            parts.name.stringValue = bar?.name ?? ""
            parts.value.stringValue = bar?.value ?? ""
            parts.bar.fraction = bar?.fraction ?? 0
            parts.bar.isHidden = bar?.fraction == nil
        }
        memory.stringValue = content.memory
        memory.isHidden = content.memory.isEmpty
        appsStatus.stringValue = content.appsStatus ?? ""
        appsStatus.isHidden = !content.apps.isEmpty || content.appsStatus == nil
        note.stringValue = content.note
        for (index, parts) in appRows.enumerated() {
            let app = index < content.apps.count ? content.apps[index] : nil
            parts.row.isHidden = app == nil
            parts.value.stringValue = app?.value ?? ""
            parts.label.show(app.map { ($0.name, $0.mark, $0.icon) }, room: nameRoom)
        }
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow() { footer.refreshUpdateRow(actions.updates()) }

    // MARK: - Building

    private func build(version: String) {
        icon.setAccessibilityIdentifier("gpu.popover.icon")
        icon.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        chip.lineBreakMode = .byTruncatingMiddle
        chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titles = PopoverParts.column([caption, chip], spacing: 1)
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        percent.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        percent.alignment = .right
        percent.setContentHuggingPriority(.required, for: .horizontal)
        percent.setContentCompressionResistancePriority(.required, for: .horizontal)
        word.alignment = .right
        word.setContentCompressionResistancePriority(.required, for: .horizontal)
        let reading = PopoverParts.column([percent, word], spacing: 0)
        reading.alignment = .trailing
        reading.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = PopoverParts.row([icon, titles, spacer, reading], spacing: 8)
        header.alignment = .centerY
        chart.setAccessibilityIdentifier("gpu.popover.chart")
        chart.minutes = GPUPopoverContent.chartMinutes
        chart.scale = 0...100
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 52).isActive = true

        for index in 0..<3 {
            let name = PopoverParts.label("", id: "gpu.popover.bars.\(index).name", size: 13)
            name.translatesAutoresizingMaskIntoConstraints = false
            name.widthAnchor.constraint(equalToConstant: 72).isActive = true
            let bar = PopoverParts.BarView()
            bar.setAccessibilityIdentifier("gpu.popover.bars.\(index).bar")
            bar.color = .systemBlue
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.heightAnchor.constraint(equalToConstant: 6).isActive = true
            bar.setContentHuggingPriority(.init(1), for: .horizontal)
            let value = PopoverParts.label("", id: "gpu.popover.bars.\(index).value", size: 13)
            value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: 44).isActive = true
            // A hidden bar keeps its place, so the values stay in one column.
            let slot = NSView()
            slot.translatesAutoresizingMaskIntoConstraints = false
            slot.setContentHuggingPriority(.init(1), for: .horizontal)
            slot.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: slot.leadingAnchor), bar.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
                bar.centerYAnchor.constraint(equalTo: slot.centerYAnchor), slot.heightAnchor.constraint(equalToConstant: 16)])
            let row = PopoverParts.row([name, slot, value], spacing: 8)
            row.alignment = .centerY
            bars.append((name, bar, value))
            barRows.append(row)
        }
        let barGrid = PopoverParts.column(barRows + [memory], spacing: 4)

        for index in 0..<GPUPopoverContent.appLimit {
            let label = PopoverParts.AppLabel(id: "gpu.popover.apps.\(index)")
            let badge = PopoverParts.BadgeView(id: "gpu.popover.apps.\(index).badge")
            badge.label.stringValue = "Metal"
            badge.color = .systemBlue
            let value = PopoverParts.label("", id: "gpu.popover.apps.\(index).value", size: 11, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: Self.valueWidth).isActive = true
            let row = PopoverParts.row([label.icon, label.stack, badge, value], spacing: 8)
            row.alignment = .centerY
            appRows.append((row, label, badge, value))
        }
        // The row less its icon, "Metal" badge, value and gaps.
        nameRoom = Self.width - 24 - 16 - (appRows.first?.badge.fittingSize.width ?? 0) - Self.valueWidth - 3 * 8
        let apps = PopoverParts.column([appsTitle, appsStatus] + appRows.map(\.row) + [note], spacing: 4)

        let summaryStack = PopoverParts.column([header, chart, PopoverParts.separator(), barGrid, PopoverParts.separator(), apps], spacing: 8)
        summary.setAccessibilityIdentifier("gpu.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open the Overview")
        summary.onClick = { [weak self] in self?.openOverview() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])

        // Haris has no GPU page; the Overview holds the GPU card.
        footer = PopoverFooter(prefix: "gpu.popover", openTitle: "Open Overview", openSymbol: "macwindow", version: version)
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
        for view in [header, chart, barGrid, apps] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints += barRows.map { $0.widthAnchor.constraint(equalTo: barGrid.widthAnchor) }
        constraints += appRows.map { $0.row.widthAnchor.constraint(equalTo: apps.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    private func openOverview() { dismiss(); actions.openPage(.overview) }
}

/// Binds the GPU popover to the shared runtime and the apps sampler while it is open: the GPU
/// reading the item already takes, the live usage history and the busiest GPU apps. Closing
/// stops all of them.
final class GPUPopoverController: ModulePopover {
    let view: GPUPopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let commands: () -> (any TopbarCommands)?
    private let apps: GPUAppsSampling?
    /// Names a row by pid and kernel name (B7).
    let identify: (Int32, String) -> ProcessIdentity
    /// Asks `identify` once per process per sample.
    private let names: PopoverParts.PIDIdentities
    /// Tells the resolver which pids the list shows now.
    let showing: (Set<Int32>) -> Void
    private var token: UInt64?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0
    /// The apps sampler's latest result; nil before its first one.
    private var appsSample: GPUAppsSample?

    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         apps: GPUAppsSampling? = nil, actions: PopoverActions = PopoverActions(), version: String = "",
         identify: @escaping (Int32, String) -> ProcessIdentity = PopoverParts.rawIdentity(pid:name:),
         showing: @escaping (Set<Int32>) -> Void = { _ in }) {
        self.identify = identify
        self.showing = showing
        names = PopoverParts.PIDIdentities(identify)
        self.runtime = runtime
        self.commands = commands
        self.apps = apps
        view = GPUPopoverView(version: version)
        view.actions = actions
        view.dismiss = { [weak self] in self?.dismiss() }
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the popover drops them at once.
        if let token = runtime.subscribe(category: .gpu, receiveInvalidations: true, receive: { [weak self] _ in
            guard let self, self.attached, self.generation == current else { return }
            self.render()
        }) {
            self.token = token
            // A read already running for the item also reaches the popover.
            runtime.joinInFlight(token)
        }
        // The GPU clients are read only while open.
        apps?.start { [weak self] sample in
            guard let self, self.attached, self.generation == current else { return }
            self.appsSample = sample
            self.names.reset()
            // The resolver keeps the paths of the pids this sample names, and forgets the rest.
            if case .rates(let rates) = sample { self.showing(Set(rates.map(\.pid))) } else { self.showing([]) }
            self.render()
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
        apps?.stop()
        appsSample = nil
        names.reset()
        showing([])
        if let token { runtime.unsubscribe(token) }
        token = nil
    }

    /// Reads the runtime's current frames and history each time, so they are up to date.
    private func render() {
        let frames = token.map(runtime.frames(for:)) ?? []
        let now = runtime.now
        let history = MetricCatalog.standard.resolve("gpu.usage").map {
            runtime.history.observations(for: $0, window: .fiveMinutes, now: now)
        } ?? []
        let unit = commands()?.snapshot.byteUnits.memory ?? .binary
        view.render(GPUPopoverContent.make(gpu: frames, history: history, now: now, unit: unit, apps: appsSample,
                                           identify: names.identity))
    }
}

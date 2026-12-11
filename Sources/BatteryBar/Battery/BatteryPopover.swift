import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// A drawn panel a menu-bar item shows on a left click instead of its menu (1.2).
protocol ModulePopover: AnyObject {
    var contentView: NSView { get }
    /// Closes the popover; set by the item that shows it.
    var dismiss: () -> Void { get set }
    /// Starts the readings the panel shows; called just before it appears.
    func attach()
    /// Stops them; called once it has closed.
    func detach()
}

/// How an item shows its popover and, on a right-click, its menu; tests inject their own.
struct StatusPopoverHost {
    var show: (NSView) -> Void = { _ in }
    var close: () -> Void = {}
    var showMenu: (NSMenu) -> Void = { _ in }
}

/// Shows an item's popover under its button, and its menu on a right-click.
final class StatusPopoverPresenter: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private weak var item: NSStatusItem?
    /// The popover closed, by a click elsewhere or by `close()`.
    var didClose: () -> Void = {}

    init(item: NSStatusItem) {
        self.item = item
        super.init()
        popover.behavior = .transient
        popover.delegate = self
    }

    var host: StatusPopoverHost {
        StatusPopoverHost(show: { [weak self] in self?.show($0) }, close: { [weak self] in self?.popover.close() },
                          showMenu: { [weak self] in self?.showMenu($0) })
    }

    private func show(_ view: NSView) {
        guard let button = item?.button else { return }
        let controller = NSViewController()
        controller.view = view
        view.layoutSubtreeIfNeeded()
        popover.contentViewController = controller
        popover.contentSize = view.fittingSize
        // An accessory app must be active for its popover to take clicks and close on one elsewhere.
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    /// The item's menu, opened the way a menu item opens it.
    private func showMenu(_ menu: NSMenu) {
        guard let item, let button = item.button else { return }
        item.menu = menu
        button.performClick(nil)
        item.menu = nil
    }

    func popoverDidClose(_ notification: Notification) { didClose() }
}

/// What the battery popover shows, as text, from accepted readings only.
/// Missing values are left out; nothing is estimated here.
struct BatteryPopoverContent: Equatable {
    enum Tone: Equatable { case good, low, critical, charging, unknown }
    struct App: Equatable {
        var name: String
        var value: String
        /// Share of the busiest app's CPU, for the bar.
        var fraction: Double
        /// The row's group key (B7).
        var key = ""
        /// "System", "Tool" or nil.
        var mark: String? = nil
        var icon: NSImage? = nil
    }
    typealias ChartPoint = PopoverChartPoint
    var noBattery = false
    var percent = "–"
    var state = ""
    var tone = Tone.unknown
    var time = ""
    var power = ""
    var chart: [ChartPoint] = []
    var apps: [App] = []
    var health = ""

    static let chartMinutes: Double = 120

    static func make(battery: [MonitoringDelivery], sensors: [MonitoringDelivery], processes: [MonitoringDelivery],
                     history: [ReportPoint], now: Date, unit: TemperatureUnit,
                     identify: (ProcessRecord) -> ProcessIdentity = PopoverParts.rawIdentity) -> BatteryPopoverContent {
        var content = BatteryPopoverContent()
        let charge = ModuleDisplay.detail(.batteryCharge, in: battery), health = ModuleDisplay.detail(.batteryHealth, in: battery)
        if case .batteryCharge(let detail)? = charge.value {
            content.noBattery = detail.presence == .absent
            content.percent = detail.chargePercent.map { Fmt.percent($0.value) } ?? "–"
            content.state = state(detail)
            if charge.stale { content.state = content.state.isEmpty ? "Out of date" : content.state + " · out of date" }
            content.tone = tone(detail)
            content.time = time(detail.timeRemaining)
            content.power = power(detail)
        }
        var parts: [String] = []
        if case .batteryHealth(let detail)? = health.value {
            // macOS's figure is its maximum capacity; only Haris's own figure is called an estimate.
            if let capacity = detail.capacityEstimateText {
                parts.append(detail.capacitySource == .estimate ? "\(capacity) raw capacity estimate" : "Maximum capacity \(capacity)")
            }
            if let cycles = detail.cycles { parts.append("\(cycles) cycles") }
        }
        if case .sensors(let detail)? = ModuleDisplay.detail(.sensors, in: sensors).value, let battery = detail.battery {
            parts.append(Fmt.temperature(battery.value, unit: unit))
        }
        content.health = parts.joined(separator: " · ")
        if case .processes(let detail)? = ModuleDisplay.detail(.processes, in: processes).value {
            content.apps = apps(detail.records, identify: identify)
        }
        content.chart = chart(history, now: now)
        return content
    }

    /// Only what macOS reports: a connected charger alone says nothing about charging.
    private static func state(_ detail: BatteryChargeDetail) -> String {
        if detail.charging == true { return "Charging" }
        switch detail.powerSource {
        case .battery?: return "On battery"
        case .adapter?: return detail.chargePercent.map { $0.value >= 100 } == true ? "Battery full" : "Plugged in"
        case nil: return ""
        }
    }

    private static func tone(_ detail: BatteryChargeDetail) -> Tone {
        if detail.charging == true { return .charging }
        guard let percent = detail.chargePercent?.value else { return .unknown }
        return percent <= 10 ? .critical : percent <= 20 ? .low : .good
    }

    /// Only macOS's own estimate.
    private static func time(_ estimate: BatteryTimeEstimate?) -> String {
        guard let estimate else { return "" }
        guard let minutes = estimate.minutes else { return "Calculating…" }
        let length = minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h " + String(format: "%02d min", minutes % 60)
        return length + (estimate.direction == .untilFull ? " to full" : " left")
    }

    private static func power(_ detail: BatteryChargeDetail) -> String {
        let live = detail.livePowerWatts?.value
        if detail.charging == true, let watts = live, watts > 0 {
            return String(format: "+%.1f W into battery", watts) + (detail.adapterWatts.map { " · \($0) W adapter" } ?? "")
        }
        if detail.powerSource == .adapter { return detail.adapterWatts.map { "On \($0) W adapter" } ?? "On power adapter" }
        if let watts = live, watts < 0 { return String(format: "%.1f W drawing from battery", -watts) }
        return ""
    }

    /// The three busiest processes; CPU % is of one core, one decimal under 10 %.
    private static func apps(_ records: [ProcessRecord], identify: (ProcessRecord) -> ProcessIdentity) -> [App] {
        let named = records.compactMap { record in
            PopoverParts.shown(record, identify).map { ($0, max(0, record.cpuPercent.value)) }
        }
        let top = named.sorted { $0.1 > $1.1 }.prefix(3)
        let busiest = top.first?.1 ?? 0
        return top.map { row, cpu in
            App(name: row.name, value: PopoverParts.cpuText(cpu), fraction: busiest > 0 ? cpu / busiest : 0, key: row.key,
                mark: row.mark, icon: row.icon)
        }
    }

    /// The saved Reports points of the last 2 hours, oldest first, broken where the
    /// Reports page breaks its lines: a missing charge, a restart or wake, or a gap.
    private static func chart(_ history: [ReportPoint], now: Date) -> [ChartPoint] {
        let recent = history.filter {
            let minutesAgo = now.timeIntervalSince($0.at) / 60
            return minutesAgo >= 0 && minutesAgo <= chartMinutes
        }.sorted { $0.at < $1.at }
        let segments = ReportsModel.segments(recent) { point in point.charge.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil } }
        return segments.enumerated().flatMap { index, samples in
            samples.map { ChartPoint(minutesAgo: now.timeIntervalSince($0.at) / 60, percent: $0.value, segment: index) }
        }
    }
}

/// What the popover's rows do.
struct BatteryPopoverActions {
    var openBattery: () -> Void = {}
    var openSettings: () -> Void = {}
    var quit: () -> Void = {}
    var updates: () -> (any AppUpdates)? = { nil }
}

typealias BatteryChargeChartView = PopoverChartView

/// The battery popover in the approved layout (Mac Performance Monitor's, with honest
/// labels): header, charge chart, power line, busiest apps, a small line, then actions.
final class BatteryPopoverView: NSView {
    typealias ClickArea = PopoverParts.ClickArea
    typealias BarView = PopoverParts.BarView
    var actions = BatteryPopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 340
    private static let barWidth: CGFloat = 60, valueWidth: CGFloat = 40
    /// What an app row's name and badge share: the row less its icon, bar, value and gaps.
    static let nameRoom = width - 24 - 16 - barWidth - valueWidth - 3 * 8
    private let summary = ClickArea()
    private let none = PopoverParts.label("This Mac has no battery.", id: "battery.popover.none", size: 13, color: .secondaryLabelColor)
    private let icon = NSImageView()
    private let percent = PopoverParts.label("", id: "battery.popover.percent", size: 22, weight: .semibold)
    private let state = PopoverParts.label("", id: "battery.popover.state", size: 13, weight: .medium)
    private let time = PopoverParts.label("", id: "battery.popover.time", size: 11, color: .secondaryLabelColor)
    private let chart = PopoverChartView()
    private let caption = PopoverParts.label("Last 2 hours", id: "battery.popover.chart.caption", size: 11, color: .secondaryLabelColor)
    private let powerRow = NSStackView()
    private let power = PopoverParts.label("", id: "battery.popover.power", size: 13)
    private let appsTitle = PopoverParts.label("Using the most CPU", id: "battery.popover.apps.title", size: 11, color: .secondaryLabelColor)
    private let appsEmpty = PopoverParts.label("Measuring…", id: "battery.popover.apps.empty", size: 13, color: .secondaryLabelColor)
    private var appRows: [(row: NSStackView, label: PopoverParts.AppLabel, bar: BarView, value: NSTextField)] = []
    private let health = PopoverParts.label("", id: "battery.popover.health", size: 11, color: .secondaryLabelColor)
    private var batteryParts: [NSView] = []
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 400))
        setAccessibilityIdentifier("battery.popover.root")
        build(version: version)
        render(BatteryPopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    func render(_ content: BatteryPopoverContent) {
        none.isHidden = !content.noBattery
        batteryParts.forEach { $0.isHidden = content.noBattery }
        percent.stringValue = content.percent
        state.stringValue = content.state
        state.textColor = Self.color(content.tone)
        time.stringValue = content.time
        icon.image = NSImage(systemSymbolName: Self.symbol(content), accessibilityDescription: nil)
        icon.contentTintColor = Self.color(content.tone)
        chart.points = content.chart
        chart.color = content.tone == .charging ? .systemBlue : .systemGreen
        power.stringValue = content.power
        powerRow.isHidden = content.noBattery || content.power.isEmpty
        appsEmpty.isHidden = content.noBattery || !content.apps.isEmpty
        for (index, parts) in appRows.enumerated() {
            let app = index < content.apps.count ? content.apps[index] : nil
            parts.row.isHidden = content.noBattery || app == nil
            parts.label.show(app.map { ($0.name, $0.mark, $0.icon) }, room: Self.nameRoom)
            parts.value.stringValue = app?.value ?? ""
            parts.bar.fraction = app?.fraction ?? 0
        }
        health.stringValue = content.health
        health.isHidden = content.noBattery || content.health.isEmpty
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow() { footer.refreshUpdateRow(actions.updates()) }

    // MARK: - Building

    private func build(version: String) {
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        percent.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        time.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        time.alignment = .right
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = PopoverParts.row([icon, percent, state, spacer, time], spacing: 8)
        header.alignment = .firstBaseline
        percent.setContentHuggingPriority(.required, for: .horizontal)
        chart.setAccessibilityIdentifier("battery.popover.chart")
        chart.minutes = BatteryPopoverContent.chartMinutes
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let bolt = NSImageView(image: NSImage(systemSymbolName: "bolt", accessibilityDescription: nil) ?? NSImage())
        bolt.contentTintColor = .secondaryLabelColor
        powerRow.setViews([bolt, power], in: .leading)
        powerRow.spacing = 8

        for index in 0..<3 {
            let label = PopoverParts.AppLabel(id: "battery.popover.app.\(index)")
            let bar = BarView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: Self.barWidth).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 5).isActive = true
            let value = PopoverParts.label("", id: "battery.popover.app.\(index).value", size: 11, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: Self.valueWidth).isActive = true
            let row = PopoverParts.row([label.icon, label.stack, bar, value], spacing: 8)
            row.alignment = .centerY
            appRows.append((row, label, bar, value))
        }
        let apps = PopoverParts.column([appsTitle, appsEmpty] + appRows.map(\.row), spacing: 4)

        let summaryStack = PopoverParts.column([header, chart, caption, PopoverParts.separator(), powerRow, PopoverParts.separator(), apps], spacing: 8)
        summary.setAccessibilityIdentifier("battery.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open the Battery page")
        summary.onClick = { [weak self] in self?.openBattery() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])
        let healthSeparator = PopoverParts.separator()
        batteryParts = [summary, healthSeparator]

        footer = PopoverFooter(prefix: "battery.popover", openTitle: "Open Battery", openSymbol: "battery.75percent", version: version)
        footer.onOpen = { [weak self] in self?.openBattery() }
        footer.onSettings = { [weak self] in self?.dismiss(); self?.actions.openSettings() }
        footer.onUpdates = { [weak self] in self?.dismiss(); self?.actions.updates()?.checkNow() }
        footer.onQuit = { [weak self] in self?.dismiss(); self?.actions.quit() }

        let content = PopoverParts.column([none, summary, healthSeparator, health, PopoverParts.separator(), footer.stack], spacing: 8)
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 10, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        var constraints = [
            widthAnchor.constraint(equalToConstant: Self.width),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor)]
        for view in [none, summary, healthSeparator, health, footer.stack] {
            constraints.append(view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24))
        }
        for view in [header, chart, caption, powerRow, apps] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints += appRows.map { $0.row.widthAnchor.constraint(equalTo: apps.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    private func openBattery() { dismiss(); actions.openBattery() }

    private static func color(_ tone: BatteryPopoverContent.Tone) -> NSColor {
        switch tone {
        case .good: return .systemGreen
        case .low: return .systemOrange
        case .critical: return .systemRed
        case .charging: return .systemBlue
        case .unknown: return .secondaryLabelColor
        }
    }

    private static func symbol(_ content: BatteryPopoverContent) -> String {
        if content.tone == .charging { return "battery.100percent.bolt" }
        guard let value = Double(content.percent.dropLast()) else { return "battery.0percent" }
        return value > 87 ? "battery.100percent" : value > 62 ? "battery.75percent" : value > 37 ? "battery.50percent"
            : value > 12 ? "battery.25percent" : "battery.0percent"
    }
}

/// Binds the battery popover to the shared runtime while it is open: battery and
/// sensor readings, the shared process list, the saved charge history and the
/// temperature unit. It never starts a reader of its own; closing stops every read, but
/// keeps the last process list for a quick reopen (#531).
final class BatteryPopoverController: ModulePopover {
    typealias Ticker = BatteryPageController.Ticker
    let view: BatteryPopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let commands: () -> (any TopbarCommands)?
    private let history: () -> [ReportPoint]
    private let now: () -> Date
    private let startTicker: Ticker
    private let identify: (ProcessRecord) -> ProcessIdentity
    private var tokens: [ModuleCategory: UInt64] = [:]
    private var unit = TemperatureUnit.celsius
    private var bound: (any TopbarCommands)?
    private var observer: UInt64?
    private var stopTicker: (() -> Void)?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0
    private var kept = KeptProcessList()

    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         history: @escaping () -> [ReportPoint] = { [] }, now: @escaping () -> Date = Date.init,
         actions: BatteryPopoverActions = BatteryPopoverActions(), version: String = "",
         identify: @escaping (ProcessRecord) -> ProcessIdentity = PopoverParts.rawIdentity,
         startTicker: @escaping Ticker = { seconds, tick in
             let timer = Timer(timeInterval: seconds, repeats: true) { _ in tick() }
             timer.tolerance = 0.5
             RunLoop.main.add(timer, forMode: .common)
             return { timer.invalidate() }
         }) {
        self.runtime = runtime
        self.commands = commands
        self.history = history
        self.now = now
        self.startTicker = startTicker
        self.identify = identify
        view = BatteryPopoverView(version: version)
        view.actions = actions
        view.dismiss = { [weak self] in self?.dismiss() }
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        if let owner = commands() {
            bound = owner
            unit = owner.snapshot.temperatureUnit
            observer = owner.observe { [weak self] _, snapshot in
                guard let self, self.attached, self.generation == current, self.unit != snapshot.temperatureUnit else { return }
                self.unit = snapshot.temperatureUnit
                self.render()
            }
        }
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the popover drops them at once.
        let receive: ([MonitoringDelivery]) -> Void = { [weak self] _ in
            guard let self, self.attached, self.generation == current else { return }
            self.render()
        }
        for category in [ModuleCategory.battery, .sensors] {
            guard let token = runtime.subscribe(category: category, receiveInvalidations: true, receive: receive) else { continue }
            tokens[category] = token
            // A read already running for another consumer also reaches the popover; no new read starts.
            runtime.joinInFlight(token)
        }
        // Only the shared process list, never the CPU reading itself.
        if let token = runtime.subscribe(category: .cpu, sources: [], receiveInvalidations: true, receive: receive) {
            tokens[.cpu] = token
            runtime.setMenuOpen(token, open: true)
        }
        stopTicker = startTicker(BatteryPageController.liveInterval) { [weak self] in
            guard let self, self.attached, self.generation == current else { return }
            self.runtime.readSoon(.batteryCharge)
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
        if let observer { bound?.removeObserver(observer) }
        observer = nil; bound = nil
        if let updatesObserver { updates?.removeObserver(updatesObserver) }
        updatesObserver = nil; updates = nil
        stopTicker?(); stopTicker = nil
        if let token = tokens[.cpu] { runtime.setMenuOpen(token, open: false) }
        for token in tokens.values { runtime.unsubscribe(token) }
        tokens = [:]
    }

    /// Reads the runtime's current frames each time, so their age is up to date.
    private func render() {
        let frames = { (category: ModuleCategory) in self.tokens[category].map(self.runtime.frames(for:)) ?? [] }
        let processes = kept.frames(frames(.cpu), runtime: runtime)
        view.render(BatteryPopoverContent.make(battery: frames(.battery), sensors: frames(.sensors), processes: processes,
                                               history: history(), now: now(), unit: unit, identify: identify))
    }
}

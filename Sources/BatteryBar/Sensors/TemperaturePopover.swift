import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// macOS's thermal state, injected so tests never read the Mac's own (1.2 temperature popover).
protocol ThermalStateSource: AnyObject {
    var state: ProcessInfo.ThermalState { get }
}

/// The live thermal state, through the public `ProcessInfo` API.
final class LiveThermalState: ThermalStateSource {
    /// Posted when macOS's thermal state changes.
    static let changeNotification = ProcessInfo.thermalStateDidChangeNotification
    var state: ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }
}

/// What the temperature popover shows, as text, from accepted readings only (1.2, Issue #362).
/// Missing values are left out or say why; nothing is estimated here.
struct TemperaturePopoverContent: Equatable {
    /// macOS's thermal state, as the header and the Thermal pressure row name it.
    enum Pressure: Equatable {
        case nominal, fair, serious, critical
        init(_ state: ProcessInfo.ThermalState) {
            switch state {
            case .nominal: self = .nominal
            case .fair: self = .fair
            case .serious: self = .serious
            case .critical: self = .critical
            @unknown default: self = .nominal
            }
        }
        var word: String {
            switch self {
            case .nominal: return "Nominal"
            case .fair: return "Fair"
            case .serious: return "Serious"
            case .critical: return "Critical"
            }
        }
        /// macOS slows the Mac down at Serious and Critical.
        var isThrottling: Bool { self == .serious || self == .critical }
    }
    struct Fan: Equatable {
        var name: String
        var value: String
        /// rpm / maximum; nil without a maximum.
        var fraction: Double?
    }
    struct Row: Equatable {
        var name: String
        var value: String
    }
    var caption = "CPU (hottest)"
    /// The thermal state word, or why there is no reading.
    var state = ""
    /// nil when there is no sensors reading.
    var pressure: Pressure?
    var temperature = "–"
    /// Each point's `percent` is degrees Celsius.
    var chart: [PopoverChartPoint] = []
    /// In Celsius.
    var axis: ClosedRange<Double> = 20...60
    /// Bottom, middle and top, in the owner's unit.
    var axisLabels: [String] = []
    var rows: [Row] = []
    var fans: [Fan] = []
    var pressureRow = ""

    static let chartMinutes: Double = 5
    /// The chart's axis starts here, in degrees Celsius.
    static let axisBottom: Double = 20

    /// The chart's top in degrees Celsius: at least 60, and 10 above the peak rounded up to ten.
    static func axisTop(peak: Double?) -> Double {
        guard let peak, peak.isFinite else { return 60 }
        return max(60, (peak / 10).rounded(.up) * 10 + 10)
    }

    static func make(sensors frames: [MonitoringDelivery], history: [HistoryObservation], now: Double,
                     unit: TemperatureUnit, thermal: ProcessInfo.ThermalState) -> TemperaturePopoverContent {
        var content = TemperaturePopoverContent()
        let current = Pressure(thermal)
        content.pressureRow = current.word
        let reading = ModuleDisplay.detail(.sensors, in: frames)
        if case .sensors(let detail)? = reading.value {
            // The fans are read apart from the temperature sensors, so they show either way.
            content.fans = detail.fans.enumerated().map { fan(index: $0.offset, $0.element) }
            let outOfDate = reading.stale ? " · out of date" : ""
            if detail.hidCapability == .unavailable {
                content.state = "Sensors not available" + outOfDate
            } else {
                content.pressure = current
                content.state = (current.isThrottling ? "Throttling (\(current.word))" : current.word) + outOfDate
                content.temperature = Fmt.temperature(detail.cpuMaximum?.value, unit: unit)
                content.rows = [("CPU (average)", detail.cpuAverage), ("SSD", detail.ssd), ("Battery", detail.battery)].compactMap { name, value in
                    value.map { Row(name: name, value: Fmt.temperature($0.value, unit: unit)) }
                }
            }
        } else {
            content.state = PopoverParts.waitingText(reading.sample)
        }
        content.chart = PopoverParts.chart(history, now: now, minutes: chartMinutes, clamp: nil)
        content.axis = axisBottom...axisTop(peak: content.chart.map(\.percent).max())
        let middle = (content.axis.lowerBound + content.axis.upperBound) / 2
        content.axisLabels = [content.axis.lowerBound, middle, content.axis.upperBound].map { celsius in
            unit.value(fromCelsius: celsius).flatMap { Int(safely: $0) }.map { "\($0)°" } ?? "–"
        }
        return content
    }

    /// "1,200 / 5,000 rpm" with a bar of rpm / maximum; "Off" at 0 rpm (an empty bar with a
    /// maximum); "2,346 rpm" and no bar without a maximum.
    private static func fan(index: Int, _ record: FanRecord) -> Fan {
        let rpm = Int(safely: record.rpm.value) ?? 0
        let maximum = record.maximum.flatMap { Int(safely: $0.value) }.flatMap { $0 > 0 ? $0 : nil }
        let fraction = maximum.map { rpm == 0 ? 0 : record.rpm.value / Double($0) }
        let value: String
        if rpm == 0 { value = "Off" }
        else if let maximum { value = "\(grouped(rpm)) / \(grouped(maximum)) rpm" }
        else { value = "\(grouped(rpm)) rpm" }
        return Fan(name: "Fan \(index + 1)", value: value, fraction: fraction)
    }

    /// Whole numbers with a comma every three digits, whatever the Mac's locale.
    private static func grouped(_ value: Int) -> String {
        let digits = String(value.magnitude)
        var out = ""
        for (offset, digit) in digits.enumerated() {
            if offset > 0, (digits.count - offset) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return value < 0 ? "-" + out : out
    }
}

/// The temperature popover in the approved layout (Mac Performance Monitor's): the hottest CPU
/// sensor with macOS's thermal state, its chart from 20 °C, the other sensors, the fans and the
/// thermal pressure, then actions.
final class TemperaturePopoverView: NSView {
    var actions = PopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 380
    /// The most fans a sensors reading holds.
    static let fanLimit = 9
    private let summary = PopoverParts.ClickArea()
    private let icon = NSImageView()
    private let caption = PopoverParts.label("CPU (hottest)", id: "temperature.popover.caption", size: 11, color: .secondaryLabelColor)
    private let state = PopoverParts.label("", id: "temperature.popover.state", size: 13, weight: .medium)
    private let temperature = PopoverParts.label("–", id: "temperature.popover.temperature", size: 22, weight: .semibold)
    private let chart = PopoverChartView()
    private let pressureValue = PopoverParts.label("", id: "temperature.popover.pressure.value", size: 13)
    private var rows: [(row: NSStackView, name: NSTextField, value: NSTextField)] = []
    /// `width` holds every fan value at the widest shown one, so all the bars share one left edge.
    private var fans: [(row: NSStackView, name: NSTextField, value: NSTextField, bar: PopoverParts.BarView, width: NSLayoutConstraint)] = []
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 440))
        setAccessibilityIdentifier("temperature.popover.root")
        build(version: version)
        render(TemperaturePopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    static func color(_ pressure: TemperaturePopoverContent.Pressure?) -> NSColor {
        switch pressure {
        case .nominal?: return .systemGreen
        case .fair?: return .systemYellow
        case .serious?: return .systemOrange
        case .critical?: return .systemRed
        case nil: return .secondaryLabelColor
        }
    }

    func render(_ content: TemperaturePopoverContent) {
        let color = Self.color(content.pressure)
        icon.contentTintColor = color
        caption.stringValue = content.caption
        state.stringValue = content.state
        state.textColor = color
        temperature.stringValue = content.temperature
        temperature.textColor = color
        chart.points = content.chart
        chart.scale = content.axis
        chart.tickLabels = content.axisLabels.isEmpty ? nil : content.axisLabels
        chart.color = color
        for (index, parts) in rows.enumerated() {
            let row = index < content.rows.count ? content.rows[index] : nil
            parts.row.isHidden = row == nil
            parts.name.stringValue = row?.name ?? ""
            parts.value.stringValue = row?.value ?? ""
        }
        for (index, parts) in fans.enumerated() {
            let fan = index < content.fans.count ? content.fans[index] : nil
            parts.row.isHidden = fan == nil
            parts.name.stringValue = fan?.name ?? ""
            parts.value.stringValue = fan?.value ?? ""
            parts.bar.fraction = fan?.fraction ?? 0
            parts.bar.isHidden = fan?.fraction == nil
        }
        // Hidden fans hold no text, so the widest is a shown one's; taking all keeps each label at least its own width.
        let widest = fans.map { ceil($0.value.intrinsicContentSize.width) }.max() ?? 0
        for parts in fans { parts.width.constant = widest }
        pressureValue.stringValue = content.pressureRow
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow() { footer.refreshUpdateRow(actions.updates()) }

    // MARK: - Building

    private func build(version: String) {
        icon.setAccessibilityIdentifier("temperature.popover.icon")
        icon.image = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        temperature.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        temperature.alignment = .right
        temperature.setContentHuggingPriority(.required, for: .horizontal)
        temperature.setContentCompressionResistancePriority(.required, for: .horizontal)
        state.lineBreakMode = .byTruncatingTail
        state.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titles = PopoverParts.column([caption, state], spacing: 1)
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = PopoverParts.row([icon, titles, spacer, temperature], spacing: 8)
        header.alignment = .centerY
        chart.setAccessibilityIdentifier("temperature.popover.chart")
        chart.minutes = TemperaturePopoverContent.chartMinutes
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 52).isActive = true

        func pair(_ name: NSTextField, _ value: NSTextField) {
            name.lineBreakMode = .byTruncatingTail
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.setContentHuggingPriority(.init(1), for: .horizontal)
            value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            value.alignment = .right
            value.setContentHuggingPriority(.required, for: .horizontal)
            value.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for index in 0..<3 {
            let name = PopoverParts.label("", id: "temperature.popover.rows.\(index).name", size: 13)
            let value = PopoverParts.label("", id: "temperature.popover.rows.\(index).value", size: 13)
            pair(name, value)
            let row = PopoverParts.row([name, value], spacing: 8)
            row.alignment = .firstBaseline
            rows.append((row, name, value))
        }
        for index in 0..<Self.fanLimit {
            let name = PopoverParts.label("", id: "temperature.popover.fans.\(index).name", size: 13)
            let value = PopoverParts.label("", id: "temperature.popover.fans.\(index).value", size: 13)
            pair(name, value)
            // Its width is set to the widest fan value in `render`, so it no longer hugs its own text.
            value.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            value.translatesAutoresizingMaskIntoConstraints = false
            let width = value.widthAnchor.constraint(equalToConstant: 0)
            width.isActive = true
            let bar = PopoverParts.BarView()
            bar.setAccessibilityIdentifier("temperature.popover.fans.\(index).bar")
            bar.color = .systemBlue
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 70).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 6).isActive = true
            let row = PopoverParts.row([name, bar, value], spacing: 8)
            row.alignment = .centerY
            fans.append((row, name, value, bar, width))
        }
        let pressureName = PopoverParts.label("Thermal pressure", id: "temperature.popover.pressure.name", size: 13)
        pair(pressureName, pressureValue)
        let pressure = PopoverParts.row([pressureName, pressureValue], spacing: 8)
        pressure.alignment = .firstBaseline
        let grid = PopoverParts.column(rows.map(\.row) + fans.map(\.row) + [pressure], spacing: 4)

        let summaryStack = PopoverParts.column([header, chart, PopoverParts.separator(), grid], spacing: 8)
        summary.setAccessibilityIdentifier("temperature.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open the Overview")
        summary.onClick = { [weak self] in self?.openOverview() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])

        // Haris has no Sensors page; the Overview holds the temperature card.
        footer = PopoverFooter(prefix: "temperature.popover", openTitle: "Open Overview", openSymbol: "macwindow", version: version)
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
        for view in [header, chart, grid] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints += (rows.map(\.row) + fans.map(\.row) + [pressure]).map { $0.widthAnchor.constraint(equalTo: grid.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    private func openOverview() { dismiss(); actions.openPage(.overview) }
}

/// Binds the temperature popover to the shared runtime and macOS's thermal state while it is
/// open: the sensors reading the item already takes, the live temperature history and each
/// thermal-state change. Closing stops all of them.
final class TemperaturePopoverController: ModulePopover {
    let view: TemperaturePopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let commands: () -> (any TopbarCommands)?
    private let thermal: ThermalStateSource
    private let notifications: NotificationCenter
    private var token: UInt64?
    private var thermalObserver: NSObjectProtocol?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0

    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         thermal: ThermalStateSource = LiveThermalState(), notifications: NotificationCenter = .default,
         actions: PopoverActions = PopoverActions(), version: String = "") {
        self.runtime = runtime
        self.commands = commands
        self.thermal = thermal
        self.notifications = notifications
        view = TemperaturePopoverView(version: version)
        view.actions = actions
        view.dismiss = { [weak self] in self?.dismiss() }
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        let refresh: () -> Void = { [weak self] in
            guard let self, self.attached, self.generation == current else { return }
            self.render()
        }
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the popover drops them at once.
        if let token = runtime.subscribe(category: .sensors, receiveInvalidations: true, receive: { _ in refresh() }) {
            self.token = token
            // A read already running for the item also reaches the popover.
            runtime.joinInFlight(token)
        }
        // A thermal-state change while open shows at once.
        thermalObserver = notifications.addObserver(forName: LiveThermalState.changeNotification, object: nil, queue: .main) { _ in
            refresh()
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
        if let thermalObserver { notifications.removeObserver(thermalObserver) }
        thermalObserver = nil
        if let token { runtime.unsubscribe(token) }
        token = nil
    }

    /// Reads the runtime's current frames, history and thermal state each time, so they are up to date.
    private func render() {
        let frames = token.map(runtime.frames(for:)) ?? []
        let now = runtime.now
        let history = MetricCatalog.standard.resolve("sensors.temperature").map {
            runtime.history.observations(for: $0, window: .fiveMinutes, now: now)
        } ?? []
        let unit = commands()?.snapshot.temperatureUnit ?? .celsius
        view.render(TemperaturePopoverContent.make(sensors: frames, history: history, now: now, unit: unit, thermal: thermal.state))
    }
}

import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What the network popover shows, as text, from accepted readings only (1.2, Issue #359).
/// Missing values are left out or say why; nothing is estimated here.
struct NetworkPopoverContent: Equatable {
    struct App: Equatable {
        var name: String
        var down: String
        var up: String
        /// Its in+out rate as a share of the busiest app's, 0–1.
        var fraction: Double
        /// The row's group key (B7).
        var key = ""
        /// "System", "Tool" or nil.
        var mark: String? = nil
        var icon: NSImage? = nil
    }
    var down = ""
    var up = ""
    /// Downloads above the midline, uploads below it, on one scale.
    var chart = PopoverMirroredChart()
    /// The chart's caption, naming the peak.
    var peak = ""
    /// True when a rate or the traffic detail is an old reading.
    var stale = false
    var interface = ""
    var ip = ""
    var since = ""
    var latency = ""
    var jitter = ""
    var loss = ""
    /// What the latency part says instead of its values: waiting, measuring or no router.
    var latencyStatus: String?
    var apps: [App] = []
    /// What the apps list says while it has no rows.
    var appsStatus: String?

    static let chartMinutes: Double = 5
    /// How many apps the list shows.
    static let appLimit = 3

    /// `history` holds the download and upload rate histories. `router` is the address
    /// being pinged (nil: none). `apps` is the apps sampler's latest result.
    static func make(network frames: [MonitoringDelivery], history: (down: [HistoryObservation], up: [HistoryObservation]),
                     now: Double, unit: NetworkUnit, latency: RouterLatencyWindow?, router: String?,
                     apps: NetworkAppsSample,
                     identify: (Int32, String) -> ProcessIdentity = PopoverParts.rawIdentity(pid:name:)) -> NetworkPopoverContent {
        var content = NetworkPopoverContent()
        let rates = ["network.download-rate", "network.upload-rate"].map { ModuleDisplay.metric($0, in: frames) }
        content.down = rateText(rates[0], unit: unit)
        content.up = rateText(rates[1], unit: unit)
        let traffic = ModuleDisplay.detail(.networkTraffic, in: frames)
        content.stale = traffic.stale || rates.contains(where: ModuleDisplay.isStale)
        // Downloads rise above the midline, uploads fall below it.
        content.chart = PopoverMirroredChart(up: history.down, down: history.up, now: now, minutes: chartMinutes)
        content.peak = "Last 5 minutes"
        if !(content.chart.up.isEmpty && content.chart.down.isEmpty) {
            content.peak += " · peak \(Fmt.rate(content.chart.peak, unit: unit))"
        }
        if content.stale { content.peak += " · out of date" }
        let interface = ModuleDisplay.detail(.networkInterface, in: frames)
        content.connection(interface)
        if case .networkTraffic(let detail)? = traffic.value {
            let total = { (bytes: UInt64?) in bytes.map { Fmt.bytes($0) } ?? "–" }
            content.since = "Since Haris opened ↓ \(total(detail.totalIn)) ↑ \(total(detail.totalOut))"
        }
        content.latency(latency, router: router, interface: interface)
        content.apps(apps, unit: unit, identify: identify)
        return content
    }

    /// A live or old rate in the chosen unit, otherwise why there is none.
    private static func rateText(_ sample: MetricSample?, unit: NetworkUnit) -> String {
        switch sample?.state {
        case .available(let value)?, .stale(let value)?: return Fmt.rate(value.value, unit: unit)
        case .unavailable?: return "Not available"
        default: return "Measuring…"
        }
    }

    /// macOS's name for the interface with its BSD name, and its IPv4 address. An old
    /// reading keeps its values and says so on this line.
    private mutating func connection(_ reading: ModuleDisplay.Detail) {
        guard case .networkInterface(let detail)? = reading.value else {
            interface = PopoverParts.waitingText(reading.sample)
            return
        }
        defer { if reading.stale { interface += " · out of date" } }
        let bsd = detail.bsdName.map(Fmt.sanitized) ?? ""
        guard !bsd.isEmpty else {
            interface = "Not connected"
            return
        }
        let display = detail.displayName.map(Fmt.sanitized) ?? ""
        interface = display.isEmpty ? bsd : "\(display) (\(bsd))"
        let address = detail.ipv4.map(Fmt.sanitized) ?? ""
        ip = address.isEmpty ? "–" : address
    }

    /// The window's values, or why there are none: no live interface reading, no IPv4
    /// router, or no result yet. Pings run only for a live interface reading.
    private mutating func latency(_ window: RouterLatencyWindow?, router: String?, interface: ModuleDisplay.Detail) {
        latency = "–"; jitter = "–"; loss = "–"
        guard interface.value != nil else {
            // Without an interface reading the router is not known.
            latencyStatus = PopoverParts.waitingText(interface.sample)
            return
        }
        guard !interface.stale else {
            latencyStatus = "Out of date"
            return
        }
        guard let router, LiveRouterLatencySampler.isIPv4(router) else {
            latencyStatus = "No router"
            return
        }
        guard let window, window.count > 0 else {
            latencyStatus = "Measuring…"
            return
        }
        let ms = { (value: Double?) in value.map { String(format: "%.1f ms", $0) } ?? "–" }
        latency = ms(window.latencyMs)
        jitter = ms(window.jitterMs)
        loss = window.lossPercent.flatMap { Int(safely: $0.rounded()) }.map { "\($0) %" } ?? "–"
    }

    /// The busiest apps by in+out, once an app's processes are one row (B7), each with a bar
    /// against the busiest one.
    private mutating func apps(_ sample: NetworkAppsSample, unit: NetworkUnit, identify: (Int32, String) -> ProcessIdentity) {
        let rates: [NetworkAppRate]
        switch sample {
        case .measuring:
            appsStatus = "Measuring…"
            return
        case .unavailable:
            appsStatus = "Not available"
            return
        case .rates(let delivered):
            rates = delivered
        }
        typealias Busy = (rate: NetworkAppRate, row: ProcessIdentity, total: Double)
        let moving: [Busy] = rates.compactMap { rate in
            let total = rate.downRate + rate.upRate
            return total > 0 && total.isFinite ? (rate, identify(rate.pid, rate.name), total) : nil
        }
        // Grouped before the cut, so two helpers of one app can outrank a single busier process.
        let grouped = ProcessGrouping.merge(moving, key: { $0.row.key }) { a, b -> Busy? in
            var rate = a.rate
            rate.downRate += b.rate.downRate
            rate.upRate += b.rate.upRate
            return (rate, a.row, a.total + b.total)
        }
        // Busiest first; ties keep nettop's order.
        let busy = grouped.enumerated().sorted { a, b in a.element.total != b.element.total ? a.element.total > b.element.total : a.offset < b.offset }
            .prefix(Self.appLimit).map(\.element)
        guard let busiest = busy.first?.total else {
            appsStatus = "No traffic"
            return
        }
        apps = busy.map { (item: Busy) -> App in
            App(name: PopoverParts.processName(item.row.name) ?? "–", down: Fmt.rate(item.rate.downRate, unit: unit),
                up: Fmt.rate(item.rate.upRate, unit: unit), fraction: item.total / busiest, key: item.row.key, mark: item.row.mark,
                icon: item.row.icon)
        }
    }
}

/// The network popover in the approved layout: rates with their mirrored chart, the
/// connection, latency to the router, the top network apps, then actions.
final class NetworkPopoverView: NSView {
    var actions = PopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 380
    private static let barWidth: CGFloat = 50, valueWidth: CGFloat = 130
    /// What an app row's name and badge share: the row less its icon, bar, value and gaps.
    static let nameRoom = width - 24 - 16 - barWidth - valueWidth - 3 * 8
    private let summary = PopoverParts.ClickArea()
    private let downTitle = PopoverParts.label("↓ Download", id: "network.popover.down.title", size: 11, weight: .medium, color: .systemBlue)
    private let upTitle = PopoverParts.label("↑ Upload", id: "network.popover.up.title", size: 11, weight: .medium, color: .systemPink)
    private let down = PopoverParts.label("Measuring…", id: "network.popover.down", size: 22, weight: .semibold, color: .systemBlue)
    private let up = PopoverParts.label("Measuring…", id: "network.popover.up", size: 22, weight: .semibold, color: .systemPink)
    private let chart = PopoverMirroredChartView()
    private let caption = PopoverParts.label("Last 5 minutes", id: "network.popover.chart.caption", size: 11, color: .secondaryLabelColor)
    private let interface = PopoverParts.label("", id: "network.popover.interface", size: 13)
    private let ip = PopoverParts.label("", id: "network.popover.ip", size: 11, color: .secondaryLabelColor)
    private let since = PopoverParts.label("", id: "network.popover.since", size: 11, color: .secondaryLabelColor)
    private let latencyTitle = PopoverParts.label("Latency to router", id: "network.popover.latency.title", size: 11, color: .secondaryLabelColor)
    private let latency = PopoverParts.label("–", id: "network.popover.latency", size: 13, weight: .medium)
    private let jitter = PopoverParts.label("–", id: "network.popover.jitter", size: 13, weight: .medium)
    private let loss = PopoverParts.label("–", id: "network.popover.loss", size: 13, weight: .medium)
    private var latencyValues: NSStackView!
    private let latencyStatus = PopoverParts.label("", id: "network.popover.latency.status", size: 13, color: .secondaryLabelColor)
    private let appsTitle = PopoverParts.label("Top network apps", id: "network.popover.apps.title", size: 11, color: .secondaryLabelColor)
    private let appsStatus = PopoverParts.label("", id: "network.popover.apps.status", size: 13, color: .secondaryLabelColor)
    private var appRows: [(row: NSStackView, label: PopoverParts.AppLabel, bar: PopoverParts.BarView, value: NSTextField)] = []
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 520))
        setAccessibilityIdentifier("network.popover.root")
        build(version: version)
        render(NetworkPopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    func render(_ content: NetworkPopoverContent) {
        down.stringValue = content.down
        up.stringValue = content.up
        chart.chart = content.chart
        caption.stringValue = content.peak
        interface.stringValue = content.interface
        ip.stringValue = content.ip
        ip.isHidden = content.ip.isEmpty
        since.stringValue = content.since
        since.isHidden = content.since.isEmpty
        latency.stringValue = content.latency
        jitter.stringValue = content.jitter
        loss.stringValue = content.loss
        latencyStatus.stringValue = content.latencyStatus ?? ""
        latencyStatus.isHidden = content.latencyStatus == nil
        latencyValues.isHidden = content.latencyStatus != nil
        appsStatus.stringValue = content.appsStatus ?? ""
        appsStatus.isHidden = !content.apps.isEmpty || content.appsStatus == nil
        for (index, parts) in appRows.enumerated() {
            let app = index < content.apps.count ? content.apps[index] : nil
            parts.row.isHidden = app == nil
            parts.label.show(app.map { ($0.name, $0.mark, $0.icon) }, room: Self.nameRoom)
            parts.value.stringValue = app.map { "↓ \($0.down) ↑ \($0.up)" } ?? ""
            parts.bar.fraction = app?.fraction ?? 0
        }
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow() { footer.refreshUpdateRow(actions.updates()) }

    // MARK: - Building

    private func build(version: String) {
        for rate in [down, up] { rate.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold) }
        up.alignment = .right
        upTitle.alignment = .right
        let downColumn = PopoverParts.column([downTitle, down], spacing: 2)
        let upColumn = PopoverParts.column([upTitle, up], spacing: 2)
        upColumn.alignment = .trailing
        let ratesSpacer = NSView()
        ratesSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let rates = PopoverParts.row([downColumn, ratesSpacer, upColumn], spacing: 8)
        rates.alignment = .top

        chart.setAccessibilityIdentifier("network.popover.chart")
        chart.minutes = NetworkPopoverContent.chartMinutes
        chart.upColor = .systemBlue
        chart.downColor = .systemPink
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 56).isActive = true

        interface.lineBreakMode = .byTruncatingMiddle
        interface.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        interface.setContentHuggingPriority(.init(1), for: .horizontal)
        ip.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        ip.alignment = .right
        ip.setContentHuggingPriority(.required, for: .horizontal)
        let connection = PopoverParts.row([interface, ip], spacing: 8)
        connection.alignment = .firstBaseline
        since.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        latencyValues = PopoverParts.row([valueColumn("Latency", latency), valueColumn("Jitter", jitter), valueColumn("Loss", loss)], spacing: 8)
        latencyValues.distribution = .fillEqually
        let latencyPart = PopoverParts.column([latencyTitle, latencyValues, latencyStatus], spacing: 4)

        for index in 0..<NetworkPopoverContent.appLimit {
            let label = PopoverParts.AppLabel(id: "network.popover.apps.\(index)")
            let bar = PopoverParts.BarView()
            bar.color = .systemBlue
            bar.setAccessibilityIdentifier("network.popover.apps.\(index).bar")
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: Self.barWidth).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 5).isActive = true
            let value = PopoverParts.label("", id: "network.popover.apps.\(index).value", size: 11, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: Self.valueWidth).isActive = true
            let row = PopoverParts.row([label.icon, label.stack, bar, value], spacing: 8)
            row.alignment = .centerY
            appRows.append((row, label, bar, value))
        }
        let apps = PopoverParts.column([appsTitle, appsStatus] + appRows.map(\.row), spacing: 4)

        let summaryStack = PopoverParts.column([rates, chart, caption, PopoverParts.separator(), connection, since,
                                                PopoverParts.separator(), latencyPart, PopoverParts.separator(), apps], spacing: 8)
        summaryStack.setCustomSpacing(6, after: rates)
        summaryStack.setCustomSpacing(4, after: chart)
        summaryStack.setCustomSpacing(4, after: connection)
        summary.setAccessibilityIdentifier("network.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open the Overview")
        summary.onClick = { [weak self] in self?.openOverview() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])

        // Haris has no network page; the Overview holds the network card and graph.
        footer = PopoverFooter(prefix: "network.popover", openTitle: "Open Overview", openSymbol: "macwindow", version: version)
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
        for view in [rates, chart, caption, connection, since, latencyPart, apps] as [NSView] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints.append(latencyValues.widthAnchor.constraint(equalTo: latencyPart.widthAnchor))
        constraints += appRows.map { $0.row.widthAnchor.constraint(equalTo: apps.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    /// A small caption above one latency value.
    private func valueColumn(_ title: String, _ value: NSTextField) -> NSStackView {
        value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let caption = PopoverParts.label(title, id: "network.popover.\(title.lowercased()).caption", size: 10, color: .tertiaryLabelColor)
        return PopoverParts.column([caption, value], spacing: 1)
    }

    private func openOverview() { dismiss(); actions.openPage(.overview) }
}

/// Binds the network popover to the shared runtime and its two samplers while it is open:
/// the traffic reading the item already takes, the interface detail, the live rate history,
/// pings to the router and the top network apps. Closing stops all of them.
final class NetworkPopoverController: ModulePopover {
    let view: NetworkPopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let commands: () -> (any TopbarCommands)?
    private let latency: RouterLatencySampling?
    private let apps: NetworkAppsSampling?
    /// Names a row by pid and kernel name (B7).
    let identify: (Int32, String) -> ProcessIdentity
    /// Tells the resolver which pids the list shows now.
    let showing: (Set<Int32>) -> Void
    /// Asks `identify` once per process per sample.
    private let names: PopoverParts.PIDIdentities
    private var token: UInt64?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0
    /// The router being pinged; nil while none is.
    private var pinged: String?
    /// Counts ping starts, so a stopped run's late window is dropped even if the same router is pinged again.
    private var pingRun: UInt64 = 0
    private var window: RouterLatencyWindow?
    /// The apps sampler's latest result; measuring before the first rates.
    private var appRates: NetworkAppsSample = .measuring

    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         latency: RouterLatencySampling? = nil, apps: NetworkAppsSampling? = nil,
         actions: PopoverActions = PopoverActions(), version: String = "",
         identify: @escaping (Int32, String) -> ProcessIdentity = PopoverParts.rawIdentity(pid:name:),
         showing: @escaping (Set<Int32>) -> Void = { _ in }) {
        self.identify = identify
        self.showing = showing
        names = PopoverParts.PIDIdentities(identify)
        self.runtime = runtime
        self.commands = commands
        self.latency = latency
        self.apps = apps
        view = NetworkPopoverView(version: version)
        view.actions = actions
        view.dismiss = { [weak self] in self?.dismiss() }
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the popover drops them at once.
        if let token = runtime.subscribe(category: .network, receiveInvalidations: true, receive: { [weak self] _ in
            guard let self, self.attached, self.generation == current else { return }
            self.render()
        }) {
            self.token = token
            // A read already running for the item also reaches the popover; the interface detail is read while open.
            runtime.joinInFlight(token)
            runtime.setMenuOpen(token, open: true)
        }
        // nettop runs only while open.
        apps?.start { [weak self] sample in
            guard let self, self.attached, self.generation == current else { return }
            self.appRates = sample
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
        latency?.stop()
        apps?.stop()
        if let token {
            runtime.setMenuOpen(token, open: false)
            runtime.unsubscribe(token)
        }
        token = nil
        pinged = nil; window = nil; appRates = .measuring
        names.reset()
        showing([])
    }

    /// Pings the router of the latest live interface reading: starts once its address is
    /// known, restarts only when it changes, and stops (clearing the window) when there is no
    /// live reading with an IPv4 router. A later live reading starts a fresh window.
    private func follow(router: String?) {
        guard let router, LiveRouterLatencySampler.isIPv4(router) else {
            if pinged != nil { latency?.stop(); pinged = nil }
            window = nil
            return
        }
        guard router != pinged, let latency else { return }
        latency.stop()
        pinged = router; window = nil
        pingRun &+= 1
        let current = generation, run = pingRun
        latency.start(router: router) { [weak self] window in
            guard let self, self.attached, self.generation == current, self.pingRun == run, self.pinged == router else { return }
            self.window = window
            self.render()
        }
    }

    /// Reads the runtime's current frames and history each time, so their age is up to date.
    private func render() {
        let frames = token.map(runtime.frames(for:)) ?? []
        // The router comes from a live interface reading only; a withdrawn, failed or old
        // reading stops the pings until a live one arrives.
        let reading = ModuleDisplay.detail(.networkInterface, in: frames)
        var router: String?
        if case .networkInterface(let detail)? = reading.value, !reading.stale { router = detail.router }
        if attached { follow(router: router) }
        let at = runtime.now
        let runtime = self.runtime
        let history = { (name: String) in
            MetricCatalog.standard.resolve(name).map { runtime.history.observations(for: $0, window: .fiveMinutes, now: at) } ?? []
        }
        let unit = commands()?.snapshot.networkUnit ?? .bytes
        view.render(NetworkPopoverContent.make(network: frames, history: (history("network.download-rate"), history("network.upload-rate")),
                                               now: at, unit: unit, latency: window, router: router, apps: appRates,
                                               identify: names.identity))
    }
}

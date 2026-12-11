import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What the disk popover shows, as text, from accepted readings only (1.2, Issue #353).
/// Missing values are left out or say why; nothing is estimated here.
struct DiskPopoverContent: Equatable {
    /// Used space: below 80 %, below 90 %, 90 % or more, or no reading.
    enum Level { case fine, high, full, unknown }
    /// The drive's error and retry counters: all zero, some, or no reading.
    enum Marks { case none, some, unknown }
    struct Item: Equatable {
        var name: String
        var value: String
    }
    var percent = "–"
    var word = ""
    var level = Level.unknown
    var volume = ""
    var fraction: Double = 0
    var freeOfTotal = ""
    var read = "–"
    var write = "–"
    var chart = PopoverMirroredChart()
    /// The chart's caption, naming the peak.
    var peak = "Last 5 minutes"
    var iops = "IOPS: –"
    /// True when a rate or the activity detail is an old reading.
    var activityStale = false
    var device = "Checking the drive…"
    var errors = ""
    var errorsLevel = Marks.unknown
    var largestTitle = "What uses space"
    var largest: [Item] = []
    var asOf = ""
    /// What the largest list says while it has no rows.
    var largestStatus = "No disk scan yet"

    static let chartMinutes: Double = 5

    static func make(disk frames: [MonitoringDelivery], history: (up: [HistoryObservation], down: [HistoryObservation]),
                     now: Double, unit: ByteUnit, device: DiskHealthSnapshot?, breakdown: DiskBreakdown?,
                     wall: Date) -> DiskPopoverContent {
        var content = DiskPopoverContent()
        let size = { (bytes: UInt64) in Fmt.bytes(bytes, unit: unit) }
        let used = content.space(ModuleDisplay.detail(.diskCapacity, in: frames), size: size)
        content.read = rateText(ModuleDisplay.metric("disk.read-rate", in: frames))
        content.write = rateText(ModuleDisplay.metric("disk.write-rate", in: frames))
        content.chart = chart(up: history.up, down: history.down, now: now)
        if !(content.chart.up.isEmpty && content.chart.down.isEmpty) {
            content.peak += " · peak \(Fmt.rate(content.chart.peak))"
        }
        let activity = ModuleDisplay.detail(.diskActivity, in: frames)
        let rates = ["disk.read-rate", "disk.write-rate"].map { ModuleDisplay.metric($0, in: frames) }
        content.activityStale = activity.stale || rates.contains { if case .stale? = $0?.state { return true } else { return false } }
        if content.activityStale { content.peak += " · out of date" }
        if case .diskActivity(let detail)? = activity.value {
            content.iops = iops(detail)
            (content.errors, content.errorsLevel) = marks(detail, stale: content.activityStale)
        }
        content.device = deviceText(device, now: now, size: size)
        content.largest(breakdown, used: used, size: size, wall: wall)
        return content
    }

    // MARK: - Space

    /// The used space, for the list's Other row; nil without a capacity reading.
    private mutating func space(_ reading: ModuleDisplay.Detail, size: (UInt64) -> String) -> UInt64? {
        guard case .diskCapacity(let detail)? = reading.value else {
            word = PopoverParts.waitingText(reading.sample)
            return nil
        }
        let share = Double(detail.used) / Double(detail.total)
        let whole = Int(safely: (share * 100).rounded(), in: 0...100) ?? 0
        percent = "\(whole)%"
        level = whole >= 90 ? .full : whole >= 80 ? .high : .fine
        word = reading.stale ? "used · out of date" : "used"
        let name = detail.volumeName.map(Fmt.sanitized) ?? ""
        volume = name.isEmpty ? "Startup disk" : name
        fraction = share
        freeOfTotal = "\(size(detail.free)) free of \(size(detail.total))"
        return detail.used
    }

    // MARK: - Activity

    /// A live rate, or "–" while it is missing, measuring or unavailable; an old rate keeps its value.
    private static func rateText(_ sample: MetricSample?) -> String {
        switch sample?.state {
        case .available(let value)?, .stale(let value)?: return Fmt.rate(value.value)
        default: return "–"
        }
    }

    /// Reads above the midline and writes below it, both as shares of the one peak inside the
    /// window, so neither side looks busier than it is. A gap starts a new segment.
    static func chart(up: [HistoryObservation], down: [HistoryObservation], now: Double) -> PopoverMirroredChart {
        PopoverMirroredChart(up: up, down: down, now: now, minutes: chartMinutes)
    }

    /// Operations per second, rounded; a side without a rate yet shows "–".
    private static func iops(_ activity: DiskActivityDetail) -> String {
        guard activity.readOps != nil || activity.writeOps != nil else { return "IOPS: –" }
        func text(_ value: FiniteNumber?) -> String { value.flatMap { Int(safely: $0.value.rounded()) }.map(String.init) ?? "–" }
        return "IOPS: \(text(activity.readOps)) read · \(text(activity.writeOps)) write"
    }

    /// "No errors" when every counter is zero; the counters above zero otherwise. Unknown
    /// counters (a driver that leaves them out) give no badge, never "No errors"; neither does
    /// an old reading, though errors it counted still show.
    private static func marks(_ activity: DiskActivityDetail, stale: Bool) -> (String, Marks) {
        guard let readErrors = activity.readErrors, let writeErrors = activity.writeErrors,
              let readRetries = activity.readRetries, let writeRetries = activity.writeRetries else { return ("", .unknown) }
        let (sum, overflow) = readRetries.addingReportingOverflow(writeRetries)
        let retries = overflow ? UInt64.max : sum
        func count(_ value: UInt64, _ one: String, _ many: String) -> String? {
            value == 0 ? nil : "\(value) \(value == 1 ? one : many)"
        }
        let parts = [count(readErrors, "read error", "read errors"), count(writeErrors, "write error", "write errors"),
                     count(retries, "retry", "retries")].compactMap { $0 }
        if parts.isEmpty { return stale ? ("", .unknown) : ("No errors", .none) }
        return (parts.joined(separator: " · "), .some)
    }

    // MARK: - Device and largest

    /// The physical drive: model, size, internal or external, and its bus. A check older than
    /// the 6-hour cache (kept after a failed refresh) says its age, as the Extensions tool does.
    private static func deviceText(_ snapshot: DiskHealthSnapshot?, now: Double, size: (UInt64) -> String) -> String {
        guard let snapshot else { return "Checking the drive…" }
        guard let device = snapshot.result.device else { return "Drive details not available" }
        let model = device.model.map(Fmt.sanitized) ?? ""
        var parts = [model.isEmpty ? "Startup disk" : model]
        if let bytes = device.size { parts.append(size(bytes)) }
        if let internalDrive = device.internalDrive { parts.append(internalDrive ? "Internal" : "External") }
        if let bus = device.busProtocol.map(Fmt.sanitized), !bus.isEmpty { parts.append(bus) }
        if !snapshot.isFresh(at: now) { parts.append("checked \(DiskHealthText.checkedAge(snapshot, now: now))") }
        return parts.joined(separator: " · ")
    }

    /// The Overview's Disk card rows without Available (B8, SC-004): the largest categories,
    /// then what is left of the used space, left out without a capacity reading.
    private mutating func largest(_ breakdown: DiskBreakdown?, used: UInt64?, size: (UInt64) -> String, wall: Date) {
        guard let breakdown else { return }
        let categories = breakdown.categories ?? []
        let rows = DiskCategoryList.rows(categories: categories, used: used, limit: DiskCategories.shownCount)
        // A record from before categories names no folder; the card shows Used for it.
        guard !rows.named.isEmpty else {
            largestStatus = "Scan your disk again to see what uses space."
            return
        }
        largest = rows.named.map { Item(name: $0.kind.name, value: size($0.bytes)) }
            + (rows.other.map { [Item(name: "Other", value: size($0))] } ?? [])
        // Like the Overview card: categories that keep an older measured size are named with the oldest date.
        let older = categories.filter { $0.since != nil }
        asOf = "As of \(DiskBreakdown.when(breakdown.date, now: wall))"
            + DiskBreakdown.asOf(older.map(\.kind.name), since: older.compactMap(\.since).min())
    }
}

/// The disk popover in the approved layout: space, activity with its mirrored chart, IOPS,
/// the drive and its error counters, what uses space in the last scan, then actions.
final class DiskPopoverView: NSView {
    var actions = PopoverActions()
    var dismiss: () -> Void = {}

    static let width: CGFloat = 380
    private let summary = PopoverParts.ClickArea()
    private let icon = NSImageView()
    private let percent = PopoverParts.label("–", id: "disk.popover.percent", size: 22, weight: .semibold)
    private let word = PopoverParts.label("", id: "disk.popover.word", size: 13, weight: .medium)
    private let volume = PopoverParts.label("", id: "disk.popover.volume", size: 11, color: .secondaryLabelColor)
    private let capacity = PopoverParts.BarView()
    private let free = PopoverParts.label("", id: "disk.popover.free", size: 11, color: .secondaryLabelColor)
    private let read = PopoverParts.label("–", id: "disk.popover.read", size: 13, color: .systemGreen)
    private let write = PopoverParts.label("–", id: "disk.popover.write", size: 13, color: .systemOrange)
    private let chart = PopoverMirroredChartView()
    private let caption = PopoverParts.label("Last 5 minutes", id: "disk.popover.chart.caption", size: 11, color: .secondaryLabelColor)
    private let iops = PopoverParts.label("IOPS: –", id: "disk.popover.iops", size: 11, color: .secondaryLabelColor)
    private let device = PopoverParts.label("", id: "disk.popover.device", size: 11, color: .secondaryLabelColor)
    private let badge = PopoverParts.BadgeView(id: "disk.popover.errors")
    private let largestTitle = PopoverParts.label("What uses space", id: "disk.popover.largest.title", size: 11, color: .secondaryLabelColor)
    private let largestEmpty = PopoverParts.label("No disk scan yet", id: "disk.popover.largest.empty", size: 13, color: .secondaryLabelColor)
    private let asOf = PopoverParts.label("", id: "disk.popover.largest.asof", size: 10, color: .tertiaryLabelColor)
    private var rows: [(row: NSStackView, name: NSTextField, value: NSTextField)] = []
    private var footer: PopoverFooter!

    override var isFlipped: Bool { true }

    init(version: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 520))
        setAccessibilityIdentifier("disk.popover.root")
        build(version: version)
        render(DiskPopoverContent())
    }
    required init?(coder: NSCoder) { nil }

    static func color(_ level: DiskPopoverContent.Level) -> NSColor {
        switch level {
        case .fine: return .systemGreen
        case .high: return .systemOrange
        case .full: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }

    func render(_ content: DiskPopoverContent) {
        let color = Self.color(content.level)
        icon.contentTintColor = color
        percent.stringValue = content.percent
        word.stringValue = content.word
        word.textColor = color
        volume.stringValue = content.volume
        volume.isHidden = content.volume.isEmpty
        capacity.fraction = content.fraction
        capacity.color = color
        capacity.isHidden = content.level == .unknown
        free.stringValue = content.freeOfTotal
        free.isHidden = content.freeOfTotal.isEmpty
        read.stringValue = content.read
        write.stringValue = content.write
        chart.chart = content.chart
        caption.stringValue = content.peak
        iops.stringValue = content.iops
        device.stringValue = content.device
        badge.label.stringValue = content.errors
        badge.color = content.errorsLevel == .some ? .systemRed : .systemGreen
        badge.isHidden = content.errorsLevel == .unknown || content.errors.isEmpty
        largestTitle.stringValue = content.largestTitle
        largestEmpty.stringValue = content.largestStatus
        largestEmpty.isHidden = !content.largest.isEmpty
        for (index, parts) in rows.enumerated() {
            let item = index < content.largest.count ? content.largest[index] : nil
            parts.row.isHidden = item == nil
            parts.name.stringValue = item?.name ?? ""
            parts.value.stringValue = item?.value ?? ""
        }
        asOf.stringValue = content.asOf
        asOf.isHidden = content.asOf.isEmpty
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow() { footer.refreshUpdateRow(actions.updates()) }

    // MARK: - Building

    private func build(version: String) {
        icon.setAccessibilityIdentifier("disk.popover.icon")
        icon.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        percent.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        percent.setContentHuggingPriority(.required, for: .horizontal)
        volume.lineBreakMode = .byTruncatingMiddle
        volume.alignment = .right
        volume.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = PopoverParts.row([icon, percent, word, spacer, volume], spacing: 8)
        header.alignment = .firstBaseline
        capacity.setAccessibilityIdentifier("disk.popover.capacity")
        capacity.translatesAutoresizingMaskIntoConstraints = false
        capacity.heightAnchor.constraint(equalToConstant: 6).isActive = true
        free.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        let readTitle = PopoverParts.label("Read", id: "disk.popover.read.title", size: 11, color: .secondaryLabelColor)
        let writeTitle = PopoverParts.label("Write", id: "disk.popover.write.title", size: 11, color: .secondaryLabelColor)
        for rate in [read, write] { rate.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium) }
        let activitySpacer = NSView()
        activitySpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let activity = PopoverParts.row([readTitle, read, activitySpacer, writeTitle, write], spacing: 6)
        activity.alignment = .firstBaseline
        chart.setAccessibilityIdentifier("disk.popover.chart")
        chart.minutes = DiskPopoverContent.chartMinutes
        chart.upColor = .systemGreen
        chart.downColor = .systemOrange
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 56).isActive = true
        iops.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        device.lineBreakMode = .byTruncatingMiddle
        device.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        device.setContentHuggingPriority(.init(1), for: .horizontal)
        let deviceRow = PopoverParts.row([device, badge], spacing: 8)
        deviceRow.alignment = .centerY

        // The named categories and Other.
        for index in 0...DiskCategories.shownCount {
            let name = PopoverParts.label("", id: "disk.popover.largest.\(index).name", size: 13)
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.setContentHuggingPriority(.init(1), for: .horizontal)
            let value = PopoverParts.label("", id: "disk.popover.largest.\(index).value", size: 11, color: .secondaryLabelColor)
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            value.alignment = .right
            value.setContentHuggingPriority(.required, for: .horizontal)
            let row = PopoverParts.row([name, value], spacing: 8)
            row.alignment = .firstBaseline
            rows.append((row, name, value))
        }
        let largest = PopoverParts.column([largestTitle, largestEmpty] + rows.map(\.row) + [asOf], spacing: 4)

        let summaryStack = PopoverParts.column([header, capacity, free, PopoverParts.separator(), activity, chart, caption, iops,
                                                PopoverParts.separator(), deviceRow, PopoverParts.separator(), largest], spacing: 8)
        summaryStack.setCustomSpacing(6, after: capacity)
        summaryStack.setCustomSpacing(6, after: activity)
        summaryStack.setCustomSpacing(4, after: chart)
        summaryStack.setCustomSpacing(4, after: caption)
        summary.setAccessibilityIdentifier("disk.popover.summary")
        summary.setAccessibilityRole(.button)
        summary.setAccessibilityLabel("Open Disk")
        summary.onClick = { [weak self] in self?.openDisk() }
        summary.addSubview(summaryStack)
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            summaryStack.leadingAnchor.constraint(equalTo: summary.leadingAnchor), summaryStack.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            summaryStack.topAnchor.constraint(equalTo: summary.topAnchor), summaryStack.bottomAnchor.constraint(equalTo: summary.bottomAnchor)])

        footer = PopoverFooter(prefix: "disk.popover", openTitle: "Open Disk", openSymbol: "internaldrive", version: version)
        footer.onOpen = { [weak self] in self?.openDisk() }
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
        for view in [header, capacity, free, activity, chart, caption, iops, deviceRow, largest] as [NSView] {
            constraints.append(view.widthAnchor.constraint(equalTo: summaryStack.widthAnchor))
        }
        constraints += rows.map { $0.row.widthAnchor.constraint(equalTo: largest.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
    }

    private func openDisk() { dismiss(); actions.openPage(.disk) }
}

/// Binds the disk popover to the shared runtime, the drive-health check and the disk
/// breakdown while it is open: the disk reading the item already takes (now with its
/// operations and error counters), the live rate history, the drive's details (checked at
/// most every 6 hours) and what uses space in the last scan. Closing stops all of them.
final class DiskPopoverController: ModulePopover {
    let view: DiskPopoverView
    var contentView: NSView { view }
    var dismiss: () -> Void = {}
    private let runtime: MenuMonitoringRuntime
    private let commands: () -> (any TopbarCommands)?
    private let health: DiskHealthController?
    private let breakdown: DiskBreakdownStore?
    private let now: () -> Date
    private var token: UInt64?
    private var healthObserver: UUID?
    private var breakdownObserver: UInt64?
    private var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private var attached = false
    private var generation: UInt64 = 0

    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         health: DiskHealthController? = nil, breakdown: DiskBreakdownStore? = nil,
         actions: PopoverActions = PopoverActions(), version: String = "", now: @escaping () -> Date = Date.init) {
        self.runtime = runtime
        self.commands = commands
        self.health = health
        self.breakdown = breakdown
        self.now = now
        view = DiskPopoverView(version: version)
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
        if let token = runtime.subscribe(category: .disk, receiveInvalidations: true, receive: { _ in refresh() }) {
            self.token = token
            // A read already running for the item also reaches the popover.
            runtime.joinInFlight(token)
        }
        // The drive check runs only while open, and a check from the last 6 hours is reused.
        healthObserver = health?.observeChanges(refresh)
        health?.demand(.diskPopover, active: true)
        // A scan finished while open shows at once.
        breakdownObserver = breakdown?.observe(refresh)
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
        if let breakdownObserver { breakdown?.removeObserver(breakdownObserver) }
        breakdownObserver = nil
        if let healthObserver { health?.removeChangeObserver(healthObserver) }
        healthObserver = nil
        health?.demand(.diskPopover, active: false)
        if let token { runtime.unsubscribe(token) }
        token = nil
    }

    /// Reads the runtime's current frames and history each time, so their age is up to date.
    private func render() {
        let frames = token.map(runtime.frames(for:)) ?? []
        let at = runtime.now
        let runtime = self.runtime
        let history = { (name: String) in
            MetricCatalog.standard.resolve(name).map { runtime.history.observations(for: $0, window: .fiveMinutes, now: at) } ?? []
        }
        let unit = commands()?.snapshot.byteUnits.storage ?? .decimal
        view.render(DiskPopoverContent.make(disk: frames, history: (history("disk.read-rate"), history("disk.write-rate")), now: at,
                                            unit: unit, device: health?.snapshot, breakdown: breakdown?.current, wall: now()))
    }
}

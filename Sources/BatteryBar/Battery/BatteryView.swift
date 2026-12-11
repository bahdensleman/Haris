import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// Everything the Battery page shows, as text, built from accepted readings only.
/// Missing values say so; nothing is estimated here.
struct BatteryPageContent: Equatable {
    var noBattery = false
    var fraction: Double?
    var percent = "Measuring…", state = "", time = "Measuring…", timeNote = ""
    var capacity = "Measuring…", cycles = "Measuring…", condition = "Measuring…", temperature = "Measuring…"
    var source = "Measuring…", charger = "Measuring…", live = "Measuring…"
    var chargeNow = "Measuring…", fullCapacity = "Measuring…", designCapacity = "Measuring…"
    var systemPower = "Measuring…", voltage = "Measuring…", current = "Measuring…"
    /// The capacity row is named by where its figure came from; its explanation is hidden without a figure.
    var capacityName = "Maximum Capacity", capacityExplanation: String?
    var updated = "Waiting for the first reading", healthUpdated = ""

    static let outOfDate = " · out of date"

    static let notAvailable = "Not available"

    static func make(battery: [MonitoringDelivery], sensors: [MonitoringDelivery], unit: TemperatureUnit,
                     formatTime: (Date) -> String) -> BatteryPageContent {
        var content = BatteryPageContent()
        let charge = ModuleDisplay.detail(.batteryCharge, in: battery), health = ModuleDisplay.detail(.batteryHealth, in: battery)
        let sensor = ModuleDisplay.detail(.sensors, in: sensors)

        if let sample = charge.sample, !Self.measuring(sample) {
            let detail: BatteryChargeDetail? = { if case .batteryCharge(let d)? = charge.value { return d }; return nil }()
            content.noBattery = detail?.presence == .absent
            content.fraction = detail?.chargePercent.map { $0.value / 100 }
            content.percent = detail?.chargePercent.map { Fmt.percent($0.value) } ?? notAvailable
            content.state = Self.state(detail)
            (content.time, content.timeNote) = Self.time(detail?.timeRemaining, read: formatTime(sample.displayTime))
            content.source = detail?.powerSource.map { $0 == .adapter ? "Charger connected" : "Battery" } ?? notAvailable
            switch detail?.powerSource {
            case .battery?: content.charger = "Not connected"
            case .adapter?: content.charger = detail.flatMap(Self.charger) ?? notAvailable
            case nil: content.charger = notAvailable
            }
            content.live = detail?.livePowerWatts.map { Self.power($0.value) } ?? notAvailable
            content.chargeNow = detail?.remainingCapacityMilliampHours.map(Self.milliampHours) ?? notAvailable
            content.fullCapacity = detail?.fullChargeCapacityMilliampHours.map(Self.milliampHours) ?? notAvailable
            // R8: what SystemPowerIn means on battery is not yet checked on a real Mac, so it is shown on the charger only.
            content.systemPower = detail?.powerSource == .adapter
                ? detail?.systemPowerMilliwatts.map { String(format: "%.1f W", Double($0) / 1000) } ?? notAvailable : notAvailable
            content.voltage = detail?.voltageMillivolts.map { String(format: "%.2f V", Double($0) / 1000) } ?? notAvailable
            content.current = detail?.currentMilliamps.map { milliamps in
                let amps = Double(milliamps) / 1000
                return String(format: "%.2f A", abs(amps) < 0.005 ? 0 : amps)
            } ?? notAvailable
            content.updated = "Charge and power read at " + formatTime(sample.displayTime) + (charge.stale ? outOfDate : "")
        }
        if let sample = health.sample, !Self.measuring(sample) {
            let detail: BatteryHealthDetail? = { if case .batteryHealth(let d)? = health.value { return d }; return nil }()
            content.capacity = detail?.capacityEstimateText ?? notAvailable
            content.cycles = detail?.cycles.map(String.init) ?? notAvailable
            content.condition = BatteryInfo.displayCondition(detail?.rawCondition) ?? notAvailable
            content.designCapacity = detail?.designCapacityMilliampHours.map(Self.milliampHours) ?? notAvailable
            switch detail?.capacitySource {
            case .macOS?: content.capacityExplanation = "Apple's figure, read from macOS once a day."
            case .estimate?:
                content.capacityName = "Raw capacity estimate"
                content.capacityExplanation = "Read from macOS once a day. Not Apple's official health figure."
            case nil: break
            }
            // Health is read once a day (and after wake or a refresh); its age is shown on its own, apart from the charge.
            content.healthUpdated = "Health read at " + formatTime(sample.displayTime) + (health.stale ? outOfDate : "")
        }
        if let sample = sensor.sample, !Self.measuring(sample) {
            let battery: FiniteNumber? = { if case .sensors(let d)? = sensor.value { return d.battery }; return nil }()
            content.temperature = battery.map { Fmt.temperature($0.value, unit: unit) + (sensor.stale ? outOfDate : "") } ?? notAvailable
        }
        return content
    }

    private static func measuring(_ sample: DetailSample) -> Bool { if case .measuring = sample.state { return true }; return false }

    /// Only what macOS reports: a connected charger alone says nothing about charging.
    private static func state(_ detail: BatteryChargeDetail?) -> String {
        switch (detail?.charging, detail?.powerSource) {
        case (true?, _): return "Charging"
        case (_, .battery?): return "On battery"
        case (false?, .adapter?): return "Plugged in, not charging"
        case (false?, nil): return "Not charging"
        default: return notAvailable
        }
    }

    /// Only macOS's own estimate is shown, and it is labeled as one.
    private static func time(_ estimate: BatteryTimeEstimate?, read: String) -> (String, String) {
        guard let estimate else { return ("No estimate", "macOS gives no time estimate right now.") }
        let goal = estimate.direction == .untilFull ? "until full" : "until empty"
        guard let minutes = estimate.minutes else { return ("Calculating…", "macOS is still working out an estimate.") }
        let length = minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h " + String(format: "%02d min", minutes % 60)
        return ("\(length) \(goal)", "Estimate from macOS, read at \(read).")
    }

    /// "60 W · 20 V · 3 A"; the rating alone when volts or amps are missing; nothing without the rating.
    private static func charger(_ detail: BatteryChargeDetail) -> String? {
        guard let watts = detail.adapterWatts else { return nil }
        guard let volts = detail.adapterVoltageMillivolts, let amps = detail.adapterCurrentMilliamps else { return "\(watts) W" }
        return "\(watts) W · " + units(volts, "V") + " · " + units(amps, "A")
    }

    /// Thousandths as a short decimal: 20000 → "20 V", 3250 → "3.25 A".
    private static func units(_ thousandths: UInt32, _ unit: String) -> String {
        var text = String(format: "%.2f", Double(thousandths) / 1000)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + " " + unit
    }

    private static let grouped: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.maximumFractionDigits = 0
        return formatter
    }()
    /// "3,600 mAh"
    private static func milliampHours(_ value: UInt32) -> String {
        (grouped.string(from: NSNumber(value: value)) ?? String(value)) + " mAh"
    }

    private static func power(_ watts: Double) -> String {
        if watts > 0 { return String(format: "%.1f W into the battery", watts) }
        if watts < 0 { return String(format: "%.1f W from the battery", -watts) }
        return "0.0 W"
    }
}

/// Battery page in the Overview card style: charge, health and power, each value labeled.
final class BatteryView: NSView, TabLoopPage {
    private let updated = BatteryView.label("", id: "battery.updated", size: 13, color: .secondaryLabelColor)
    private let noBatteryCard = OverviewCardView(id: "battery.card.none")
    private let noBattery = BatteryView.label("This Mac has no battery, so there are no battery readings to show.",
                                              id: "battery.none", size: 13, color: .secondaryLabelColor)
    private let details = NSStackView()
    private let glyph = OverviewBatteryGlyph(id: "battery.charge.glyph")
    private let bar = OverviewBarView(id: "battery.charge.bar")
    private let percent: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 30, weight: .semibold)
        label.setAccessibilityIdentifier("battery.charge.percent")
        return label
    }()
    private let state = BatteryView.line("", id: "battery.charge.state", weight: .regular, color: .secondaryLabelColor)
    private let timeNote = BatteryView.label("", id: "battery.time.note", size: 11, color: .secondaryLabelColor)
    private let healthUpdated = BatteryView.label("", id: "battery.health.updated", size: 11, color: .secondaryLabelColor)
    private var values: [String: NSTextField] = [:]
    /// The capacity row's name follows the figure's source.
    private var capacityName: NSTextField?
    private let explanation = BatteryView.label("", id: "battery.health.explanation", size: 11, color: .secondaryLabelColor)
    private let settingsButton = NSButton(title: "Open Battery Settings…", target: nil, action: nil)
    /// Opens macOS Battery settings; set by the page controller.
    var openSettings: () -> Void = {}
    /// The page's one control joins the window's Tab loop and hands back to the sidebar.
    var firstControl: NSView? { settingsButton }
    weak var exitKeyView: NSView? { didSet { settingsButton.nextKeyView = exitKeyView } }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("battery.root")
        build()
        render(BatteryPageContent())
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    func render(_ content: BatteryPageContent) {
        noBatteryCard.isHidden = !content.noBattery
        details.isHidden = content.noBattery
        glyph.fraction = content.fraction.map { CGFloat($0) }
        bar.segments = content.fraction.map { [(CGFloat($0), OverviewPalette.green)] } ?? []
        percent.stringValue = content.percent
        state.stringValue = content.state
        timeNote.stringValue = content.timeNote
        healthUpdated.stringValue = content.healthUpdated
        let texts = ["battery.time.value": content.time, "battery.health.capacity": content.capacity,
                     "battery.health.cycles": content.cycles, "battery.health.condition": content.condition,
                     "battery.health.temperature": content.temperature, "battery.power.source": content.source,
                     "battery.power.charger": content.charger, "battery.power.live": content.live,
                     "battery.charge.mah": content.chargeNow, "battery.health.full": content.fullCapacity,
                     "battery.health.design": content.designCapacity, "battery.power.system": content.systemPower,
                     "battery.power.voltage": content.voltage, "battery.power.current": content.current]
        for (id, text) in texts { values[id]?.stringValue = text }
        capacityName?.stringValue = content.capacityName
        values["battery.health.capacity"]?.setAccessibilityLabel(content.capacityName)
        explanation.stringValue = content.capacityExplanation ?? ""
        explanation.isHidden = content.capacityExplanation == nil
        updated.stringValue = content.updated
    }

    // MARK: - Building

    private func build() {
        let title = BatteryView.label("Battery", id: "battery.header.title", size: 28, weight: .bold)
        let subtitle = BatteryView.label("Charge, health and power", id: "battery.header.subtitle", size: 15, color: .secondaryLabelColor)

        let none = NSStackView(views: [noBattery])
        none.edgeInsets = NSEdgeInsets(top: 18, left: 17, bottom: 18, right: 17)
        none.translatesAutoresizingMaskIntoConstraints = false
        noBatteryCard.addSubview(none)
        noBatteryCard.setAccessibilityLabel("No battery")
        NSLayoutConstraint.activate([
            none.leadingAnchor.constraint(equalTo: noBatteryCard.leadingAnchor), none.trailingAnchor.constraint(equalTo: noBatteryCard.trailingAnchor),
            none.topAnchor.constraint(equalTo: noBatteryCard.topAnchor), none.bottomAnchor.constraint(equalTo: noBatteryCard.bottomAnchor)])

        let capacity = row("Maximum Capacity", id: "battery.health.capacity")
        capacityName = (capacity as? NSStackView)?.arrangedSubviews.first as? NSTextField
        let health = card("Health", id: "battery.card.health", rows: [
            capacity, explanation,
            row("Condition", id: "battery.health.condition"), row("Cycle Count", id: "battery.health.cycles"),
            row("Full charge capacity", id: "battery.health.full"), row("Design capacity", id: "battery.health.design"),
            row("Temperature", id: "battery.health.temperature"), healthUpdated])
        let power = card("Power", id: "battery.card.power", rows: [
            row("Power Source", id: "battery.power.source"), row("Charger", id: "battery.power.charger"),
            row("Battery power", id: "battery.power.live"), row("Mac power use", id: "battery.power.system"),
            row("Voltage", id: "battery.power.voltage"), row("Current", id: "battery.power.current")])
        healthUpdated.setAccessibilityLabel("Health reading time")
        let rows = [cardRow(chargeCard(), health), cardRow(power, limitCard())]
        details.setViews(rows, in: .leading)
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 16
        for row in rows { row.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true }

        let content = NSStackView(views: [title, subtitle, updated, noBatteryCard, details])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(4, after: subtitle)
        content.setCustomSpacing(20, after: updated)
        content.setCustomSpacing(16, after: noBatteryCard)
        content.edgeInsets = NSEdgeInsets(top: 44, left: 32, bottom: 32, right: 32)
        content.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            details.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64),
            noBatteryCard.widthAnchor.constraint(equalTo: details.widthAnchor)
        ])
    }

    private func chargeCard() -> NSView {
        glyph.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([glyph.widthAnchor.constraint(equalToConstant: 108), glyph.heightAnchor.constraint(equalToConstant: 50)])
        percent.setAccessibilityLabel("Charge")
        state.setAccessibilityLabel("Charging state")
        let numbers = NSStackView(views: [percent, state])
        numbers.orientation = .vertical
        numbers.alignment = .leading
        numbers.spacing = 2
        let top = NSStackView(views: [glyph, numbers])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 26
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 12).isActive = true
        timeNote.setAccessibilityLabel("About the time estimate")
        return card("Charge", id: "battery.card.charge", rows: [top, bar, row("Charge now", id: "battery.charge.mah"),
                                                                 row("Time", id: "battery.time.value"), timeNote])
    }

    /// macOS keeps its charge limit to itself, so the card shows no number and only opens the place where it is set.
    private func limitCard() -> NSView {
        let note = BatteryView.label("macOS decides how far your Mac charges. You can change it in Battery settings.",
                                     id: "battery.limit.note", size: 13, color: .secondaryLabelColor)
        settingsButton.bezelStyle = .rounded
        settingsButton.controlSize = .small
        settingsButton.target = self
        settingsButton.action = #selector(openSettings(_:))
        settingsButton.setAccessibilityIdentifier("battery.limit.open")
        // Kept at its own size; card rows otherwise stretch to the card's width.
        let button = NSStackView(views: [settingsButton])
        button.orientation = .horizontal
        return card("Charge Limit", id: "battery.card.limit", rows: [note, button])
    }

    @objc private func openSettings(_ sender: Any?) { openSettings() }

    /// Two cards side by side, equally wide and as tall as the taller one, so both rows line up.
    private func cardRow(_ left: NSView, _ right: NSView) -> NSStackView {
        let stack = NSStackView(views: [left, right])
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.distribution = .fillEqually
        stack.spacing = 16
        left.heightAnchor.constraint(equalTo: right.heightAnchor).isActive = true
        return stack
    }

    private func card(_ title: String, id: String, rows: [NSView]) -> NSView {
        let card = OverviewCardView(id: id)
        card.setAccessibilityLabel(title)
        let heading = BatteryView.label(title, id: id + ".title", size: 13, weight: .semibold)
        let stack = NSStackView(views: [heading] + rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(14, after: heading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // The rows keep their own height at the top of the card; a card stretched to its neighbour's
        // height grows below them, so nothing (such as the Charge Limit button) drifts down.
        stack.setHuggingPriority(.defaultHigh, for: .vertical)
        let fit = stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        fit.priority = .defaultLow
        card.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 17),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -17),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -16), fit
        ]
        constraints += rows.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) }
        // Row stacks would otherwise soak up the extra height (and centre their content in it).
        for case let row as NSStackView in rows { row.setHuggingPriority(.defaultHigh, for: .vertical) }
        NSLayoutConstraint.activate(constraints)
        return card
    }

    /// A row name on the left and its value on the right; the value is named for VoiceOver.
    /// One-line labels always measure their own text, so a value that grows is never cut off.
    private func row(_ title: String, id: String) -> NSView {
        let name = BatteryView.line(title, id: id + ".label", weight: .regular, color: .secondaryLabelColor)
        let value = BatteryView.line("", id: id, weight: .medium, color: .labelColor)
        value.alignment = .right
        value.setAccessibilityLabel(title)
        value.setContentHuggingPriority(.defaultLow, for: .horizontal)
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        values[id] = value
        let stack = NSStackView(views: [name, value])
        stack.orientation = .horizontal
        stack.distribution = .fill
        stack.spacing = 10
        return stack
    }

    private static func line(_ text: String, id: String, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: weight)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }

    private static func label(_ text: String, id: String, size: CGFloat, weight: NSFont.Weight = .regular,
                              color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
}

/// Binds the Battery page to the shared runtime while it is shown: the battery
/// (charge and health) and sensor categories, plus the shared temperature unit.
/// It never starts a reader of its own. All state is confined to the main thread.
final class BatteryPageController {
    let view = BatteryView()
    private let runtime: MenuMonitoringRuntime
    private let commands: () -> (any TopbarCommands)?
    private let formatTime: (Date) -> String
    private var tokens: [ModuleCategory: UInt64] = [:]
    private var unit = TemperatureUnit.celsius
    private var bound: (any TopbarCommands)?
    private var observer: UInt64?
    private var attached = false
    private var generation: UInt64 = 0
    private let startTicker: Ticker
    private var stopTicker: (() -> Void)?
    /// Charge and power are re-read this often while the page is shown (the menu bar keeps its own pace).
    static let liveInterval: Double = 5

    /// Starts a repeating tick and returns its cancel; tests drive it by hand.
    typealias Ticker = (_ seconds: Double, _ tick: @escaping () -> Void) -> () -> Void
    init(runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)? = { nil },
         formatTime: @escaping (Date) -> String = { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) },
         startTicker: @escaping Ticker = { seconds, tick in
             let timer = Timer(timeInterval: seconds, repeats: true) { _ in tick() }
             timer.tolerance = 0.5
             RunLoop.main.add(timer, forMode: .common)
             return { timer.invalidate() }
         },
         openBatterySettings: @escaping () -> Void = { BatteryPageController.openBatterySettings() }) {
        self.runtime = runtime
        view.openSettings = openBatterySettings
        self.startTicker = startTicker
        self.commands = commands
        self.formatTime = formatTime
    }

    func attach() {
        detach()
        attached = true; generation &+= 1
        let current = generation
        if let owner = commands() {
            bound = owner
            observer = owner.observe { [weak self] _, snapshot in
                guard let self, self.attached, self.generation == current, self.unit != snapshot.temperatureUnit else { return }
                self.unit = snapshot.temperatureUnit
                self.render()
            }
        }
        // Withdrawn readings (after sleep or a forced refresh) arrive too, so the page drops them at once.
        for category in [ModuleCategory.battery, .sensors] {
            guard let token = runtime.subscribe(category: category, receiveInvalidations: true, receive: { [weak self] _ in
                guard let self, self.attached, self.generation == current else { return }
                self.render()
            }) else { continue }
            tokens[category] = token
            // A read already running for the menu also reaches the page; no new read starts.
            runtime.joinInFlight(token)
        }
        stopTicker = startTicker(Self.liveInterval) { [weak self] in
            guard let self, self.attached, self.generation == current else { return }
            self.runtime.readSoon(.batteryCharge)
        }
        render()
    }

    func detach() {
        guard attached else { return }
        attached = false; generation &+= 1
        if let observer { bound?.removeObserver(observer) }
        observer = nil; bound = nil
        stopTicker?(); stopTicker = nil
        for token in tokens.values { runtime.unsubscribe(token) }
        tokens = [:]
    }

    static func openBatterySettings(_ open: (URL) -> Bool = NSWorkspace.shared.open) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension") else { return }
        _ = open(url)
    }

    /// Owners bound after the page was shown take effect at once.
    func ownersChanged() { if attached { attach() } }

    /// Reads the runtime's current frames each time, so their age is up to date.
    private func render() {
        let frames = { (category: ModuleCategory) in self.tokens[category].map(self.runtime.frames(for:)) ?? [] }
        view.render(BatteryPageContent.make(battery: frames(.battery), sensors: frames(.sensors), unit: unit, formatTime: formatTime))
    }
}

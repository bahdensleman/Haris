import AppKit
import BatteryBarCore

/// What a control on the Alerts page asks for; the page controller turns it
/// into a change to the app's alerts. The view itself never saves anything.
enum AlertsPageRequest: Equatable {
    case enabled(AlertKind, Bool)
    case threshold(AlertKind, Double)
    case dwell(AlertKind, Double)
    case glowEnabled(Bool)
    case glowStrength(GlowStrength)
    case glowEveryDisplay(Bool)
    case toggleMute
    case openSettings
}

/// Everything the page shows; nil settings means the app's alerts aren't bound yet.
struct AlertsPageState {
    var settings: AlertSettings?
    var permission: NotificationPermission
    var mutedUntil: Date?
    var records: [AlertKind: AlertRecord]
    var readOnly: Bool
    var unit: String
    /// This Mac is known not to report a battery temperature.
    var batteryTemperatureUnavailable = false
}

/// Pages with their own controls join the window's Tab loop.
protocol TabLoopPage: AnyObject {
    var firstControl: NSView? { get }
    var exitKeyView: NSView? { get set }
}

/// Alerts page: each rule with its limits and last alert, permission and mute,
/// and the screen glow, drawn in the Overview style. All state is confined to the main thread.
final class AlertsView: NSView, TabLoopPage {
    private struct Rule {
        let kind: AlertKind
        let title: String
        /// Words before the limit and before the wait; nil for the charger rule.
        let words: (String, String)?
        let limits: [Double]
        let waits: [Double]
        /// A line under the controls saying what the rule watches.
        var detail: String? = nil
    }
    private static let rules: [Rule] = [
        Rule(kind: .heat, title: "CPU Heat", words: ("Above", "for"),
             limits: [70, 75, 80, 85, 90, 95, 100], waits: [30, 60, 120, 300, 600]),
        Rule(kind: .diskSpace, title: "Low Disk Space", words: ("Less than", "free for"),
             limits: [5e9, 10e9, 20e9, 50e9], waits: [30, 60, 120, 300]),
        Rule(kind: .lowBattery, title: "Low Battery", words: ("Below", "for"),
             limits: [10, 15, 20, 25, 30, 40], waits: [30, 60, 120, 300]),
        // Its detail names the limit in the chosen unit, so it is written when rendering.
        Rule(kind: .batteryWarm, title: "Battery Warm While Charging", words: nil, limits: [], waits: [], detail: ""),
        Rule(kind: .memoryPressure, title: "Memory Pressure", words: nil, limits: [], waits: [],
             detail: "When macOS says memory is under pressure for \(AlertText.duration(AlertSettings().memoryPressure.dwell))."),
        Rule(kind: .chargerDisconnected, title: "Charger Disconnected", words: nil, limits: [], waits: [],
             detail: "When your Mac switches from the charger to battery."),
        Rule(kind: .busyApp, title: "Busy App", words: ("Above", "for"),
             limits: [50, 80, 100, 200], waits: [300, 600, 1_800],
             detail: "When one app keeps the CPU busy. 100% is one full core."),
        Rule(kind: .driveHealth, title: "Drive reports a failure", words: nil, limits: [], waits: [],
             detail: "Only when the drive itself says Failing."),
    ]
    /// Ready again this far back on the safe side of a chosen limit.
    static func reset(for kind: AlertKind, threshold: Double) -> Double {
        switch kind {
        case .heat: return threshold - 5
        case .diskSpace: return threshold + 2e9
        case .lowBattery: return min(threshold + 5, 100)
        case .chargerDisconnected, .chargerConnected, .driveHealth: return 0
        case .busyApp: return threshold - 30
        case .memoryPressure: return AlertSettings().memoryPressure.reset
        case .batteryWarm: return AlertSettings().batteryWarm.reset
        }
    }

    var onRequest: (AlertsPageRequest) -> Void = { _ in }
    var formatTime: (Date) -> String = { _ in "" }
    var firstControl: NSView? { keyOrder.first }
    /// Where Tab goes after the last control; the window shell sets it to its sidebar.
    weak var exitKeyView: NSView? { didSet { updateKeyOrder() } }

    private let errorLabel = AlertsView.wrapping("", id: "alerts.error", color: .systemRed)
    private let readOnlyLabel = AlertsView.wrapping("These alerts were saved by a newer Haris version and can't be changed here.",
                                                    id: "alerts.readonly", color: .secondaryLabelColor)
    private var switches: [AlertKind: NSSwitch] = [:]
    private var limitPopups: [AlertKind: NSPopUpButton] = [:]
    private var waitPopups: [AlertKind: NSPopUpButton] = [:]
    private var resetLabels: [AlertKind: NSTextField] = [:]
    private var lastLabels: [AlertKind: NSTextField] = [:]
    private var detailLabels: [AlertKind: NSTextField] = [:]
    private let warmUnavailableLabel = AlertsView.wrapping("This Mac doesn't report a battery temperature, so this alert can't run.",
                                                           id: "alerts.batteryWarm.unavailable", color: .secondaryLabelColor)
    private let permissionLabel = AlertsView.wrapping("", id: "alerts.permission", color: .labelColor)
    private let settingsButton = NSButton(title: "Open Notification Settings", target: nil, action: nil)
    private let muteLabel = AlertsView.label("", id: "alerts.mute.state")
    private let muteButton = NSButton(title: "Mute All for 1 Hour", target: nil, action: nil)
    private let glowSwitch = NSSwitch()
    private let glowStrength = NSPopUpButton(frame: .zero, pullsDown: false)
    private let glowCharger = NSButton(checkboxWithTitle: "Also glow when the charger is connected", target: nil, action: nil)
    private let glowEveryDisplay = NSButton(checkboxWithTitle: "Show on every display", target: nil, action: nil)
    private var keyOrder: [NSView] = []
    private var unit = "celsius"

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("alerts.root")
        build()
        render(AlertsPageState(settings: nil, permission: .notDetermined, mutedUntil: nil, records: [:], readOnly: false, unit: "celsius"))
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    // MARK: - Rendering

    func render(_ state: AlertsPageState) {
        unit = state.unit
        let settings = state.settings ?? AlertSettings()
        let editable = state.settings != nil && !state.readOnly
        for rule in Self.rules {
            let current = settings[rule.kind]
            switches[rule.kind]?.state = current.enabled ? .on : .off
            // A rule that can't run on this Mac can't be turned on, but one that is on can be turned off.
            let cannotRun = rule.kind == .batteryWarm && state.batteryTemperatureUnavailable && !current.enabled
            switches[rule.kind]?.isEnabled = editable && !cannotRun
            if let popup = limitPopups[rule.kind] {
                fill(popup, choices: rule.limits, current: current.threshold) { self.limitText(rule.kind, $0, decimals: $1) }
                popup.isEnabled = editable
            }
            if let popup = waitPopups[rule.kind] {
                fill(popup, choices: rule.waits, current: current.dwell) { AlertText.duration($0, decimals: $1) }
                popup.isEnabled = editable
            }
            if let text = detailText(rule.kind, current) { detailLabels[rule.kind]?.stringValue = text }
            resetLabels[rule.kind]?.stringValue = resetText(rule.kind, current.reset)
            lastLabels[rule.kind]?.stringValue = lastText(state.records[rule.kind])
        }
        readOnlyLabel.isHidden = !state.readOnly
        warmUnavailableLabel.isHidden = !state.batteryTemperatureUnavailable
        glowSwitch.state = settings.glow.enabled ? .on : .off
        glowStrength.selectItem(at: glowStrength.itemArray.firstIndex { $0.representedObject as? String == settings.glow.strength.rawValue } ?? -1)
        glowCharger.state = settings.chargerConnected.enabled ? .on : .off
        glowEveryDisplay.state = settings.glow.everyDisplay ? .on : .off
        for control in [glowSwitch, glowStrength, glowCharger, glowEveryDisplay] as [NSControl] { control.isEnabled = editable }

        switch state.permission {
        case .notDetermined: permissionLabel.stringValue = "Not asked yet. macOS asks when you turn on the first alert."
        case .authorized: permissionLabel.stringValue = "Allowed"
        case .denied: permissionLabel.stringValue = "Turned off in System Settings. Notifications can't be shown; the screen glow still works."
        case .unavailable: permissionLabel.stringValue = "Not available in this copy. Open Haris from the Applications folder."
        }
        settingsButton.isHidden = state.permission != .denied
        if let until = state.mutedUntil {
            muteLabel.stringValue = "Muted until \(formatTime(until))"
            muteButton.title = "Unmute"
        } else {
            muteLabel.stringValue = "Not muted"
            muteButton.title = "Mute All for 1 Hour"
        }
        muteButton.isEnabled = state.settings != nil
        updateKeyOrder()
    }

    /// One message line for a change that didn't happen; nil clears it.
    func showError(_ message: String?) {
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = message == nil
    }

    private func limitText(_ kind: AlertKind, _ value: Double, decimals: Int? = nil) -> String {
        switch kind {
        case .heat: return AlertText.temperature(value, unit: unit, decimals: decimals ?? 1)
        case .diskSpace: return AlertText.gigabytes(value, decimals: decimals ?? 1)
        case .lowBattery, .busyApp: return AlertText.percent(value, decimals: decimals ?? 0)
        case .batteryWarm: return AlertText.temperature(value, unit: unit, decimals: decimals ?? 1)
        case .chargerDisconnected, .chargerConnected, .driveHealth, .memoryPressure: return ""
        }
    }
    /// A detail line that depends on the unit or the saved rule; nil keeps the fixed one.
    private func detailText(_ kind: AlertKind, _ rule: AlertRule) -> String? {
        guard kind == .batteryWarm else { return nil }
        return "When the battery stays above \(limitText(kind, rule.threshold)) for \(AlertText.duration(rule.dwell)) while it charges."
    }
    private func resetText(_ kind: AlertKind, _ reset: Double) -> String {
        switch kind {
        case .heat: return "Ready again below \(limitText(kind, reset))."
        case .diskSpace: return "Ready again above \(limitText(kind, reset)) free."
        case .lowBattery: return "Ready again above \(limitText(kind, reset))."
        case .chargerDisconnected: return "Ready again when the charger is connected."
        case .driveHealth: return "Ready again after a fresh check reports no problems."
        case .busyApp: return "Ready again when that app drops below \(limitText(kind, reset))."
        case .memoryPressure: return "Ready again after \(AlertText.duration(AlertEngine.memoryRecovery)) back to normal."
        case .batteryWarm: return "Ready again below \(limitText(kind, reset)). A reminder, not a sign of damage."
        // Not a rule card: it lives on the Screen Glow card (B10 step 3) and has no reset line.
        case .chargerConnected: return ""
        }
    }
    private func lastText(_ record: AlertRecord?) -> String {
        guard let record else { return "Last alert: none yet" }
        let what: String
        switch record.outcome {
        case .sending: what = "sending…"
        case .sent: what = "sent"
        case .muted: what = "not shown: muted"
        case .notPermitted: what = "not shown: notifications are off"
        case .failed: what = "couldn't be shown"
        }
        return "Last alert: " + [record.subject, formatTime(record.at), what].compactMap { $0 }.joined(separator: ", ")
    }

    /// The preset choices plus the saved value, so a saved custom limit is never hidden.
    /// Titles show up to one decimal, and more only until every value reads differently.
    private func fill(_ popup: NSPopUpButton, choices: [Double], current: Double, title: (Double, Int) -> String) {
        let values = Array(Set(choices + [current])).sorted()
        var titles = values.map { title($0, 1) }
        for decimals in 2...6 where Set(titles).count != titles.count { titles = values.map { title($0, decimals) } }
        if Set(titles).count != titles.count { titles = zip(values, titles).map { "\($1) (\($0))" } }
        if popup.itemArray.compactMap({ $0.representedObject as? Double }) != values || popup.itemTitles != titles {
            // Menu items are added directly: adding by title would drop one with the same title.
            popup.removeAllItems()
            for (value, text) in zip(values, titles) {
                let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                item.representedObject = value
                popup.menu?.addItem(item)
            }
        }
        popup.selectItem(at: popup.itemArray.firstIndex { $0.representedObject as? Double == current } ?? -1)
    }

    // MARK: - Building

    private func build() {
        let title = NSTextField(labelWithString: "Alerts")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("alerts.header.title")
        let subtitle = NSTextField(labelWithString: "Get a notification when something needs attention")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor
        errorLabel.isHidden = true
        readOnlyLabel.isHidden = true

        var cards: [AlertKind: NSView] = [:]
        for rule in Self.rules { cards[rule.kind] = ruleCard(rule) }
        let left = column([AlertKind.heat, .diskSpace, .lowBattery, .batteryWarm, .driveHealth].compactMap { cards[$0] })
        let right = column([AlertKind.memoryPressure, .chargerDisconnected, .busyApp].compactMap { cards[$0] }
                           + [notificationsCard(), glowCard()])
        let columns = NSStackView(views: [left, right])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 16
        // Only the taller column sets the height; the shorter one keeps its cards' own heights.
        columns.setHuggingPriority(.init(1), for: .vertical)

        let content = NSStackView(views: [title, subtitle, errorLabel, readOnlyLabel, columns])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(20, after: subtitle)
        content.setCustomSpacing(12, after: readOnlyLabel)
        content.setCustomSpacing(16, after: columns)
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
            columns.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64),
            errorLabel.widthAnchor.constraint(equalTo: columns.widthAnchor),
            readOnlyLabel.widthAnchor.constraint(equalTo: columns.widthAnchor)
        ])
    }

    private func ruleCard(_ rule: Rule) -> NSView {
        let id = "alerts.\(rule.kind.rawValue)"
        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.setAccessibilityIdentifier("\(id).enabled")
        toggle.setAccessibilityLabel("\(rule.title) alert")
        toggle.identifier = NSUserInterfaceItemIdentifier(rule.kind.rawValue)
        wire(toggle, #selector(enabledChanged(_:)))
        switches[rule.kind] = toggle
        let title = Self.label(rule.title, id: "\(id).title", weight: .semibold)
        var rows: [NSView] = [row(title, [toggle])]

        if let words = rule.words {
            let limit = popup(id: "\(id).threshold", label: "\(rule.title) limit", kind: rule.kind, action: #selector(limitChanged(_:)))
            let wait = popup(id: "\(id).dwell", label: "\(rule.title) wait", kind: rule.kind, action: #selector(waitChanged(_:)))
            limitPopups[rule.kind] = limit; waitPopups[rule.kind] = wait
            let sentence = NSStackView(views: [Self.label(words.0, id: "\(id).words.limit"), limit,
                                               Self.label(words.1, id: "\(id).words.wait"), wait])
            sentence.orientation = .horizontal
            sentence.alignment = .centerY
            sentence.spacing = 6
            rows.append(sentence)
        }
        if let detail = rule.detail {
            let label = Self.wrapping(detail, id: "\(id).detail", color: rule.words == nil ? .labelColor : .secondaryLabelColor)
            detailLabels[rule.kind] = label
            rows.append(label)
        }
        if rule.kind == .batteryWarm {
            warmUnavailableLabel.isHidden = true
            rows.append(warmUnavailableLabel)
        }
        let reset = Self.wrapping("", id: "\(id).reset", color: .secondaryLabelColor)
        let last = Self.wrapping("", id: "\(id).last", color: .secondaryLabelColor)
        resetLabels[rule.kind] = reset; lastLabels[rule.kind] = last
        rows += [reset, last]
        return card(rows: rows, id: "alerts.card.\(rule.kind.rawValue)", label: rule.title)
    }

    private func notificationsCard() -> NSView {
        settingsButton.bezelStyle = .rounded
        settingsButton.controlSize = .small
        settingsButton.setAccessibilityIdentifier("alerts.permission.settings")
        wire(settingsButton, #selector(openSettings(_:)))
        muteButton.bezelStyle = .rounded
        muteButton.controlSize = .small
        muteButton.setAccessibilityIdentifier("alerts.mute.button")
        wire(muteButton, #selector(toggleMute(_:)))
        let heading = Self.label("Notifications", id: "alerts.notifications.title", weight: .semibold)
        // The charger alerts have no cooldown (B10, owner decision Q5).
        let cooldown = Self.wrapping("After an alert, the same alert waits 30 minutes before it can show again. Charger alerts show every time.",
                                     id: "alerts.note.cooldown", color: .secondaryLabelColor)
        let reading = Self.wrapping("An alert that is on keeps reading its value, even when that item is hidden from the menu bar.",
                                    id: "alerts.note.reading", color: .secondaryLabelColor)
        return card(rows: [heading, permissionLabel, settingsButton, row(muteLabel, [muteButton]), cooldown, reading],
                    id: "alerts.card.notifications", label: "Notifications")
    }

    /// B10: the glow on the screen edges. It needs no notification permission.
    private func glowCard() -> NSView {
        glowSwitch.controlSize = .small
        glowSwitch.setAccessibilityIdentifier("alerts.glow.enabled")
        glowSwitch.setAccessibilityLabel("Screen Glow")
        wire(glowSwitch, #selector(glowEnabledChanged(_:)))
        glowStrength.controlSize = .small
        glowStrength.setAccessibilityIdentifier("alerts.glow.strength")
        glowStrength.setAccessibilityLabel("Screen Glow strength")
        glowStrength.removeAllItems()
        for (strength, title) in [(GlowStrength.subtle, "Subtle"), (.medium, "Medium"), (.bold, "Bold")] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = strength.rawValue
            glowStrength.menu?.addItem(item)
        }
        wire(glowStrength, #selector(glowStrengthChanged(_:)))
        glowCharger.controlSize = .small
        glowCharger.setAccessibilityIdentifier("alerts.glow.chargerConnected")
        wire(glowCharger, #selector(glowChargerChanged(_:)))
        glowEveryDisplay.controlSize = .small
        glowEveryDisplay.setAccessibilityIdentifier("alerts.glow.everyDisplay")
        wire(glowEveryDisplay, #selector(glowEveryDisplayChanged(_:)))
        for box in [glowCharger, glowEveryDisplay] { box.font = .systemFont(ofSize: 13) }

        let title = Self.label("Screen Glow", id: "alerts.glow.title", weight: .semibold)
        return card(rows: [
            row(title, [glowSwitch]),
            Self.wrapping("Glow the screen edges when an alert shows.", id: "alerts.glow.detail", color: .labelColor),
            Self.wrapping("Works even when notifications are turned off.", id: "alerts.glow.note", color: .secondaryLabelColor),
            row(Self.label("Strength", id: "alerts.glow.strength.title"), [glowStrength]),
            glowCharger,
            Self.wrapping("Green, with no notification.", id: "alerts.glow.chargerConnected.note", color: .secondaryLabelColor),
            glowEveryDisplay,
            Self.wrapping("Off: only the display with the mouse pointer.", id: "alerts.glow.everyDisplay.note", color: .secondaryLabelColor)
        ], id: "alerts.card.glow", label: "Screen Glow")
    }

    // MARK: - Pieces

    private func column(_ cards: [NSView]) -> NSStackView {
        let stack = NSStackView(views: cards)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        for card in cards { card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func card(rows: [NSView], id: String, label: String) -> NSView {
        let card = OverviewCardView(id: id)
        card.setAccessibilityLabel(label)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ]
        constraints += rows.filter { !($0 is NSButton) }.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
        return card
    }

    /// A title on the left and controls on the right.
    private func row(_ title: NSView, _ controls: [NSView]) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [title, spacer] + controls)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }

    private func popup(id: String, label: String, kind: AlertKind, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.setAccessibilityIdentifier(id)
        popup.setAccessibilityLabel(label)
        popup.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
        wire(popup, action)
        return popup
    }

    private func wire(_ control: NSControl, _ action: Selector) {
        control.target = self
        control.action = action
    }

    private static func label(_ text: String, id: String, weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: weight)
        label.setAccessibilityIdentifier(id)
        return label
    }

    private static func wrapping(_ text: String, id: String, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = color
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.setAccessibilityIdentifier(id)
        return label
    }

    /// Tab order follows the rules top to bottom, then the notification controls and
    /// the screen glow, then back out to the window's sidebar. Hidden controls are skipped.
    private func updateKeyOrder() {
        var order: [NSView] = []
        for rule in Self.rules {
            order += [switches[rule.kind], limitPopups[rule.kind], waitPopups[rule.kind]].compactMap { $0 }
        }
        if !settingsButton.isHidden { order.append(settingsButton) }
        order.append(muteButton)
        order += [glowSwitch, glowStrength, glowCharger, glowEveryDisplay]
        for (index, view) in order.enumerated() {
            view.nextKeyView = index + 1 < order.count ? order[index + 1] : (exitKeyView ?? order[0])
        }
        keyOrder = order
    }

    // MARK: - Actions

    private func kind(_ sender: NSControl) -> AlertKind? { sender.identifier.flatMap { AlertKind(rawValue: $0.rawValue) } }
    @objc private func enabledChanged(_ sender: NSSwitch) {
        guard let kind = kind(sender) else { return }
        onRequest(.enabled(kind, sender.state == .on))
    }
    @objc private func limitChanged(_ sender: NSPopUpButton) {
        guard let kind = kind(sender), let value = sender.selectedItem?.representedObject as? Double else { return }
        onRequest(.threshold(kind, value))
    }
    @objc private func waitChanged(_ sender: NSPopUpButton) {
        guard let kind = kind(sender), let value = sender.selectedItem?.representedObject as? Double else { return }
        onRequest(.dwell(kind, value))
    }
    @objc private func glowEnabledChanged(_ sender: NSSwitch) { onRequest(.glowEnabled(sender.state == .on)) }
    @objc private func glowStrengthChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let strength = GlowStrength(rawValue: raw) else { return }
        onRequest(.glowStrength(strength))
    }
    @objc private func glowChargerChanged(_ sender: NSButton) { onRequest(.enabled(.chargerConnected, sender.state == .on)) }
    @objc private func glowEveryDisplayChanged(_ sender: NSButton) { onRequest(.glowEveryDisplay(sender.state == .on)) }
    @objc private func toggleMute(_ sender: NSButton) { onRequest(.toggleMute) }
    @objc private func openSettings(_ sender: NSButton) { onRequest(.openSettings) }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

}

extension TopbarView: TabLoopPage {}

/// Binds the Alerts page to the app's alerts while it is shown. A refused
/// change shows a message and the page re-renders the real settings.
final class AlertsPageController {
    let view: AlertsView
    private let alerts: () -> AlertsController?
    private let unit: () -> String
    private let openSettings: () -> Void
    private let startTicker: (Double, @escaping () -> Void) -> (() -> Void)
    private var bound: AlertsController?
    private var observer: UInt64?
    private var stopTicker: (() -> Void)?
    private var attached = false

    init(alerts: @escaping () -> AlertsController?, unit: @escaping () -> String,
         formatTime: @escaping (Date) -> String = AlertsPageController.clockTime,
         openSettings: @escaping () -> Void = AlertsPageController.openNotificationSettings,
         startTicker: @escaping (Double, @escaping () -> Void) -> (() -> Void) = AlertsPageController.timer) {
        view = AlertsView()
        self.alerts = alerts; self.unit = unit
        self.openSettings = openSettings; self.startTicker = startTicker
        view.formatTime = formatTime
        view.onRequest = { [weak self] in self?.handle($0) }
    }

    /// Showing the page re-checks the permission (it may have changed in System
    /// Settings) and keeps the mute state current while shown.
    func attach() {
        detach()
        attached = true
        view.showError(nil)
        if let owner = alerts() {
            bound = owner
            observer = owner.observe { [weak self] in self?.render() }
            owner.refreshPermission()
        }
        // Permission may be turned on in System Settings while the page stays open.
        stopTicker = startTicker(15) { [weak self] in
            self?.bound?.refreshPermission()
            self?.render()
        }
        render()
    }

    /// Alerts bound after the page was shown take effect at once.
    func ownersChanged() { if attached { attach() } }

    func detach() {
        attached = false
        if let observer { bound?.removeObserver(observer) }
        observer = nil; bound = nil
        stopTicker?(); stopTicker = nil
    }

    private func render() {
        guard let owner = bound else {
            return view.render(AlertsPageState(settings: nil, permission: .notDetermined, mutedUntil: nil,
                                               records: [:], readOnly: false, unit: unit()))
        }
        var records: [AlertKind: AlertRecord] = [:]
        for kind in AlertKind.allCases { records[kind] = owner.last(kind) }
        view.render(AlertsPageState(settings: owner.settings, permission: owner.permission,
                                    mutedUntil: owner.isMuted ? owner.mutedUntil : nil,
                                    records: records, readOnly: owner.readOnly, unit: unit(),
                                    batteryTemperatureUnavailable: owner.batteryTemperatureUnavailable))
    }

    private func handle(_ request: AlertsPageRequest) {
        guard let owner = bound else { return }
        var settings = owner.settings
        switch request {
        case .enabled(let kind, let on): settings[kind].enabled = on
        case .threshold(let kind, let value):
            settings[kind].threshold = value
            settings[kind].reset = AlertsView.reset(for: kind, threshold: value)
        case .dwell(let kind, let value): settings[kind].dwell = value
        case .glowEnabled(let on): settings.glow.enabled = on
        case .glowStrength(let strength): settings.glow.strength = strength
        case .glowEveryDisplay(let on): settings.glow.everyDisplay = on
        case .toggleMute:
            if owner.isMuted { owner.unmute() } else { owner.mute(for: 3_600) }
            return render()
        case .openSettings:
            return openSettings()
        }
        do {
            try owner.update(settings)
            view.showError(nil)
        } catch {
            NSLog("Haris: Alerts page change refused: %@", "\(error)")
            view.showError(Self.message(error))
        }
        render()
    }

    static func message(_ error: Error) -> String {
        if (error as? AlertSettingsFailure) == .unsupported {
            return "These alerts were saved by a newer Haris version and can't be changed here."
        }
        return "The change couldn't be saved. Your alerts are unchanged; you can try again."
    }

    static func clockTime(_ date: Date) -> String { DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short) }
    static func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
    static func timer(_ seconds: Double, _ tick: @escaping () -> Void) -> (() -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in tick() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }
}

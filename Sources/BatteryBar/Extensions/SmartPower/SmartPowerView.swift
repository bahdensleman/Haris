import AppKit

/// The Smart Power view (Issue #225), shown in place of the Extensions gallery:
/// a status card with Stop, keep-awake choices by hand, the automatic rules, and
/// the card of what keeps the Mac awake (B6, Issue #456). It follows the
/// app's SmartPowerController while shown. Confined to the main thread.
final class SmartPowerView: NSView {
    private let backButton = NSButton(title: "Extensions", target: nil, action: nil)
    private let statusIcon = NSImageView()
    private let statusTitle = NSTextField(labelWithString: "")
    private let statusDetail = NSTextField(wrappingLabelWithString: "")
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private var keepButtons: [NSButton] = []
    private let displaySwitch = NSSwitch()
    private let downloadsSwitch = NSSwitch()
    private let chargerSwitch = NSSwitch()
    private let stopBelowPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let power: () -> SmartPowerController?
    private let back: () -> Void
    private let formatTime: (Date) -> String
    private let now: () -> Date
    private let startTicker: (Double, @escaping () -> Void) -> (() -> Void)
    private var observed: (controller: SmartPowerController, id: UInt64)?
    private var stopTicker: (() -> Void)?
    /// Between start and stop: the page is shown.
    private var running = false
    /// What keeps the Mac awake; nil without a source (tests and previews).
    private let awakeCard: AwakeCardView?
    /// Where Tab enters the view: the back link.
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { chainKeys() } }

    init(power: @escaping () -> SmartPowerController?, back: @escaping () -> Void,
         formatTime: @escaping (Date) -> String = SmartPowerView.clockTime, now: @escaping () -> Date = Date.init,
         startTicker: @escaping (Double, @escaping () -> Void) -> (() -> Void) = SmartPowerView.timer,
         awake: AwakeEnvironment? = nil) {
        self.power = power; self.back = back
        self.formatTime = formatTime; self.now = now; self.startTicker = startTicker
        awakeCard = awake.map { AwakeCardView(keepers: AwakeKeepers(environment: $0)) }
        super.init(frame: .zero)
        setAccessibilityIdentifier("smartPower.root")
        build()
        render()
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// Shown: follows the app's Smart Power, and keeps the time left current.
    func start() {
        running = true
        awakeCard?.start()
        guard observed == nil, let controller = power() else { return render() }
        observed = (controller, controller.observe { [weak self] in self?.render() })
        stopTicker = startTicker(30) { [weak self] in self?.render() }
        render()
    }
    func stop() {
        running = false
        awakeCard?.stop()
        if let observed { observed.controller.removeObserver(observed.id) }
        observed = nil
        stopTicker?(); stopTicker = nil
    }
    func ownersChanged() {
        // A view in a closed window stays in it; only a shown page starts again.
        let following = running
        stop()
        if following { start() } else { render() }
    }

    private var controller: SmartPowerController? { observed?.controller ?? power() }

    func render() {
        let status = observed?.controller.status ?? .sleepsNormally
        let settings = controller?.settings ?? SmartPowerSettings()
        let (title, detail) = Self.words(status, settings: settings, now: now(), formatTime: formatTime)
        statusTitle.stringValue = title
        statusDetail.stringValue = detail
        let awake: Bool
        switch status {
        case .awake, .awakeForDownloads: awake = true
        default: awake = false
        }
        statusIcon.image = NSImage(systemSymbolName: awake ? "cup.and.saucer" : "moon", accessibilityDescription: nil)
        statusIcon.contentTintColor = awake ? .systemGreen : .secondaryLabelColor
        // A session by hand can be stopped even while it waits for the charger.
        stopButton.isHidden = !(observed?.controller.hasSession ?? false)
        displaySwitch.state = settings.keepDisplayOn ? .on : .off
        downloadsSwitch.state = settings.whileDownloading ? .on : .off
        chargerSwitch.state = settings.onlyOnCharger ? .on : .off
        let index = SmartPowerSettings.stopChoices.firstIndex(of: settings.stopBelow)
        stopBelowPopup.selectItem(at: index ?? -1)
        let editable = controller != nil
        for control in [displaySwitch, downloadsSwitch, chargerSwitch, stopBelowPopup] as [NSControl] { control.isEnabled = editable }
        chainKeys()
    }

    /// The status card's two lines.
    static func words(_ status: SmartPowerStatus, settings: SmartPowerSettings, now: Date,
                      formatTime: (Date) -> String) -> (String, String) {
        let sleeps = "Your Mac sleeps normally"
        func display(_ on: Bool) -> String { on ? "The display stays on." : "The display can sleep." }
        switch status {
        case .sleepsNormally: return (sleeps, "Choose how long to keep it awake.")
        case .awake(let until?, let on):
            return ("Keeping your Mac awake until \(formatTime(until))", "\(left(until.timeIntervalSince(now))) \(display(on))")
        case .awake(nil, let on): return ("Keeping your Mac awake until you stop it", display(on))
        case .awakeForDownloads(let on): return ("Keeping your Mac awake while downloads run", display(on))
        case .waitingForCharger: return ("Waiting for the charger", "Smart Power keeps your Mac awake only on the charger.")
        case .stoppedLowBattery(let limit):
            return ("Stopped to save the battery", "The battery fell below \(AlertText.percent(limit)).")
        case .refused: return (sleeps, "macOS didn't allow keeping your Mac awake. Try again.")
        case .checkingPower: return ("Checking the power source", "Smart Power starts in a moment.")
        }
    }
    /// "2 h left", "1 h 52 min left", "1 min left"; minutes round up.
    static func left(_ seconds: Double) -> String {
        let minutes = max(1, Int((max(0, seconds) / 60).rounded(.up)))
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return "\(rest) min left." }
        return rest == 0 ? "\(hours) h left." : "\(hours) h \(rest) min left."
    }

    // MARK: - Building

    private func build() {
        backButton.bezelStyle = .inline
        backButton.isBordered = false
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.imagePosition = .imageLeading
        backButton.contentTintColor = .controlAccentColor
        backButton.setAccessibilityIdentifier("smartPower.back")
        backButton.setAccessibilityLabel("Back to Extensions")
        wire(backButton, #selector(backClicked(_:)))

        let title = NSTextField(labelWithString: "Smart Power")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("smartPower.title")
        let heading = NSStackView(views: [title])
        heading.spacing = 10
        heading.alignment = .centerY
        let subtitle = NSTextField(labelWithString: "Keep your Mac awake when you need it")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setAccessibilityIdentifier("smartPower.subtitle")

        let lid = NSTextField(wrappingLabelWithString: "Closing the lid still puts your Mac to sleep, unless an external display is connected.")
        lid.font = .systemFont(ofSize: 12)
        lid.textColor = .secondaryLabelColor
        lid.setAccessibilityIdentifier("smartPower.lidNote")

        let cards = NSStackView(views: [keepCard(), automaticCard()])
        cards.orientation = .horizontal
        cards.distribution = .fillEqually
        cards.alignment = .top
        cards.spacing = 14
        cards.setHuggingPriority(.init(1), for: .vertical)

        let status = statusCard()
        let content = NSStackView(views: [backButton, heading, subtitle, status, cards, lid] + (awakeCard.map { [$0] } ?? []))
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(12, after: backButton)
        content.setCustomSpacing(20, after: subtitle)
        content.setCustomSpacing(14, after: status)
        content.setCustomSpacing(14, after: cards)
        content.setCustomSpacing(18, after: lid)
        content.translatesAutoresizingMaskIntoConstraints = false
        // The page scrolls when the awake card's list makes it taller than the window.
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
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 32),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -32),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24),
            status.widthAnchor.constraint(equalTo: content.widthAnchor),
            cards.widthAnchor.constraint(equalTo: content.widthAnchor),
            lid.widthAnchor.constraint(equalTo: content.widthAnchor)
        ])
        awakeCard?.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    private func statusCard() -> NSView {
        statusIcon.symbolConfiguration = .init(pointSize: 22, weight: .regular)
        statusIcon.setAccessibilityElement(false)
        statusTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        statusTitle.setAccessibilityIdentifier("smartPower.status.title")
        statusDetail.font = .systemFont(ofSize: 13)
        statusDetail.textColor = .secondaryLabelColor
        statusDetail.setAccessibilityIdentifier("smartPower.status.detail")
        stopButton.bezelStyle = .rounded
        stopButton.setAccessibilityIdentifier("smartPower.stop")
        stopButton.setAccessibilityLabel("Stop keeping your Mac awake")
        wire(stopButton, #selector(stopClicked(_:)))
        let words = NSStackView(views: [statusTitle, statusDetail])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [statusIcon, words, NSView(), stopButton])
        row.alignment = .centerY
        row.spacing = 12
        return card(row, id: "smartPower.card.status")
    }

    private func keepCard() -> NSView {
        let heading = Self.label("Keep Awake Now", id: "smartPower.keep.title", weight: .semibold)
        let names = ["1 hour", "2 hours", "4 hours", "Until I stop it"]
        keepButtons = zip(SmartPowerSettings.durations, names).map { seconds, name in
            let button = NSButton(title: name, target: nil, action: nil)
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.tag = seconds.map(Int.init) ?? 0
            button.setAccessibilityIdentifier("smartPower.keep.\(seconds.map { String(Int($0)) } ?? "forever")")
            button.setAccessibilityLabel("Keep awake: \(name)")
            wire(button, #selector(keepClicked(_:)))
            return button
        }
        let first = NSStackView(views: Array(keepButtons.prefix(3)))
        first.spacing = 6
        let choices = NSStackView(views: [first, keepButtons[3]])
        choices.orientation = .vertical
        choices.alignment = .leading
        choices.spacing = 6
        let display = row("Keep the display on", id: "smartPower.display", control: displaySwitch, action: #selector(displayChanged(_:)))
        let stack = NSStackView(views: [heading, choices, display])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        display.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return card(stack, id: "smartPower.card.keep")
    }

    private func automaticCard() -> NSView {
        let heading = Self.label("Automatic", id: "smartPower.automatic.title", weight: .semibold)
        let downloads = row("While a download is running", id: "smartPower.downloads", control: downloadsSwitch,
                            action: #selector(downloadsChanged(_:)))
        let charger = row("Only on the charger", id: "smartPower.charger", control: chargerSwitch, action: #selector(chargerChanged(_:)))
        stopBelowPopup.controlSize = .small
        for choice in SmartPowerSettings.stopChoices {
            let item = NSMenuItem(title: choice > 0 ? AlertText.percent(choice) : "Never", action: nil, keyEquivalent: "")
            item.representedObject = choice
            stopBelowPopup.menu?.addItem(item)
        }
        let limit = row("Stop below", id: "smartPower.stopBelow", control: stopBelowPopup, action: #selector(stopBelowChanged(_:)))
        stopBelowPopup.setAccessibilityLabel("Stop below this battery level")
        let stack = NSStackView(views: [heading, downloads, charger, limit])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for line in [downloads, charger, limit] { line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return card(stack, id: "smartPower.card.automatic")
    }

    /// A label on the left and its control on the right.
    private func row(_ text: String, id: String, control: NSControl, action: Selector) -> NSView {
        let label = Self.label(text, id: "\(id).label")
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityIdentifier(id)
        control.setAccessibilityLabel(text)
        if let toggle = control as? NSSwitch { toggle.controlSize = .small }
        wire(control, action)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let line = NSStackView(views: [label, spacer, control])
        line.alignment = .centerY
        line.spacing = 6
        return line
    }

    private func card(_ content: NSView, id: String) -> NSView {
        let card = ExtensionsView.CardView()
        card.setAccessibilityIdentifier(id)
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        return card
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

    /// Tab: back, Stop when shown, the four choices, the display, then the rules, then out of the page.
    private func chainKeys() {
        var chain: [NSView] = [backButton]
        if !stopButton.isHidden { chain.append(stopButton) }
        chain += keepButtons
        chain += [displaySwitch, downloadsSwitch, chargerSwitch, stopBelowPopup]
        for (view, next) in zip(chain, chain.dropFirst()) { view.nextKeyView = next }
        chain.last?.nextKeyView = exitKeyView
    }

    // MARK: - Actions

    private func change(_ edit: (inout SmartPowerSettings) -> Void) {
        guard let controller else { return }
        var settings = controller.settings
        edit(&settings)
        controller.update(settings)
        render()
    }
    @objc private func backClicked(_ sender: Any?) { back() }
    @objc private func stopClicked(_ sender: Any?) { controller?.stop(); render() }
    @objc private func keepClicked(_ sender: NSButton) {
        controller?.keepAwake(for: sender.tag > 0 ? Double(sender.tag) : nil)
        render()
    }
    @objc private func displayChanged(_ sender: NSSwitch) { change { $0.keepDisplayOn = sender.state == .on } }
    @objc private func downloadsChanged(_ sender: NSSwitch) { change { $0.whileDownloading = sender.state == .on } }
    @objc private func chargerChanged(_ sender: NSSwitch) { change { $0.onlyOnCharger = sender.state == .on } }
    @objc private func stopBelowChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? Double else { return }
        change { $0.stopBelow = value }
    }

    static func clockTime(_ date: Date) -> String { DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short) }
    static func timer(_ seconds: Double, _ tick: @escaping () -> Void) -> (() -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: true) { _ in tick() }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
}

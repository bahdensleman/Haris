import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What a control on the Topbar page asks for; the page controller turns it
/// into a shared command. The view itself never saves anything.
enum TopbarPageRequest: Equatable {
    case visible(String, Bool)
    case mode(MenuBarMode)
    case toggleCombined(String)
    case moveCombined(String, Int)
    case interval(SourceID, Double)
}

/// Menu Bar page (code name Topbar): every menu bar setting in one place, drawn in the Overview style.
/// It shows the committed snapshot only; units and Launch at Login live in Settings.
/// All state is confined to the main thread.
final class TopbarView: NSView {
    static let items: [(key: String, title: String)] = [
        ("cpu", "CPU"), ("gpu", "GPU"), ("memory", "RAM"), ("disk", "Disk"),
        ("network", "Network"), ("sensors", "Sensors"), ("battery", "Battery")]
    static let editableRates: [(source: SourceID, title: String)] = [
        (.cpuFast, "CPU"), (.gpuFast, "GPU"), (.memoryFast, "RAM"), (.diskFast, "Disk activity"),
        (.networkFast, "Network speed"), (.sensors, "Temperature and fans"), (.batteryCharge, "Battery charge")]
    static let fixedRates: [(source: SourceID, title: String)] = [
        (.batteryHealth, "Battery health"), (.diskCapacity, "Disk space"),
        (.networkDetail, "Network details"), (.processDetail, "Top processes")]
    static let rateChoices: [Double] = [1, 2, 5, 10, 30, 60]

    var onRequest: (TopbarPageRequest) -> Void = { _ in }
    var firstControl: NSView? { keyOrder.first }
    private(set) var combinedKeysInDisplayOrder: [String] = []

    private let errorLabel = TopbarView.wrapping("", id: "topbar.error", color: .systemRed)
    private let mode = NSSegmentedControl(labels: ["Separate", "Combined"], trackingMode: .selectOne, target: nil, action: nil)
    private var visibleSwitches: [String: NSSwitch] = [:]
    private let combinedList = NSStackView()
    private var combinedRows: [String: NSView] = [:]
    private var includeBoxes: [String: NSButton] = [:]
    private var earlierButtons: [String: NSButton] = [:]
    private var laterButtons: [String: NSButton] = [:]
    private var ratePopups: [SourceID: NSPopUpButton] = [:]
    private var actualLabels: [SourceID: NSTextField] = [:]
    private var fixedLabels: [SourceID: NSTextField] = [:]
    private var keyOrder: [NSView] = []
    /// Where Tab goes after the last control; the window shell sets it to its sidebar.
    weak var exitKeyView: NSView? { didSet { updateKeyOrder() } }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("topbar.root")
        build()
        render(nil)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    // MARK: - Rendering

    /// Show the committed settings; nil means no command owner yet, so nothing is editable.
    func render(_ snapshot: TopbarSnapshot?) {
        let available = snapshot != nil
        let schema = snapshot?.schema ?? PreferencesSchema()
        for (key, toggle) in visibleSwitches {
            let shown = schema.visible.contains(key)
            toggle.state = shown ? .on : .off
            toggle.isEnabled = available && !(shown && schema.visible.count <= 1)
        }
        mode.selectedSegment = snapshot?.mode == .combined ? 1 : 0
        mode.isEnabled = available

        let included = schema.combinedOrder.filter { combinedRows[$0] != nil }
        combinedKeysInDisplayOrder = included + Self.items.map(\.key).filter { !included.contains($0) }
        for row in combinedList.arrangedSubviews { combinedList.removeArrangedSubview(row); row.removeFromSuperview() }
        for key in combinedKeysInDisplayOrder {
            guard let row = combinedRows[key] else { continue }
            combinedList.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: combinedList.widthAnchor).isActive = true
            let index = included.firstIndex(of: key)
            includeBoxes[key]?.state = index != nil ? .on : .off
            includeBoxes[key]?.isEnabled = available && !(index != nil && included.count <= 1)
            earlierButtons[key]?.isEnabled = available && (index ?? 0) > 0
            laterButtons[key]?.isEnabled = available && index.map { $0 < included.count - 1 } ?? false
        }

        for (source, popup) in ratePopups {
            let rate = snapshot?.rates[source]
            let requested = rate?.requested ?? SourceCapability.forSource(source).minimumInterval
            Self.fill(popup, current: requested)
            popup.isEnabled = available
            let actual = actualLabels[source]
            if let rate, rate.effective > rate.requested {
                actual?.stringValue = "Actual: every \(Self.interval(rate.effective)), the fastest this reading allows"
                actual?.isHidden = false
            } else {
                actual?.stringValue = ""; actual?.isHidden = true
            }
        }
        for (source, label) in fixedLabels {
            let capability = SourceCapability.forSource(source)
            let seconds = snapshot?.rates[source]?.effective ?? capability.minimumInterval
            label.stringValue = capability.onDemandOnly ? "On demand"
                : seconds == 86_400 ? "Once a day" : "Every \(Self.interval(seconds))"
        }
        updateKeyOrder()
    }

    /// One message line for a change that didn't happen; nil clears it.
    func showError(_ message: String?) {
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = message == nil
    }

    // MARK: - Building

    private func build() {
        let title = NSTextField(labelWithString: "Menu Bar")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("topbar.header.title")
        let subtitle = NSTextField(labelWithString: "Choose what the menu bar shows")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor
        errorLabel.isHidden = true

        let left = column([modeCard(), itemsCard(), combinedCard()])
        let right = column([ratesCard(), orderCard()])
        let columns = NSStackView(views: [left, right])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 16

        let content = NSStackView(views: [title, subtitle, errorLabel, columns])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(20, after: subtitle)
        content.setCustomSpacing(12, after: errorLabel)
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
            errorLabel.widthAnchor.constraint(equalTo: columns.widthAnchor)
        ])
    }

    private func modeCard() -> NSView {
        mode.setAccessibilityIdentifier("topbar.mode")
        mode.setAccessibilityLabel("Menu bar mode")
        wire(mode, #selector(modeChanged(_:)))
        let note = Self.wrapping("Separate shows one item per reading. Combined shows the readings you pick in one item.",
                                 id: "topbar.mode.note", color: .secondaryLabelColor)
        return card("Menu Bar Mode", id: "topbar.card.mode", rows: [mode, note])
    }

    private func itemsCard() -> NSView {
        let rows = Self.items.map { item -> NSView in
            let toggle = NSSwitch()
            toggle.controlSize = .small
            toggle.setAccessibilityIdentifier("topbar.visible.\(item.key)")
            toggle.setAccessibilityLabel("Show \(item.title) in the menu bar")
            toggle.identifier = NSUserInterfaceItemIdentifier(item.key)
            wire(toggle, #selector(visibleChanged(_:)))
            visibleSwitches[item.key] = toggle
            return row(Self.label(item.title, id: "topbar.item.\(item.key)"), [toggle])
        }
        let note = Self.wrapping("Used in Separate mode. At least one item stays visible.",
                                 id: "topbar.items.note", color: .secondaryLabelColor)
        return card("Menu Bar Items", id: "topbar.card.items", rows: rows + [note])
    }

    private func combinedCard() -> NSView {
        combinedList.orientation = .vertical
        combinedList.alignment = .leading
        combinedList.spacing = 4
        for item in Self.items {
            let include = NSButton(checkboxWithTitle: item.title, target: nil, action: nil)
            include.setAccessibilityIdentifier("topbar.combined.include.\(item.key)")
            include.setAccessibilityLabel("Include \(item.title) in the combined item")
            include.identifier = NSUserInterfaceItemIdentifier(item.key)
            wire(include, #selector(includeChanged(_:)))
            let earlier = arrow("chevron.up", "Move \(item.title) earlier", id: "topbar.combined.earlier.\(item.key)", key: item.key, action: #selector(moveEarlier(_:)))
            let later = arrow("chevron.down", "Move \(item.title) later", id: "topbar.combined.later.\(item.key)", key: item.key, action: #selector(moveLater(_:)))
            includeBoxes[item.key] = include; earlierButtons[item.key] = earlier; laterButtons[item.key] = later
            combinedRows[item.key] = row(include, [earlier, later])
        }
        let note = Self.wrapping("Used in Combined mode, left to right in this order.",
                                 id: "topbar.combined.note", color: .secondaryLabelColor)
        return card("Combined Item", id: "topbar.card.combined", rows: [combinedList, note])
    }

    private func ratesCard() -> NSView {
        var rows: [NSView] = []
        for rate in Self.editableRates {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.controlSize = .small
            popup.setAccessibilityIdentifier("topbar.rate.\(rate.source.rawValue)")
            popup.setAccessibilityLabel("\(rate.title) refresh interval")
            popup.identifier = NSUserInterfaceItemIdentifier(rate.source.rawValue)
            wire(popup, #selector(intervalChanged(_:)))
            ratePopups[rate.source] = popup
            let actual = Self.wrapping("", id: "topbar.rate.\(rate.source.rawValue).actual", color: .secondaryLabelColor)
            actual.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            actualLabels[rate.source] = actual
            rows.append(row(Self.label(rate.title, id: "topbar.rate.\(rate.source.rawValue).title"), [popup]))
            rows.append(actual)
        }
        let fixedTitle = Self.wrapping("Slow readings keep their own pace:", id: "topbar.rate.fixed.title", color: .secondaryLabelColor)
        rows.append(fixedTitle)
        for rate in Self.fixedRates {
            let value = Self.label("", id: "topbar.rate.\(rate.source.rawValue)", color: .secondaryLabelColor)
            value.setAccessibilityLabel("\(rate.title) refresh interval")
            fixedLabels[rate.source] = value
            rows.append(row(Self.label(rate.title, id: "topbar.rate.\(rate.source.rawValue).title"), [value]))
        }
        return card("Refresh Rates", id: "topbar.card.rates", rows: rows)
    }

    private func orderCard() -> NSView {
        let note = Self.wrapping("To reorder separate items, hold ⌘ and drag them in the menu bar. macOS remembers where they are; Haris doesn't read or change their positions.",
                                 id: "topbar.order.note", color: .secondaryLabelColor)
        return card("Order", id: "topbar.card.order", rows: [note])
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

    private func card(_ title: String, id: String, rows: [NSView]) -> NSView {
        let card = OverviewCardView(id: id)
        card.setAccessibilityLabel(title)
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let stack = NSStackView(views: [heading] + rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(12, after: heading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ]
        constraints += rows.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) }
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

    private func arrow(_ symbol: String, _ label: String, id: String, key: String, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        let button = NSButton(image: image, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityIdentifier(id)
        button.setAccessibilityLabel(label)
        button.toolTip = label
        button.identifier = NSUserInterfaceItemIdentifier(key)
        wire(button, action)
        return button
    }

    private func wire(_ control: NSControl, _ action: Selector) {
        control.target = self
        control.action = action
    }

    private static func label(_ text: String, id: String, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = color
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

    /// Whole minutes and seconds read plainly; any other saved value is shown
    /// exactly (shortest round-trip form), so distinct values never share a title.
    static func interval(_ seconds: Double) -> String {
        let whole = seconds < 1e9 && seconds == seconds.rounded()
        if whole, seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 { return "\(Int(seconds / 60)) min" }
        if whole { return "\(Int(seconds)) s" }
        return "\(seconds) s"
    }

    /// The preset choices plus the saved value, so a saved custom rate is never hidden.
    private static func fill(_ popup: NSPopUpButton, current: Double) {
        let values = Array(Set(rateChoices + [current])).sorted()
        if popup.itemArray.compactMap({ $0.representedObject as? Double }) != values {
            popup.removeAllItems()
            for value in values {
                popup.addItem(withTitle: interval(value))
                popup.lastItem?.representedObject = value
            }
        }
        popup.selectItem(at: popup.itemArray.firstIndex { $0.representedObject as? Double == current } ?? -1)
    }

    /// Tab order follows the page: left column top to bottom, then the right column,
    /// then back out to the window's sidebar.
    private func updateKeyOrder() {
        var order: [NSView] = [mode]
        order += Self.items.compactMap { visibleSwitches[$0.key] }
        for key in combinedKeysInDisplayOrder {
            order += [includeBoxes[key], earlierButtons[key], laterButtons[key]].compactMap { $0 }
        }
        order += Self.editableRates.compactMap { ratePopups[$0.source] }
        for (index, view) in order.enumerated() {
            view.nextKeyView = index + 1 < order.count ? order[index + 1] : (exitKeyView ?? order[0])
        }
        keyOrder = order
    }

    // MARK: - Actions

    private func key(_ sender: NSControl) -> String? { sender.identifier?.rawValue }
    @objc private func visibleChanged(_ sender: NSSwitch) {
        guard let key = key(sender) else { return }
        onRequest(.visible(key, sender.state == .on))
    }
    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        onRequest(.mode(sender.selectedSegment == 1 ? .combined : .separate))
    }
    @objc private func includeChanged(_ sender: NSButton) {
        guard let key = key(sender) else { return }
        onRequest(.toggleCombined(key))
    }
    @objc private func moveEarlier(_ sender: NSButton) { if let key = key(sender) { onRequest(.moveCombined(key, -1)) } }
    @objc private func moveLater(_ sender: NSButton) { if let key = key(sender) { onRequest(.moveCombined(key, 1)) } }
    @objc private func intervalChanged(_ sender: NSPopUpButton) {
        guard let raw = key(sender), let source = SourceID(rawValue: raw),
              let value = sender.selectedItem?.representedObject as? Double else { return }
        onRequest(.interval(source, value))
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
}

/// Binds the Topbar page to the shared command owner while it is shown.
/// A refused change shows a message and the page re-renders the real settings.
final class TopbarPageController {
    let view = TopbarView()
    private let commands: () -> (any TopbarCommands)?
    private var bound: (any TopbarCommands)?
    private var observer: UInt64?
    private var revision: UInt64?
    private var attached = false

    init(commands: @escaping () -> (any TopbarCommands)?) {
        self.commands = commands
        view.onRequest = { [weak self] in self?.handle($0) }
    }

    func attach() {
        detach()
        attached = true
        view.showError(nil)
        if let owner = commands() {
            bound = owner
            observer = owner.observe { [weak self] _, snapshot in
                guard let self, self.revision.map({ snapshot.revision >= $0 }) ?? true else { return }
                self.revision = snapshot.revision
                self.view.render(snapshot)
            }
            if observer == nil { bound = nil; view.render(nil) }
        } else {
            view.render(nil)
        }
    }

    /// Owners bound after the page was shown take effect at once.
    func ownersChanged() { if attached { attach() } }

    func detach() {
        attached = false
        if let observer { bound?.removeObserver(observer) }
        observer = nil; bound = nil; revision = nil
    }

    private func handle(_ request: TopbarPageRequest) {
        guard let owner = bound, let revision else { return }
        let snapshot = owner.snapshot
        do {
            switch request {
            case .visible(let key, let visible):
                try owner.setVisible(key, visible: visible, expectedRevision: revision)
            case .mode(let mode):
                try modeCommands(owner).setMode(mode, expectedRevision: revision)
            case .toggleCombined(let key):
                var keys = snapshot.schema.combinedOrder
                if let index = keys.firstIndex(of: key) {
                    guard keys.count > 1 else { return view.render(snapshot) }
                    keys.remove(at: index)
                } else {
                    keys.append(key)
                }
                try modeCommands(owner).setCombinedOrder(keys, expectedRevision: revision)
            case .moveCombined(let key, let offset):
                var keys = snapshot.schema.combinedOrder
                guard let index = keys.firstIndex(of: key), keys.indices.contains(index + offset) else { return }
                keys.swapAt(index, index + offset)
                try modeCommands(owner).setCombinedOrder(keys, expectedRevision: revision)
            case .interval(let source, let value):
                try owner.setInterval(source, requested: value, expectedRevision: revision)
            }
            view.showError(nil)
        } catch {
            NSLog("Haris: Topbar page change refused: %@", "\(error)")
            view.showError(Self.message(error))
            view.render(owner.snapshot)
        }
    }

    private func modeCommands(_ owner: any TopbarCommands) throws -> MenuBarModeCommands {
        guard let commands = owner as? MenuBarModeCommands else { throw TopbarCommandFailure.unavailable }
        return commands
    }

    static func message(_ error: Error) -> String {
        switch error as? PreferencesFailure {
        case .recoveryRequired?:
            return "Haris couldn't restore its saved settings after a failed write, so further changes are blocked. Restart Haris after resolving the settings storage problem."
        case .unsupportedSchema?:
            return "These settings were created by a newer Haris version. Open that version to change them."
        case .lastVisible?:
            return "At least one menu bar item must stay visible."
        default:
            return "The change couldn't be saved. Your settings are unchanged; you can try again."
        }
    }
}

import AppKit

/// Smart Power's "Keeping your Mac awake" card (B6, Issue #456): what stops
/// the Mac from sleeping right now, one row per app. It only reads.
final class AwakeCardView: ExtensionsView.CardView {
    private let keepers: AwakeKeepers
    private let rowsStack = NSStackView()
    private let empty = NSTextField(wrappingLabelWithString: "")
    /// Each app's icon is read once.
    private var icons: [String: NSImage?] = [:]

    init(keepers: AwakeKeepers) {
        self.keepers = keepers
        super.init(frame: .zero)
        setAccessibilityIdentifier("smartPower.awake.card")
        let title = Self.label("Keeping your Mac awake", id: "smartPower.awake.title", size: 13, weight: .semibold)
        let heading = NSStackView(views: [title])
        heading.alignment = .firstBaseline
        let subtitle = Self.label("Apps that stop your Mac from sleeping right now.", id: "smartPower.awake.subtitle",
                                  size: 12, color: .secondaryLabelColor)
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 8
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = .secondaryLabelColor
        empty.setAccessibilityIdentifier("smartPower.awake.empty")
        let footer = Self.label("Updates while this page is open.", id: "smartPower.awake.footer", size: 11, color: .secondaryLabelColor)
        let stack = NSStackView(views: [heading, subtitle, rowsStack, empty, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(10, after: subtitle)
        stack.setCustomSpacing(10, after: rowsStack)
        stack.setCustomSpacing(10, after: empty)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            rowsStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            empty.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        keepers.onChange = { [weak self] in self?.render() }
        render()
    }
    required init?(coder: NSCoder) { nil }

    func start() { keepers.start() }
    func stop() { keepers.stop() }

    private func render() {
        let rows = keepers.rows ?? []
        rowsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, row) in rows.enumerated() {
            let line = line(row, index: index)
            rowsStack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        }
        rowsStack.isHidden = rows.isEmpty
        empty.stringValue = "Nothing is keeping your Mac awake. It sleeps on its usual schedule."
        // Before the first read there is nothing to say yet.
        empty.isHidden = keepers.rows?.isEmpty != true
    }

    /// The app's icon, its name with the reason and how long under it, and what it holds.
    private func line(_ row: AwakeRow, index: Int) -> NSView {
        let image: NSImage?
        if let known = icons[row.id] { image = known } else { image = keepers.icon(row.id); icons[row.id] = image }
        let icon = NSImageView(image: image ?? NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 24), icon.heightAnchor.constraint(equalToConstant: 24)])
        let name = Self.label(row.name, id: "smartPower.awake.row.\(index).name", size: 13, weight: .medium)
        let detail = Self.label(row.detail, id: "smartPower.awake.row.\(index).detail", size: 11, color: .secondaryLabelColor)
        for text in [name, detail] {
            text.lineBreakMode = .byTruncatingTail
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let words = NSStackView(views: [name, detail])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 1
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let badge = AppsBadge()
        badge.text = row.keepsScreenOn ? "Keeps the screen on" : "Stops sleep"
        badge.color = row.keepsScreenOn ? .systemYellow : .systemBlue
        badge.setAccessibilityIdentifier("smartPower.awake.row.\(index).badge")
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let line = NSStackView(views: [icon, words, spacer, badge])
        line.alignment = .centerY
        line.spacing = 10
        line.toolTip = row.id.hasPrefix("/") ? row.id : nil
        return line
    }

    private static func label(_ text: String, id: String, size: CGFloat, weight: NSFont.Weight = .regular,
                              color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }
}

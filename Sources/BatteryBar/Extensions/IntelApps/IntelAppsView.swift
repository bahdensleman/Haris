import AppKit

/// The Intel Apps page on the Extensions page (B5, Issue #453): a note about
/// Rosetta's future, three counts, and the apps that need it. Free; it only reads.
final class IntelAppsView: NSView {
    private let backButton = NSButton(title: "Extensions", target: nil, action: nil)
    private let title = OverviewLabel(id: "intelApps.title", font: .systemFont(ofSize: 28, weight: .bold))
    private let subtitle = OverviewLabel(id: "intelApps.subtitle", font: .systemFont(ofSize: 15), color: .secondaryLabelColor)
    private let noteBox = DiskView.NoteBackground()
    private let noteIcon = NSImageView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let tiles = [Tile(id: "need", label: "Need Rosetta"), Tile(id: "running", label: "Running with it now"),
                         Tile(id: "native", label: "Built for Apple silicon")]
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private var rows: [Row] = []
    private let empty = OverviewLabel(id: "intelApps.empty", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
    private let footer = OverviewLabel(id: "intelApps.footer", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
    private let checkButton = NSButton(title: "Check again", target: nil, action: nil)
    private let controller: IntelAppsController?
    /// Each app's icon is read once.
    private var icons: [String: NSImage?] = [:]
    private let back: () -> Void
    private static let rowHeight: CGFloat = 48
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { chainKeys() } }
    override var isFlipped: Bool { true }

    init(environment: IntelAppsEnvironment?, back: @escaping () -> Void) {
        controller = environment.map { IntelAppsController(environment: $0) }
        self.back = back
        super.init(frame: .zero)
        setAccessibilityIdentifier("intelApps.root")
        title.stringValue = "Intel Apps"
        subtitle.stringValue = "Apps built for Intel Macs run through Rosetta."
        backButton.bezelStyle = .inline
        backButton.isBordered = false
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.imagePosition = .imageLeading
        backButton.contentTintColor = .controlAccentColor
        backButton.setAccessibilityIdentifier("intelApps.back")
        backButton.target = self; backButton.action = #selector(goBack)
        noteIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        noteIcon.contentTintColor = .systemYellow
        note.font = .systemFont(ofSize: 12)
        note.setAccessibilityIdentifier("intelApps.note")
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.setAccessibilityIdentifier("intelApps.list")
        footer.stringValue = "Checks Applications and your own Applications folder."
        checkButton.bezelStyle = .rounded
        checkButton.setAccessibilityIdentifier("intelApps.check")
        checkButton.toolTip = "Check the apps again"
        checkButton.target = self; checkButton.action = #selector(checkAgain)
        ([backButton, title, subtitle, noteBox, noteIcon, note] + tiles + [scroll, empty, footer, checkButton]).forEach(addSubview)
        controller?.onChange = { [weak self] in self?.render() }
        render()
    }
    required init?(coder: NSCoder) { nil }

    func start() { controller?.start(); render() }
    func stop() { controller?.stop() }

    @objc private func goBack() { back() }
    @objc private func checkAgain() { controller?.checkAgain() }
    @objc private func revealPressed(_ sender: NSButton) {
        guard let model = controller?.model, model.rows.indices.contains(sender.tag) else { return }
        controller?.reveal(model.rows[sender.tag].id)
    }

    private func render() {
        let model = controller?.model ?? IntelAppsPageModel()
        note.stringValue = model.note
        for (tile, value) in zip(tiles, [model.needRosetta, model.runningNow, model.appleSilicon]) { tile.value.stringValue = value }
        // Rows are kept by place, so a button with keyboard focus stays where it is;
        // focus on a row that goes moves to the last row left.
        let focused = window?.firstResponder as? NSView
        let losesFocus = rows.dropFirst(model.rows.count).contains { row in focused.map { $0.isDescendant(of: row) } ?? false }
        while rows.count > model.rows.count { rows.removeLast().removeFromSuperview() }
        while rows.count < model.rows.count {
            let row = Row(index: rows.count, target: self, action: #selector(revealPressed(_:)))
            list.addSubview(row); rows.append(row)
        }
        for (row, item) in zip(rows, model.rows) {
            let image: NSImage?
            if let known = icons[item.id] { image = known } else { image = controller?.icon(item.id); icons[item.id] = image }
            row.show(item, icon: image)
        }
        scroll.isHidden = model.rows.isEmpty
        empty.stringValue = model.empty ?? ""
        empty.isHidden = model.empty == nil
        checkButton.title = model.checking ? "Checking…" : "Check again"
        checkButton.isEnabled = controller != nil && !model.checking
        chainKeys()
        if losesFocus { window?.makeFirstResponder(rows.last?.reveal ?? checkButton) }
        needsLayout = true
    }

    private func chainKeys() {
        let controls: [NSView] = [backButton] + rows.map(\.reveal) + [checkButton]
        for (view, next) in zip(controls, controls.dropFirst()) { view.nextKeyView = next }
        checkButton.nextKeyView = exitKeyView
    }

    override func layout() {
        super.layout()
        let left: CGFloat = 32, width = max(1, bounds.width - 64)
        backButton.frame = NSRect(x: left, y: 24, width: 106, height: 24)
        title.place(x: left, midY: 80)
        subtitle.place(x: left, midY: 113)
        let noteWidth = max(1, width - 46)
        let noteHeight = ceil(note.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: noteWidth, height: .greatestFiniteMagnitude)).height ?? 16)
        noteBox.frame = NSRect(x: left, y: 138, width: width, height: noteHeight + 20)
        noteIcon.frame = NSRect(x: left + 12, y: 138 + 10, width: 16, height: 16)
        note.frame = NSRect(x: left + 36, y: 138 + 10, width: noteWidth, height: noteHeight)
        let tileY = noteBox.frame.maxY + 12, gap: CGFloat = 10
        let tileWidth = floor((width - gap * 2) / 3)
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: left + CGFloat(index) * (tileWidth + gap), y: tileY, width: tileWidth, height: 58)
        }
        let listY = tileY + 58 + 14, bottom = bounds.height - 52
        scroll.frame = NSRect(x: left, y: listY, width: width, height: max(Self.rowHeight, bottom - listY))
        let rowWidth = scroll.contentSize.width
        list.frame = NSRect(x: 0, y: 0, width: rowWidth, height: max(scroll.contentSize.height, CGFloat(rows.count) * Self.rowHeight))
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: rowWidth, height: Self.rowHeight)
        }
        empty.place(x: left, midY: listY + 16, maxWidth: width)
        footer.place(x: left, midY: bounds.height - 26, maxWidth: max(1, width - 130))
        let checkWidth = max(110, ceil(checkButton.fittingSize.width))
        checkButton.frame = NSRect(x: left + width - checkWidth, y: bounds.height - 38, width: checkWidth, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill(); bounds.fill()
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    /// One count in a small rounded box.
    private final class Tile: NSView {
        let label: OverviewLabel
        let value: OverviewLabel
        override var isFlipped: Bool { true }
        init(id: String, label text: String) {
            label = OverviewLabel(id: "intelApps.tile.\(id).label", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
            value = OverviewLabel(id: "intelApps.tile.\(id).value", font: .systemFont(ofSize: 20, weight: .semibold))
            super.init(frame: .zero)
            label.stringValue = text
            addSubview(label); addSubview(value)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            label.place(x: 12, midY: 17, maxWidth: max(1, bounds.width - 24))
            value.place(x: 12, midY: 39, maxWidth: max(1, bounds.width - 24))
        }
        override func draw(_ dirtyRect: NSRect) {
            let dark = OverviewPalette.isDark(self)
            OverviewPalette.card(dark).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
    }

    /// An app: its icon, name and version, what it is built for, and Show in Finder.
    private final class Row: NSView {
        let icon = NSImageView()
        let name: OverviewLabel
        let detail: OverviewLabel
        let badge = AppsBadge()
        let reveal = NSButton(title: "Show in Finder", target: nil, action: nil)
        private let index: Int
        override var isFlipped: Bool { true }
        init(index: Int, target: AnyObject, action: Selector) {
            self.index = index
            name = OverviewLabel(id: "intelApps.row.\(index).name", font: .systemFont(ofSize: 13, weight: .medium))
            detail = OverviewLabel(id: "intelApps.row.\(index).detail", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
            super.init(frame: .zero)
            badge.text = "Running now"
            badge.color = .systemYellow
            badge.setAccessibilityIdentifier("intelApps.row.\(index).running")
            reveal.bezelStyle = .rounded
            reveal.controlSize = .small
            reveal.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            reveal.tag = index
            reveal.target = target; reveal.action = action
            reveal.setAccessibilityIdentifier("intelApps.row.\(index).reveal")
            [icon, name, detail, badge, reveal].forEach(addSubview)
        }
        required init?(coder: NSCoder) { nil }
        func show(_ row: IntelAppsRow, icon image: NSImage?) {
            name.stringValue = row.name
            detail.stringValue = row.detail
            badge.isHidden = !row.running
            icon.image = image ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
            reveal.toolTip = row.id
            reveal.setAccessibilityHelp("Shows \(row.name) in Finder")
            needsLayout = true
        }
        override func layout() {
            super.layout()
            let revealWidth = ceil(reveal.fittingSize.width)
            reveal.frame = NSRect(x: bounds.width - revealWidth - 4, y: (bounds.height - 22) / 2, width: revealWidth, height: 22)
            var right = reveal.frame.minX - 10
            if !badge.isHidden {
                let size = badge.intrinsicContentSize
                badge.frame = NSRect(x: right - size.width, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
                right = badge.frame.minX - 10
            }
            icon.frame = NSRect(x: 4, y: (bounds.height - 26) / 2, width: 26, height: 26)
            name.place(x: 40, midY: bounds.height / 2 - 8, maxWidth: max(1, right - 40))
            detail.place(x: 40, midY: bounds.height / 2 + 9, maxWidth: max(1, right - 40))
        }
        override func draw(_ dirtyRect: NSRect) {
            guard index > 0 else { return }
            NSColor.separatorColor.setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: 0.5).fill()
        }
    }
}

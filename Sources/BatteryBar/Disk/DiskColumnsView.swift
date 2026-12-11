import AppKit
import QuickLookUI
import DiskScanCore

/// One row of a column or of the largest-files list.
struct DiskRowModel: Equatable {
    let id: DiskNodeID
    let name: String
    let detail: String
    /// Share of the folder it sits in, 0…1; zero for unknown sizes.
    let fraction: Double
    let folder: Bool
    let known: Bool
    var label: String { "\(name), \(detail)" }
}
struct DiskColumnModel: Equatable {
    let rows: [DiskRowModel]
    let selected: DiskNodeID?
}
/// Everything the Disk page shows.
struct DiskPageModel: Equatable {
    let scopes: [String]
    let chosen: Int
    let scanning: Bool
    let canRescan: Bool
    /// An item is selected, so Reveal, Copy Path, Open and Quick Look apply.
    let canAct: Bool
    /// An item is selected and no scan is running.
    let canTrash: Bool
    let showLargest: Bool
    let status: String
    /// Says which scope the shown result belongs to when another one is chosen.
    let result: String?
    let volumeNote: String?
    let columns: [DiskColumnModel]
    let largest: [DiskRowModel]
    let largestSelected: DiskNodeID?
    let selection: String
    /// The path bar: the scanned scope, then each open folder (Issue #445).
    var path: [DiskCrumb] = []
}
/// One name in the path bar, with its SF Symbol.
struct DiskCrumb: Equatable {
    let name: String
    let symbol: String
}

/// Disk page: scope, progress, size-sorted columns (Miller columns) and the
/// largest files, drawn in the Overview style. It shows a model and reports
/// requests; it never scans. All state is confined to the main thread.
final class DiskView: NSView, TabLoopPage {
    var onRequest: (DiskPageRequest) -> Void = { _ in }
    var firstControl: NSView? { keyOrder.first }
    weak var exitKeyView: NSView? { didSet { updateKeyOrder() } }

    private let scope = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scanButton = NSButton(title: "Scan", target: nil, action: nil)
    private let rescanButton = NSButton(title: "Rescan Folder", target: nil, action: nil)
    private let mode = NSSegmentedControl(labels: ["Columns", "Largest Files"], trackingMode: .selectOne, target: nil, action: nil)
    private let status = DiskView.label("", id: "disk.status", size: 13, color: .labelColor)
    private let volume = DiskView.wrapping("", id: "disk.volume")
    private let result = DiskView.wrapping("", id: "disk.result")
    private let selectionLabel = DiskView.label("", id: "disk.selection", size: NSFont.smallSystemFontSize, color: .secondaryLabelColor)
    private let message = DiskView.wrapping("", id: "disk.message")
    /// 1.1.1 T1: shown only while Full Disk Access is missing.
    private let accessNote = NoteBackground()
    private let accessText = DiskView.wrapping("", id: "disk.access.text")
    private let accessAllow = NSButton(title: "Allow access", target: nil, action: nil)
    private let accessSymbol = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle",
                                                          accessibilityDescription: nil) ?? NSImage())
    private let noteRow = NSStackView()
    /// The page's margins around its content.
    private static let pageInsets = NSEdgeInsets(top: 44, left: 32, bottom: 24, right: 32)
    private lazy var actionButtons: [NSButton] = [
        ("Show in Finder", "disk.reveal", DiskPageRequest.reveal), ("Copy Path", "disk.copy", .copyPath),
        ("Open", "disk.open", .open), ("Quick Look", "disk.quicklook", .quickLook),
        ("Move to Trash…", "disk.trash", .moveToTrash)
    ].map { title, id, request in
        let button = NSButton(title: title, target: self, action: #selector(actionPressed(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityIdentifier(id)
        button.identifier = NSUserInterfaceItemIdentifier(id)
        actionRequests[id] = request
        return button
    }
    private var actionRequests: [String: DiskPageRequest] = [:]
    private let pathBar = DiskPathBar()
    private let columnsStack = NSStackView()
    private let columnsScroll = NSScrollView()
    private let largestScroll = NSScrollView()
    private let largestTable = DiskTable()
    private var columnTables: [DiskTable] = []
    private var columnScrolls: [NSScrollView] = []
    private var model: DiskPageModel?
    private var keyOrder: [NSView] = []
    /// Set while the model is being applied, so programmatic selection isn't a request.
    private var applying = false

    override var isFlipped: Bool { true }

    override func layout() {
        // A wrapping label says how tall it is only once it knows its width. The
        // note is as wide as the page's content, so the text's width is known
        // from the page alone, even before the note shows.
        let width = accessTextWidth()
        if width > 50, accessText.preferredMaxLayoutWidth != width {
            accessText.preferredMaxLayoutWidth = width
        }
        super.layout()
    }

    /// The note's width less its insets, the symbol, the button and the two gaps
    /// (the row spaces alignment rects), as the text's frame width.
    private func accessTextWidth() -> CGFloat {
        func aligned(_ view: NSView) -> CGFloat {
            view.alignmentRect(forFrame: NSRect(origin: .zero, size: view.fittingSize)).width
        }
        let note = bounds.width - Self.pageInsets.left - Self.pageInsets.right
        let text = note - noteRow.edgeInsets.left - noteRow.edgeInsets.right - 2 * noteRow.spacing
            - aligned(accessSymbol) - aligned(accessAllow)
        return accessText.frame(forAlignmentRect: NSRect(x: 0, y: 0, width: text, height: 10)).width
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("disk.root")
        build()
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    // MARK: - Rendering

    func render(_ model: DiskPageModel) {
        applying = true
        defer { applying = false }
        self.model = model
        let titles = model.scopes + ["", "Choose Folder…"]
        if scope.itemArray.map(\.title) != titles {
            scope.removeAllItems()
            for (index, title) in titles.enumerated() {
                if title.isEmpty { scope.menu?.addItem(.separator()); continue }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.tag = index == titles.count - 1 ? model.scopes.count : index
                scope.menu?.addItem(item)
            }
        }
        scope.selectItem(at: model.chosen)
        scope.isEnabled = !model.scanning
        scanButton.title = model.scanning ? "Stop" : "Scan"
        rescanButton.isEnabled = model.canRescan
        mode.selectedSegment = model.showLargest ? 1 : 0
        status.stringValue = model.status
        volume.stringValue = model.volumeNote ?? ""
        volume.isHidden = model.volumeNote == nil
        result.stringValue = model.result ?? ""
        result.isHidden = model.result == nil
        selectionLabel.stringValue = model.selection
        for button in actionButtons { button.isEnabled = button.identifier?.rawValue == "disk.trash" ? model.canTrash : model.canAct }

        while columnTables.count > model.columns.count {
            columnTables.removeLast()
            let scroll = columnScrolls.removeLast()
            columnsStack.removeArrangedSubview(scroll); scroll.removeFromSuperview()
        }
        let opened = model.columns.count > columnTables.count
        while columnTables.count < model.columns.count { addColumn() }
        for (index, column) in model.columns.enumerated() {
            let table = columnTables[index]
            table.rows = column.rows
            table.reloadData()
            if let selected = column.selected, let row = column.rows.firstIndex(where: { $0.id == selected }) {
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            } else {
                table.deselectAll(nil)
            }
        }
        // A newly opened column comes into view, as in Finder.
        if opened, let last = columnScrolls.last, let document = columnsScroll.documentView {
            layoutSubtreeIfNeeded()
            document.scrollToVisible(last.convert(last.bounds, to: document))
        }
        largestTable.rows = model.largest
        largestTable.reloadData()
        if let selected = model.largestSelected, let row = model.largest.firstIndex(where: { $0.id == selected }) {
            largestTable.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            largestTable.deselectAll(nil)
        }
        columnsScroll.isHidden = model.showLargest
        largestScroll.isHidden = !model.showLargest
        pathBar.show(model.path)
        pathBar.isHidden = model.showLargest || model.path.isEmpty
        updateKeyOrder()
    }

    /// The file Quick Look shows; the panel asks this view for it while it controls the panel.
    private var previewItem: URL?
    /// Quick Look for one checked local file. A table inside this view takes
    /// focus, so the panel finds this view in the responder chain and asks it.
    func preview(path: String, show: Bool = true) {
        previewItem = URL(fileURLWithPath: path)
        guard show, let panel = QLPreviewPanel.shared() else { return }
        let table: NSTableView? = (model?.showLargest ?? false) ? largestTable : columnTables.last { $0.selectedRow >= 0 }
        if let table { window?.makeFirstResponder(table) }
        if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { previewItem != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.reloadData()
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
    }

    /// One line about an action that didn't happen; nil clears it.
    func showMessage(_ text: String?) {
        message.stringValue = text ?? ""
        message.isHidden = text == nil
    }

    /// Puts keyboard focus on a column after an arrow key moved there.
    func focusColumn(_ index: Int) {
        guard index < columnTables.count else { return }
        window?.makeFirstResponder(columnTables[index])
        columnsStack.layoutSubtreeIfNeeded()
        columnScrolls[index].scrollToVisible(columnScrolls[index].bounds)
    }

    // MARK: - Building

    private func build() {
        let title = NSTextField(labelWithString: "Disk")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("disk.header.title")
        let subtitle = NSTextField(labelWithString: "See what takes up space")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor

        scope.setAccessibilityIdentifier("disk.scope")
        scope.setAccessibilityLabel("What to scan")
        wire(scope, #selector(scopeChosen(_:)))
        scanButton.bezelStyle = .rounded
        scanButton.setAccessibilityIdentifier("disk.scan")
        scanButton.keyEquivalent = "\r"
        wire(scanButton, #selector(scanPressed(_:)))
        rescanButton.bezelStyle = .rounded
        rescanButton.setAccessibilityIdentifier("disk.rescan")
        rescanButton.toolTip = "Read the selected folder again"
        wire(rescanButton, #selector(rescanPressed(_:)))
        mode.setAccessibilityIdentifier("disk.mode")
        mode.setAccessibilityLabel("Show columns or the largest files")
        wire(mode, #selector(modeChanged(_:)))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let controls = NSStackView(views: [scope, scanButton, rescanButton, spacer, mode])
        controls.orientation = .horizontal
        controls.spacing = 8

        columnsStack.orientation = .horizontal
        columnsStack.alignment = .top
        columnsStack.spacing = 1
        columnsStack.distribution = .fill
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        columnsStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(columnsStack)
        columnsScroll.documentView = document
        columnsScroll.hasHorizontalScroller = true
        columnsScroll.autohidesScrollers = true
        columnsScroll.drawsBackground = false
        columnsScroll.setAccessibilityIdentifier("disk.columns")

        configure(largestTable, id: "disk.largest", label: "Largest files")
        largestScroll.documentView = largestTable
        largestScroll.hasVerticalScroller = true
        largestScroll.drawsBackground = false
        largestScroll.isHidden = true

        let browser = OverviewCardView(id: "disk.card.browser")
        browser.setAccessibilityLabel("Disk contents")
        for view in [columnsScroll, largestScroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            browser.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: browser.leadingAnchor, constant: 8),
                view.trailingAnchor.constraint(equalTo: browser.trailingAnchor, constant: -8),
                view.topAnchor.constraint(equalTo: browser.topAnchor, constant: 8),
                view.bottomAnchor.constraint(equalTo: browser.bottomAnchor, constant: -8)
            ])
        }

        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        selectionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [selectionLabel, actionSpacer] + actionButtons)
        actions.orientation = .horizontal
        actions.spacing = 6
        message.textColor = .systemOrange
        message.isHidden = true
        accessSymbol.contentTintColor = .systemOrange
        accessText.textColor = .labelColor
        accessText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        accessText.setContentCompressionResistancePriority(.required, for: .vertical)
        // The text takes the row's spare width, so the button keeps to the trailing edge.
        accessText.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        accessAllow.bezelStyle = .rounded
        accessAllow.controlSize = .small
        accessAllow.setAccessibilityIdentifier("disk.access.allow")
        accessAllow.setAccessibilityLabel("Allow Full Disk Access")
        wire(accessAllow, #selector(allowAccessClicked(_:)))
        [accessSymbol, accessText, accessAllow].forEach(noteRow.addArrangedSubview)
        noteRow.orientation = .horizontal
        noteRow.alignment = .centerY
        noteRow.spacing = 10
        noteRow.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        // Issue #391: the note is exactly as tall as its row, never stretched or collapsed.
        noteRow.translatesAutoresizingMaskIntoConstraints = false
        accessNote.addSubview(noteRow)
        NSLayoutConstraint.activate([
            noteRow.leadingAnchor.constraint(equalTo: accessNote.leadingAnchor),
            noteRow.trailingAnchor.constraint(equalTo: accessNote.trailingAnchor),
            noteRow.topAnchor.constraint(equalTo: accessNote.topAnchor),
            noteRow.bottomAnchor.constraint(equalTo: accessNote.bottomAnchor)
        ])
        accessNote.setAccessibilityIdentifier("disk.access.note")
        accessNote.isHidden = true
        pathBar.onGo = { [weak self] level in self?.onRequest(.goTo(level: level)) }
        pathBar.isHidden = true
        let content = NSStackView(views: [title, subtitle, controls, accessNote, status, result, volume, pathBar, browser, actions, message])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(4, after: title)
        content.setCustomSpacing(16, after: subtitle)
        content.edgeInsets = Self.pageInsets
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            controls.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64),
            volume.widthAnchor.constraint(equalTo: controls.widthAnchor),
            accessNote.widthAnchor.constraint(equalTo: controls.widthAnchor),
            result.widthAnchor.constraint(equalTo: controls.widthAnchor),
            browser.widthAnchor.constraint(equalTo: controls.widthAnchor),
            pathBar.widthAnchor.constraint(equalTo: controls.widthAnchor),
            pathBar.heightAnchor.constraint(equalToConstant: 26),
            actions.widthAnchor.constraint(equalTo: controls.widthAnchor),
            message.widthAnchor.constraint(equalTo: controls.widthAnchor),
            browser.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
            columnsStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            columnsStack.topAnchor.constraint(equalTo: document.topAnchor),
            columnsStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.trailingAnchor.constraint(equalTo: columnsStack.trailingAnchor),
            document.heightAnchor.constraint(equalTo: columnsScroll.contentView.heightAnchor)
        ])
        selectionLabel.lineBreakMode = .byTruncatingMiddle
        volume.isHidden = true
        result.isHidden = true
        updateKeyOrder()
    }

    private func addColumn() {
        let index = columnTables.count
        let table = DiskTable()
        configure(table, id: "disk.column.\(index)", label: index == 0 ? "Scanned folder" : "Folder contents, level \(index + 1)")
        table.column = index
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 300).isActive = true
        columnsStack.addArrangedSubview(scroll)
        scroll.heightAnchor.constraint(equalTo: columnsStack.heightAnchor).isActive = true
        columnTables.append(table)
        columnScrolls.append(scroll)
    }

    private func configure(_ table: DiskTable, id: String, label: String) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 34
        table.style = .plain
        table.allowsEmptySelection = true
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityIdentifier(id)
        table.setAccessibilityLabel(label)
        table.dataSource = table
        table.delegate = table
        table.onSelect = { [weak self, weak table] row in
            guard let self, let table, !self.applying else { return }
            let id = row.map { table.rows[$0].id }
            self.onRequest(table === self.largestTable ? .selectLargest(id) : .select(column: table.column, id: id))
        }
        table.onMove = { [weak self, weak table] right in
            guard let self, let table, table !== self.largestTable else { return }
            self.onRequest(right ? .moveRight(column: table.column) : .moveLeft(column: table.column))
        }
        table.onAction = { [weak self] in self?.onRequest($0) }
    }

    private func wire(_ control: NSControl, _ action: Selector) {
        control.target = self
        control.action = action
    }
    private static func label(_ text: String, id: String, size: CGFloat, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }
    private static func wrapping(_ text: String, id: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityIdentifier(id)
        return label
    }

    /// Tab order: the controls left to right, then the columns or the list, then the sidebar.
    private func updateKeyOrder() {
        var order: [NSView] = [scope, scanButton, rescanButton, mode]
        if !accessNote.isHidden { order.append(accessAllow) }
        order += (model?.showLargest ?? false) ? [largestTable] : pathBar.keyViews + columnTables
        order += actionButtons
        for (index, view) in order.enumerated() {
            view.nextKeyView = index + 1 < order.count ? order[index + 1] : (exitKeyView ?? order[0])
        }
        keyOrder = order
    }

    /// The Full Disk Access note; nil hides it.
    func showAccessNote(_ text: String?) {
        guard accessText.stringValue != (text ?? "") || accessNote.isHidden != (text == nil) else { return }
        accessText.stringValue = text ?? ""
        accessNote.isHidden = text == nil
        updateKeyOrder()
    }

    // MARK: - Actions

    @objc private func allowAccessClicked(_ sender: NSButton) { onRequest(.allowAccess) }

    @objc private func scopeChosen(_ sender: NSPopUpButton) {
        guard let tag = sender.selectedItem?.tag else { return }
        onRequest(.choose(tag))
    }
    @objc private func scanPressed(_ sender: NSButton) { onRequest(.scanOrStop) }
    @objc private func actionPressed(_ sender: NSButton) {
        if let id = sender.identifier?.rawValue, let request = actionRequests[id] { onRequest(request) }
    }
    @objc private func rescanPressed(_ sender: NSButton) { onRequest(.rescan) }
    @objc private func modeChanged(_ sender: NSSegmentedControl) { onRequest(.showLargest(sender.selectedSegment == 1)) }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    /// The access note's yellow card: a rounded fill and a hairline border,
    /// resolved at draw time so it follows light and dark mode.
    final class NoteBackground: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 8, yRadius: 8)
            NSColor.systemYellow.withAlphaComponent(0.12).setFill()
            path.fill()
            NSColor.systemYellow.withAlphaComponent(0.45).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }
}

/// One column (or the largest-files list): rows with a name, a detail line and
/// a share bar. Left and right arrows move between columns.
final class DiskTable: NSTableView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var rows: [DiskRowModel] = []
    var column = 0
    var onSelect: (Int?) -> Void = { _ in }
    var onMove: (Bool) -> Void = { _ in }
    var onAction: (DiskPageRequest) -> Void = { _ in }
    /// Stands in for the clicked row when a test opens the menu.
    var menuRow: Int?
    /// The item the context menu was opened on, kept by ID so a refresh that
    /// moves rows can't redirect the action.
    private var menuItem: DiskNodeID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let menu = NSMenu()
        menu.delegate = self
        for (title, request) in [("Show in Finder", DiskPageRequest.reveal), ("Copy Path", .copyPath),
                                 ("Open", .open), ("Quick Look", .quickLook)] {
            let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = DiskTableAction(request: request)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let trash = NSMenuItem(title: "Move to Trash", action: #selector(menuAction(_:)), keyEquivalent: "")
        trash.target = self
        trash.representedObject = DiskTableAction(request: .moveToTrash)
        menu.addItem(trash)
        self.menu = menu
    }
    required init?(coder: NSCoder) { nil }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 124: onMove(true)
        case 123: onMove(false)
        case 49: onAction(.quickLook)   // Space, as in Finder
        default: super.keyDown(with: event)
        }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = clickedRow >= 0 ? clickedRow : menuRow
        menuItem = row.flatMap { $0 < rows.count ? rows[$0].id : nil }
        menuRow = nil
    }
    /// A right-click acts on the clicked item: wherever it is now, it becomes the
    /// selection first (even if already selected, so a column selection beyond
    /// it is dropped). If it left the list, nothing happens.
    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? DiskTableAction else { return }
        defer { menuItem = nil }
        if let id = menuItem {
            guard let row = rows.firstIndex(where: { $0.id == id }) else { return }
            // Selecting reports itself (and may redraw the rows); an existing
            // selection is reported again so deeper selections are dropped.
            if row != selectedRow { selectRowIndexes([row], byExtendingSelection: false) } else { onSelect(row) }
        }
        onAction(action.request)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: DiskRowCell.identifier, owner: nil) as? DiskRowCell) ?? DiskRowCell()
        cell.show(rows[row])
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        onSelect(selectedRow >= 0 ? selectedRow : nil)
    }
}

/// A row: the name and its size line, with a thin bar for its share of the folder.
final class DiskRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("DiskRowCell")
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let bar = DiskShareBar()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 34))
        identifier = Self.identifier
        name.font = .systemFont(ofSize: 13)
        name.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        icon.contentTintColor = .secondaryLabelColor
        for view in [icon, name, detail, bar] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.trailingAnchor.constraint(lessThanOrEqualTo: bar.leadingAnchor, constant: -6),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            bar.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 48),
            bar.heightAnchor.constraint(equalToConstant: 4)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }
    required init?(coder: NSCoder) { nil }

    func show(_ row: DiskRowModel) {
        name.stringValue = row.name
        icon.image = NSImage(systemSymbolName: row.folder ? "folder" : "doc", accessibilityDescription: nil)
        detail.stringValue = row.detail
        bar.fraction = row.fraction
        bar.isHidden = !row.known
        setAccessibilityLabel(row.label)
        toolTip = row.label
    }
}

/// A small horizontal bar filled to the item's share of its folder.
final class DiskShareBar: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2)
        NSColor.quaternaryLabelColor.setFill()
        track.fill()
        var filled = bounds
        filled.size.width = bounds.width * CGFloat(min(1, max(0, fraction)))
        guard filled.width > 0 else { return }
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: filled, xRadius: 2, yRadius: 2).fill()
    }
}

/// The path above the columns: a back arrow, then the scanned scope and each
/// open folder separated by "›". When the names don't fit, the middle ones fold
/// into a "…" menu; the scope and the deepest folders stay. Issue #445.
final class DiskPathBar: NSView {
    /// Asks for the folder at a level to become current; 0 is the scope.
    var onGo: (Int) -> Void = { _ in }
    let back = NSButton()
    let more = DiskCrumbButton(DiskCrumb(name: "…", symbol: ""), level: -1, font: DiskPathBar.font)
    private(set) var crumbs: [DiskCrumbButton] = []
    private var separators: [NSTextField] = []
    private var path: [DiskCrumb] = []
    private static let font = NSFont.systemFont(ofSize: 12)

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 26))
        setAccessibilityIdentifier("disk.path")
        back.title = ""
        back.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        back.isBordered = false
        back.imagePosition = .imageOnly
        back.setAccessibilityIdentifier("disk.path.back")
        back.setAccessibilityLabel("Back")
        back.toolTip = "Go up one folder"
        back.target = self
        back.action = #selector(backPressed(_:))
        more.setAccessibilityIdentifier("disk.path.more")
        more.setAccessibilityLabel("More folders")
        more.toolTip = "More folders"
        more.menu = NSMenu()
        more.target = self
        more.action = #selector(morePressed(_:))
        [back, more].forEach(addSubview)
    }
    required init?(coder: NSCoder) { nil }

    func show(_ path: [DiskCrumb]) {
        back.isEnabled = path.count > 1
        guard path != self.path else { return }
        self.path = path
        // Buttons are kept by level, so the one chosen from the keyboard keeps its focus.
        while crumbs.count > path.count {
            crumbs.removeLast().removeFromSuperview()
            separators.removeLast().removeFromSuperview()
        }
        while crumbs.count < path.count {
            let button = DiskCrumbButton(path[crumbs.count], level: crumbs.count, font: Self.font)
            button.target = self
            button.action = #selector(crumbPressed(_:))
            addSubview(button)
            crumbs.append(button)
            let label = NSTextField(labelWithString: "›")
            label.font = Self.font
            label.textColor = .tertiaryLabelColor
            addSubview(label)
            separators.append(label)
        }
        for (level, crumb) in path.enumerated() {
            crumbs[level].show(crumb)
            crumbs[level].isCurrent = level == path.count - 1
        }
        needsLayout = true
    }

    /// Lays the items out left to right at their own size. If they don't fit,
    /// the scope stays, as many of the deepest folders as fit follow "…", and
    /// the rest go in its menu. If the scope and the current folder still don't
    /// fit, they share the room, the current folder first, and are shortened in the middle.
    override func layout() {
        super.layout()
        let height = bounds.height
        func place(_ view: NSView, _ x: CGFloat, _ width: CGFloat) {
            let h = min(height, view.fittingSize.height)
            view.frame = NSRect(x: x, y: ((height - h) / 2).rounded(), width: width, height: h)
        }
        place(back, 0, 22)
        let start: CGFloat = 28, gap: CGFloat = 2
        let separator = ceil(separators.first?.fittingSize.width ?? 0)
        let widths = crumbs.map { ceil($0.fittingSize.width) }
        let step = { (width: CGFloat) in gap + separator + gap + width }
        let available = bounds.width - start
        var shown = Array(crumbs.indices)
        if let first = widths.first, widths.dropFirst().reduce(first, { $0 + step($1) }) > available, crumbs.count > 2 {
            // Keep the scope and "…", then add the deepest folders while they fit.
            var used = first + step(ceil(more.fittingSize.width))
            var tail: [Int] = [crumbs.count - 1]
            used += step(widths[crumbs.count - 1])
            for index in stride(from: crumbs.count - 2, through: 1, by: -1) {
                guard used + step(widths[index]) <= available else { break }
                tail.insert(index, at: 0)
                used += step(widths[index])
            }
            shown = [0] + tail
        }
        let folded = crumbs.indices.filter { !shown.contains($0) }
        var sized = widths
        let fixed = (folded.isEmpty ? 0 : step(ceil(more.fittingSize.width))) + CGFloat(max(0, shown.count - 1)) * step(0)
        if let last = shown.last, last != 0, shown.map({ sized[$0] }).reduce(fixed, +) > available {
            let room = max(0, available - fixed - shown.dropFirst().dropLast().map { sized[$0] }.reduce(0, +))
            let half = (room / 2).rounded(.down)
            if sized[0] > half && sized[last] > half {
                sized[0] = half
                sized[last] = room - half
            } else if sized[0] > half {
                sized[0] = room - sized[last]
            } else {
                sized[last] = room - sized[0]
            }
        }
        more.menu?.removeAllItems()
        for index in folded {
            let item = NSMenuItem(title: path[index].name, action: #selector(menuChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.image = crumbs[index].image
            more.menu?.addItem(item)
        }
        more.isHidden = folded.isEmpty
        var x = start, separatorIndex = 0
        func separate() {
            guard x > start else { return }
            let label = separators[separatorIndex]
            separatorIndex += 1
            label.isHidden = false
            place(label, x + gap, separator)
            x += gap + separator + gap
        }
        for (position, index) in shown.enumerated() {
            separate()
            let width = min(sized[index], max(0, bounds.width - x))
            crumbs[index].isHidden = false
            place(crumbs[index], x, width)
            x += width
            if position == 0, !folded.isEmpty {
                separate()
                let width = ceil(more.fittingSize.width)
                place(more, x, width)
                x += width
            }
        }
        for index in folded { crumbs[index].isHidden = true }
        for label in separators.dropFirst(separatorIndex) { label.isHidden = true }
    }

    /// Tab order: back, the scope, "…", then the other folders (hidden ones are skipped).
    var keyViews: [NSView] {
        let names: [NSView] = crumbs
        return [back] + names.prefix(1) + [more] + names.dropFirst()
    }

    @objc private func backPressed(_ sender: NSButton) {
        if path.count > 1 { onGo(path.count - 2) }
    }
    @objc private func crumbPressed(_ sender: NSButton) { onGo(sender.tag) }
    @objc private func menuChosen(_ sender: NSMenuItem) { onGo(sender.tag) }
    @objc private func morePressed(_ sender: NSButton) {
        more.menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }
}

/// One name in the path bar, with its icon; the current folder has a light blue fill.
final class DiskCrumbButton: NSButton {
    var isCurrent = false { didSet { needsDisplay = true } }
    private(set) var symbol = ""

    init(_ crumb: DiskCrumb, level: Int, font: NSFont) {
        super.init(frame: .zero)
        self.font = font
        tag = level
        isBordered = false
        imagePosition = .imageLeading
        imageHugsTitle = true
        (cell as? NSButtonCell)?.lineBreakMode = .byTruncatingMiddle
        setAccessibilityIdentifier("disk.path.crumb.\(level)")
        show(crumb)
    }
    func show(_ crumb: DiskCrumb) {
        title = crumb.name
        toolTip = crumb.name
        if crumb.symbol != symbol {
            symbol = crumb.symbol
            image = NSImage(systemSymbolName: crumb.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        }
    }
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + 12, height: max(size.height, 22))
    }
    override func draw(_ dirtyRect: NSRect) {
        if isCurrent {
            NSColor.systemBlue.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

/// Carries a row-menu request on its menu item.
private final class DiskTableAction: NSObject {
    let request: DiskPageRequest
    init(request: DiskPageRequest) { self.request = request }
}

extension DiskView: QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewItem == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { previewItem as NSURL? }
}

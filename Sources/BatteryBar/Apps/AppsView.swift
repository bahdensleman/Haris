import AppKit

/// The Apps page: apps with their sizes, the selected app's files, and files left
/// by removed apps. It only reads; the one action shows an item in Finder.
/// All state is confined to the main thread.
final class AppsView: NSView, TabLoopPage {
    var onRequest: (AppsPageRequest) -> Void = { _ in }
    private(set) var model: AppsPageModel?
    var icon: (String) -> NSImage? = { _ in nil }
    /// Each app's icon is read once.
    private var icons: [String: NSImage?] = [:]
    var firstControl: NSView? { search }
    weak var exitKeyView: NSView? { didSet { updateKeyOrder() } }

    private let search = NSSearchField()
    private let sort = NSSegmentedControl(labels: ["Total Size", "Name", "Last Used"], trackingMode: .selectOne, target: nil, action: nil)
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let status = AppsView.label("", id: "apps.status", size: 13, color: .labelColor)
    private let notes = AppsView.label("", id: "apps.notes", size: NSFont.smallSystemFontSize, color: .systemOrange)
    private let appsTable = AppsTable(id: "apps.list", label: "Apps", columns: [
        ("app", "App", 200), ("size", "App Size", 84), ("files", "Related Files", 96), ("total", "Total", 84), ("used", "Last Used", 104)], showsIcons: true)
    private let leftoversTable = AppsItemList(id: "apps.leftovers", label: "Leftovers from removed apps")
    private let filesTable = AppsItemList(id: "apps.files", label: "Files")
    private let filesTitle = AppsView.label("Select an app or a leftover to see its files.", id: "apps.files.title",
                                            size: 13, color: .secondaryLabelColor)
    private let filesSubtitle = AppsView.label("", id: "apps.files.subtitle", size: 11, color: .secondaryLabelColor)
    private let filesFooter = AppsView.label("Point at a line to see where the file is.", id: "apps.files.footer",
                                             size: 11, color: .secondaryLabelColor)
    private let reveal = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let uninstall = NSButton(title: "Uninstall…", target: nil, action: nil)
    private let leftoverTrash = NSButton(title: "Move to Trash…", target: nil, action: nil)
    private let message = AppsView.label("", id: "apps.message", size: 13, color: .labelColor)
    private let showTrash = NSButton(title: "Show Trash", target: nil, action: nil)
    private var messageRow: NSStackView?
    private var keyOrder: [NSView] = []
    /// Set while the model is being applied, so programmatic selection isn't a request.
    private var applying = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("apps.root")
        build()
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        appsTable.fitColumns()
    }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    // MARK: - Rendering

    func render(_ model: AppsPageModel) {
        applying = true
        defer { applying = false }
        self.model = model
        if search.stringValue != model.search { search.stringValue = model.search }
        sort.selectedSegment = [AppsSort.totalSize, .name, .lastUsed].firstIndex(of: model.sort) ?? 0
        status.stringValue = model.status
        notes.stringValue = model.notes.joined(separator: "\n")
        notes.isHidden = model.notes.isEmpty

        let appRows = model.apps.map { [$0.name, $0.appSize, $0.filesSize, $0.total, $0.lastUsed] }
        appsTable.subtitles = model.apps.map(\.version)
        appsTable.tags = model.apps.map { $0.intel ? "Intel" : "" }
        if appsTable.show(appRows, spoken: model.apps.map {
            "\($0.name)\($0.version.isEmpty ? "" : " \($0.version)")\($0.intel ? ", Intel only" : ""), \($0.total) in all, last used \($0.lastUsed)"
        }) {
            appsTable.icons = model.apps.map { app in
                if let known = icons[app.id] { return known }
                let image = icon(app.id)
                icons[app.id] = image
                return image
            }
            appsTable.reloadData()
        }
        select(appsTable, model.apps.firstIndex { $0.id == model.selectedApp })

        // A readable name, and the kinds of files with their count under it.
        leftoversTable.show(model.leftovers.map {
            AppsItem(title: $0.name, detail: $0.detail, size: $0.size, symbol: "shippingbox", ticked: $0.ticked,
                     tip: $0.id, spoken: "\($0.name), \($0.detail), \($0.size)")
        })
        select(leftoversTable, model.leftovers.firstIndex { $0.id == model.selectedLeftover })

        filesTitle.stringValue = model.filesTitle.isEmpty ? "Select an app or a leftover to see its files." : model.filesTitle
        filesTitle.textColor = model.filesTitle.isEmpty ? .secondaryLabelColor : .labelColor
        filesSubtitle.stringValue = model.selectedApp != nil ? "Files this app keeps outside itself."
            : model.selectedLeftover != nil ? "Files this app left behind." : ""
        filesSubtitle.isHidden = filesSubtitle.stringValue.isEmpty
        filesFooter.isHidden = model.files.isEmpty
        // Each file by what it is for; its place shows on hover.
        filesTable.show(model.files.map {
            AppsItem(title: $0.kind.title, detail: $0.kind.detail, size: $0.size, symbol: $0.kind.symbol,
                     badge: ($0.kind.badge, $0.kind.color), tip: $0.shownPath,
                     spoken: "\($0.kind.title), \($0.kind.badge), \($0.size), \($0.shownPath)")
        })
        select(filesTable, model.selectedFile.flatMap { model.files.indices.contains($0) ? $0 : nil })
        reveal.isEnabled = model.selectedFile != nil || model.selectedApp != nil
        uninstall.isEnabled = model.canUninstall
        uninstall.title = model.canUninstall ? "Uninstall \(model.apps.first { $0.id == model.selectedApp }?.name ?? "")…" : "Uninstall…"
        leftoverTrash.isEnabled = model.canTrashLeftover
        message.stringValue = model.message ?? ""
        showTrash.isHidden = !model.showTrashShown
        messageRow?.isHidden = model.message == nil && !model.showTrashShown
        updateKeyOrder()
    }

    private func select(_ table: NSTableView, _ row: Int?) {
        if let row { table.selectRowIndexes([row], byExtendingSelection: false) } else { table.deselectAll(nil) }
    }

    // MARK: - Building

    private func build() {
        let title = NSTextField(labelWithString: "Apps")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("apps.header.title")
        let subtitle = NSTextField(labelWithString: "Your apps and the files they keep. Nothing goes to the Trash without your review.")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor

        search.placeholderString = "Search apps"
        search.setAccessibilityIdentifier("apps.search")
        search.setAccessibilityLabel("Search apps")
        search.sendsSearchStringImmediately = true
        wire(search, #selector(searchChanged(_:)))
        sort.setAccessibilityIdentifier("apps.sort")
        sort.setAccessibilityLabel("Sort apps by")
        wire(sort, #selector(sortChanged(_:)))
        refresh.bezelStyle = .rounded
        refresh.setAccessibilityIdentifier("apps.refresh")
        refresh.toolTip = "Measure the apps again"
        wire(refresh, #selector(refreshPressed(_:)))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        search.widthAnchor.constraint(equalToConstant: 220).isActive = true
        for (button, id, action) in [(uninstall, "apps.uninstall", #selector(uninstallPressed(_:))),
                                     (leftoverTrash, "apps.leftover.trash", #selector(leftoverTrashPressed(_:))),
                                     (showTrash, "apps.showTrash", #selector(showTrashPressed(_:)))] {
            button.bezelStyle = .rounded
            button.setAccessibilityIdentifier(id)
            wire(button, action)
        }
        leftoverTrash.controlSize = .small
        showTrash.controlSize = .small
        uninstall.isEnabled = false
        leftoverTrash.isEnabled = false
        showTrash.isHidden = true
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 3
        let controls = NSStackView(views: [search, sort, spacer, uninstall, refresh])
        controls.orientation = .horizontal
        controls.spacing = 8

        reveal.bezelStyle = .rounded
        reveal.controlSize = .small
        reveal.setAccessibilityIdentifier("apps.reveal")
        wire(reveal, #selector(revealPressed(_:)))

        appsTable.onSelect = { [weak self] row in
            guard let self, !self.applying else { return }
            self.onRequest(.selectApp(row.flatMap { self.model?.apps.indices.contains($0) == true ? self.model?.apps[$0].id : nil }))
        }
        leftoversTable.onSelect = { [weak self] row in
            guard let self, !self.applying else { return }
            self.onRequest(.selectLeftover(row.flatMap { self.model?.leftovers.indices.contains($0) == true ? self.model?.leftovers[$0].id : nil }))
        }
        filesTable.onSelect = { [weak self] row in
            guard let self, !self.applying else { return }
            self.onRequest(.selectFile(row))
        }
        filesTable.onOpen = { [weak self] in self?.onRequest(.reveal) }
        leftoversTable.onRowsChanged = { [weak self] in self?.updateKeyOrder() }
        leftoversTable.onTick = { [weak self] row, on in
            guard let self, let leftovers = self.model?.leftovers, leftovers.indices.contains(row) else { return }
            self.onRequest(.tickLeftover(leftovers[row].id, on))
        }

        let appsCard = card(appsTable.scroll, id: "apps.card.list")
        let leftoversTitle = AppsView.label("Leftovers from removed apps", id: "apps.leftovers.title", size: 13, color: .labelColor)
        leftoversTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        let leftoversSubtitle = AppsView.label("These apps aren't on your Mac anymore. Tick what you want to remove.",
                                               id: "apps.leftovers.subtitle", size: 11, color: .secondaryLabelColor)
        let leftoversFooter = AppsView.label("Files used by tools still on your Mac aren't listed.", id: "apps.leftovers.footer",
                                             size: 11, color: .secondaryLabelColor)
        let leftoversSpacer = NSView()
        leftoversSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let leftoversHeader = NSStackView(views: [leftoversTitle, leftoversSpacer, leftoverTrash])
        leftoversHeader.orientation = .horizontal
        let leftoversStack = NSStackView(views: [leftoversHeader, leftoversSubtitle, leftoversTable.scroll, leftoversFooter])
        leftoversStack.orientation = .vertical
        leftoversStack.alignment = .leading
        leftoversStack.spacing = 4
        let leftoversCard = card(leftoversStack, id: "apps.card.leftovers")
        let filesSpacer = NSView()
        filesSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filesTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        filesTitle.lineBreakMode = .byTruncatingTail
        filesTitle.maximumNumberOfLines = 1
        filesTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let filesHeader = NSStackView(views: [filesTitle, filesSpacer, reveal])
        filesHeader.orientation = .horizontal
        filesSubtitle.isHidden = true
        filesFooter.isHidden = true
        let filesStack = NSStackView(views: [filesHeader, filesSubtitle, filesTable.scroll, filesFooter])
        filesStack.orientation = .vertical
        filesStack.alignment = .leading
        filesStack.spacing = 4
        let filesCard = card(filesStack, id: "apps.card.files")
        let bottom = NSStackView(views: [leftoversCard, filesCard])
        bottom.orientation = .horizontal
        bottom.distribution = .fillEqually
        bottom.spacing = 12

        let messageSpacer = NSView()
        messageSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let messageRow = NSStackView(views: [message, messageSpacer, showTrash])
        messageRow.orientation = .horizontal
        messageRow.isHidden = true
        self.messageRow = messageRow
        let content = NSStackView(views: [title, subtitle, controls, status, notes, messageRow, appsCard, bottom])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(4, after: title)
        content.setCustomSpacing(16, after: subtitle)
        content.edgeInsets = NSEdgeInsets(top: 44, left: 32, bottom: 24, right: 32)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            controls.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64),
            notes.widthAnchor.constraint(equalTo: controls.widthAnchor),
            appsCard.widthAnchor.constraint(equalTo: controls.widthAnchor),
            bottom.widthAnchor.constraint(equalTo: controls.widthAnchor),
            appsCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            bottom.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
            appsCard.heightAnchor.constraint(equalTo: bottom.heightAnchor, multiplier: 1.4),
            filesHeader.widthAnchor.constraint(equalTo: filesStack.widthAnchor),
            leftoversHeader.widthAnchor.constraint(equalTo: leftoversStack.widthAnchor),
            leftoversTable.scroll.widthAnchor.constraint(equalTo: leftoversStack.widthAnchor),
            leftoversSubtitle.widthAnchor.constraint(equalTo: leftoversStack.widthAnchor),
            leftoversFooter.widthAnchor.constraint(equalTo: leftoversStack.widthAnchor),
            filesSubtitle.widthAnchor.constraint(equalTo: filesStack.widthAnchor),
            filesFooter.widthAnchor.constraint(equalTo: filesStack.widthAnchor),
            messageRow.widthAnchor.constraint(equalTo: controls.widthAnchor),
            filesTable.scroll.widthAnchor.constraint(equalTo: filesStack.widthAnchor)
        ])
        notes.isHidden = true
        updateKeyOrder()
    }

    private func card(_ inner: NSView, id: String) -> NSView {
        let card = OverviewCardView(id: id)
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
        ])
        return card
    }

    private func updateKeyOrder() {
        let order: [NSView] = [search, sort, uninstall, refresh, showTrash, appsTable, leftoversTable] + leftoversTable.ticks
            + [leftoverTrash, filesTable, reveal]
        for (index, view) in order.enumerated() {
            view.nextKeyView = index + 1 < order.count ? order[index + 1] : (exitKeyView ?? order[0])
        }
        keyOrder = order
    }

    // MARK: - Actions

    @objc private func searchChanged(_ sender: NSSearchField) { onRequest(.search(sender.stringValue)) }
    @objc private func sortChanged(_ sender: NSSegmentedControl) {
        let orders: [AppsSort] = [.totalSize, .name, .lastUsed]
        guard orders.indices.contains(sender.selectedSegment) else { return }
        onRequest(.sort(orders[sender.selectedSegment]))
    }
    @objc private func refreshPressed(_ sender: NSButton) { onRequest(.refresh) }
    @objc private func revealPressed(_ sender: NSButton) { onRequest(.reveal) }
    @objc private func uninstallPressed(_ sender: NSButton) { onRequest(.uninstall) }
    @objc private func leftoverTrashPressed(_ sender: NSButton) { onRequest(.trashLeftover) }
    @objc private func showTrashPressed(_ sender: NSButton) { onRequest(.showTrash) }

    private func wire(_ control: NSControl, _ action: Selector) {
        control.target = self
        control.action = action
    }
    private static func label(_ text: String, id: String, size: CGFloat, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }
}

/// A plain text table: one string per column, an optional icon in the first,
/// and what VoiceOver reads for each row.
final class AppsTable: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NSScrollView()
    var rows: [[String]] = []
    var spoken: [String] = []
    var icons: [NSImage?] = []
    /// A smaller second line under the first column's text, such as an app's version.
    var subtitles: [String] = []
    /// A small yellow tag beside the first column's text, such as "Intel"; empty for none.
    var tags: [String] = []
    var onSelect: (Int?) -> Void = { _ in }
    /// Each column's width for its widest text, worked out when the rows change.
    private var natural: [CGFloat] = []
    /// Columns the owner widened or narrowed by hand keep that width.
    private var sizedByHand: Set<Int> = []
    private var fitting = false
    private let showsIcons: Bool
    private static let nameFont = NSFont.systemFont(ofSize: 13)
    private static let digitFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let subtitleFont = NSFont.systemFont(ofSize: 11)
    /// Return or a double-click on a row.
    var onOpen: () -> Void = {}

    init(id: String, label: String, columns: [(id: String, title: String, width: CGFloat)],
         showsIcons: Bool = false) {
        self.showsIcons = showsIcons
        super.init(frame: .zero)
        for (index, spec) in columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.id))
            column.title = spec.title
            column.width = spec.width
            column.minWidth = 60
            column.resizingMask = .userResizingMask
            // Sizes and dates sit on the right, so their headers do too.
            if index > 0 { column.headerCell.alignment = .right }
            addTableColumn(column)
        }
        natural = columns.map(\.width)
        rowHeight = 36
        style = .plain
        usesAlternatingRowBackgroundColors = false
        backgroundColor = .clear
        allowsEmptySelection = true
        columnAutoresizingStyle = .noColumnAutoresizing
        setAccessibilityIdentifier(id)
        setAccessibilityLabel(label)
        dataSource = self
        delegate = self
        target = self
        doubleAction = #selector(doubleClicked(_:))
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
    }
    required init?(coder: NSCoder) { nil }

    /// Takes new rows; false when nothing changed, so the table needn't reload.
    func show(_ rows: [[String]], spoken: [String]) -> Bool {
        guard rows != self.rows || spoken != self.spoken else { return false }
        self.rows = rows; self.spoken = spoken
        natural = tableColumns.indices.map { index in
            let font = index == 0 ? Self.nameFont : Self.digitFont
            let header = Self.width(tableColumns[index].title, NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)) + 16
            var widest = rows.indices.map { row -> CGFloat in
                guard rows[row].indices.contains(index) else { return 0 }
                let tag = index == 0 && tags.indices.contains(row) && !tags[row].isEmpty ? AppsBadge.width(tags[row]) + 6 : 0
                return Self.width(rows[row][index], font) + tag
            }.max() ?? 0
            if index == 0 { widest = max(widest, subtitles.map { Self.width($0, Self.subtitleFont) }.max() ?? 0) }
            let icon: CGFloat = index == 0 && showsIcons ? 26 : 0
            return min(index == 0 ? 480 : 220, max(60, header, widest + 20 + icon))
        }
        fitColumns()
        return true
    }
    private static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Each column is as wide as its widest text, so names show whole; the first
    /// takes any room left over. A window too narrow scrolls sideways instead.
    func fitColumns() {
        fitting = true
        defer { fitting = false }
        for (index, column) in tableColumns.enumerated() where !sizedByHand.contains(index) && index < natural.count {
            column.width = natural[index]
        }
        let used = tableColumns.reduce(0) { $0 + $1.width } + intercellSpacing.width * CGFloat(tableColumns.count)
        let spare = scroll.contentSize.width - used
        guard !sizedByHand.contains(0), let first = tableColumns.first else { return }
        if spare > 0 { first.width += spare }
    }
    func tableViewColumnDidResize(_ notification: Notification) {
        guard !fitting, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
              let index = tableColumns.firstIndex(of: column) else { return }
        sizedByHand.insert(index)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = tableColumns.firstIndex(of: tableColumn), rows.indices.contains(row) else { return nil }
        let cell = NSTableCellView()
        let text = NSTextField(labelWithString: rows[row].indices.contains(column) ? rows[row][column] : "")
        text.lineBreakMode = .byTruncatingTail
        text.font = column == 0 ? .systemFont(ofSize: 13) : .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        text.alignment = column == 0 ? .left : .right
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var leading = cell.leadingAnchor
        if column == 0, icons.indices.contains(row), let image = icons[row] {
            let view = NSImageView(image: image)
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
            cell.imageView = view
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                view.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                view.widthAnchor.constraint(equalToConstant: 18), view.heightAnchor.constraint(equalToConstant: 18)])
            leading = view.trailingAnchor
        }
        let subtitle = column == 0 && subtitles.indices.contains(row) && !subtitles[row].isEmpty ? subtitles[row] : nil
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leading, constant: 6),
            subtitle == nil ? text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                            : text.bottomAnchor.constraint(equalTo: cell.centerYAnchor, constant: 1)])
        if column == 0, tags.indices.contains(row), !tags[row].isEmpty {
            // The tag follows the name; a long name shortens before the tag does.
            let tag = AppsBadge()
            tag.text = tags[row]
            tag.color = .systemYellow
            tag.setAccessibilityIdentifier("\(accessibilityIdentifier()).intel.\(row)")
            tag.translatesAutoresizingMaskIntoConstraints = false
            tag.setContentCompressionResistancePriority(.required, for: .horizontal)
            text.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(tag)
            NSLayoutConstraint.activate([
                tag.leadingAnchor.constraint(equalTo: text.trailingAnchor, constant: 6),
                tag.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -8),
                tag.centerYAnchor.constraint(equalTo: text.centerYAnchor)])
        } else {
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8).isActive = true
        }
        if let subtitle {
            let small = NSTextField(labelWithString: subtitle)
            small.font = Self.subtitleFont
            small.textColor = .secondaryLabelColor
            small.lineBreakMode = .byTruncatingTail
            small.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(small)
            NSLayoutConstraint.activate([
                small.leadingAnchor.constraint(equalTo: text.leadingAnchor),
                small.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                small.topAnchor.constraint(equalTo: cell.centerYAnchor, constant: 1)])
        }
        if column == 0 { cell.setAccessibilityLabel(spoken.indices.contains(row) ? spoken[row] : rows[row].first) }
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { onSelect(selectedRow >= 0 ? selectedRow : nil) }

    @objc private func doubleClicked(_ sender: Any?) { if clickedRow >= 0 { onOpen() } }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0 { onOpen() } else { super.keyDown(with: event) }
    }
}

extension AppsFileKind {
    var symbol: String {
        switch self {
        case .temporary: return "clock"
        case .web: return "globe"
        case .settings: return "slider.horizontal.3"
        case .data: return "doc"
        }
    }
    /// Green is harmless, yellow and blue have a side effect, red loses the owner's data.
    var color: NSColor {
        switch self {
        case .temporary: return .systemGreen
        case .web: return .systemYellow
        case .settings: return .systemBlue
        case .data: return .systemRed
        }
    }
}

/// One row of a box: an optional checkbox, an icon, a title over a smaller line,
/// an optional badge and the size on the right.
struct AppsItem: Equatable {
    let title: String
    let detail: String
    let size: String
    let symbol: String
    var badge: (text: String, color: NSColor)?
    /// nil: no checkbox.
    var ticked: Bool?
    /// Shown on hover.
    let tip: String
    let spoken: String

    static func == (a: AppsItem, b: AppsItem) -> Bool {
        (a.title, a.detail, a.size, a.symbol) == (b.title, b.detail, b.size, b.symbol) && a.ticked == b.ticked
            && (a.tip, a.spoken) == (b.tip, b.spoken) && a.badge?.text == b.badge?.text && a.badge?.color == b.badge?.color
    }
}

/// A box's list (Issue #448): one column as wide as the box, no headers and no
/// sideways scrolling; each row lays itself out so nothing is cut off.
final class AppsItemList: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NSScrollView()
    private(set) var items: [AppsItem] = []
    var onSelect: (Int?) -> Void = { _ in }
    /// Return or a double-click on a row.
    var onOpen: () -> Void = {}
    var onTick: (Int, Bool) -> Void = { _, _ in }
    /// A row was added or removed, so the checkboxes in the Tab order changed.
    var onRowsChanged: () -> Void = {}

    init(id: String, label: String) {
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.resizingMask = .autoresizingMask
        addTableColumn(column)
        headerView = nil
        rowHeight = 38
        style = .plain
        backgroundColor = .clear
        allowsEmptySelection = true
        columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        setAccessibilityIdentifier(id)
        setAccessibilityLabel(label)
        dataSource = self
        delegate = self
        target = self
        doubleAction = #selector(doubleClicked(_:))
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
    }
    required init?(coder: NSCoder) { nil }

    func show(_ items: [AppsItem]) {
        guard items != self.items else { return }
        // Only ticks changed: the rows keep their checkboxes, so keyboard focus stays where it is.
        func untick(_ list: [AppsItem]) -> [AppsItem] { list.map { var item = $0; item.ticked = item.ticked.map { _ in false }; return item } }
        if untick(items) == untick(self.items) {
            self.items = items
            for (row, item) in items.enumerated() {
                (view(atColumn: 0, row: row, makeIfNecessary: false) as? AppsItemCell)?.tick?.state = item.ticked == true ? .on : .off
            }
            return
        }
        self.items = items
        // One choice for the whole list: every badge sits beside its size only if the widest row fits that way.
        inlineNeeds = items.filter { $0.badge != nil }.map(AppsItemCell.inlineWidth).max() ?? 0
        reloadData()
    }
    /// The text, badge and size width of the widest row with a badge.
    private var inlineNeeds: CGFloat = 0
    /// The checkboxes of the rows made so far, top to bottom.
    var ticks: [NSButton] {
        (0..<numberOfRows).compactMap { (view(atColumn: 0, row: $0, makeIfNecessary: false) as? AppsItemCell)?.tick }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let cell = AppsItemCell(items[row], row: row, list: accessibilityIdentifier(), inlineNeeds: inlineNeeds)
        cell.tick?.target = self
        cell.tick?.action = #selector(ticked(_:))
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { onSelect(selectedRow >= 0 ? selectedRow : nil) }
    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) { onRowsChanged() }
    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) { onRowsChanged() }

    @objc private func ticked(_ sender: NSButton) { onTick(sender.tag, sender.state == .on) }
    @objc private func doubleClicked(_ sender: Any?) { if clickedRow >= 0 { onOpen() } }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, selectedRow >= 0 { onOpen() }
        // Space ticks the selected row, so every row can be ticked from the keyboard.
        else if event.keyCode == 49, items.indices.contains(selectedRow), let ticked = items[selectedRow].ticked { onTick(selectedRow, !ticked) }
        else { super.keyDown(with: event) }
    }
}

/// A box's row, laid out by hand: the title and its line take what the size and the
/// badge leave. When the list's widest row wouldn't fit that way, every badge moves under its size.
final class AppsItemCell: NSTableCellView {
    private static let titleFont = NSFont.systemFont(ofSize: 13), detailFont = NSFont.systemFont(ofSize: 11)
    private static let sizeFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let gap: CGFloat = 6
    private let inlineNeeds: CGFloat
    /// The room a row needs with its badge beside its size.
    static func inlineWidth(_ item: AppsItem) -> CGFloat {
        func width(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        let badge = item.badge.map { AppsBadge.width($0.text) } ?? 0
        return max(width(item.title, titleFont), width(item.detail, detailFont)) + gap + badge + gap + width(item.size, sizeFont) + 2
    }
    private(set) var tick: NSButton?
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")
    private var badge: AppsBadge?

    init(_ item: AppsItem, row: Int, list: String, inlineNeeds: CGFloat) {
        self.inlineNeeds = inlineNeeds
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 38))
        if let ticked = item.ticked {
            let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            box.state = ticked ? .on : .off
            box.tag = row
            box.setAccessibilityIdentifier("\(list).tick.\(row)")
            box.setAccessibilityLabel(item.title)
            addSubview(box)
            tick = box
        }
        icon.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        title.stringValue = item.title
        title.font = Self.titleFont
        detail.stringValue = item.detail
        detail.font = Self.detailFont
        detail.textColor = .secondaryLabelColor
        size.stringValue = item.size
        size.font = Self.sizeFont
        size.textColor = .secondaryLabelColor
        size.alignment = .right
        for field in [title, detail] { field.lineBreakMode = .byTruncatingTail }
        [icon, title, detail, size].forEach(addSubview)
        if let mark = item.badge {
            let view = AppsBadge()
            view.text = mark.text
            view.color = mark.color
            addSubview(view)
            badge = view
        }
        textField = title
        imageView = icon
        // The path shows wherever the pointer rests on the row.
        for view in [self, title, detail, size] as [NSView] + (badge.map { [$0] } ?? []) { view.toolTip = item.tip }
        setAccessibilityElement(true)
        setAccessibilityLabel(item.spoken)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let height = bounds.height, gap = Self.gap
        var x: CGFloat = 4
        func middle(_ h: CGFloat) -> CGFloat { ((height - h) / 2).rounded() }
        if let tick {
            let s = tick.fittingSize
            tick.frame = NSRect(x: x, y: middle(s.height), width: s.width, height: s.height)
            x += s.width + gap
        }
        icon.frame = NSRect(x: x, y: middle(18), width: 18, height: 18)
        x += 18 + gap + 2
        let sizeWidth = ceil(size.fittingSize.width), badgeWidth = badge?.intrinsicContentSize.width ?? 0
        var right = bounds.width - 6
        let inline = badge == nil || right - x >= inlineNeeds
        let lineH = ceil(title.fittingSize.height), smallH = ceil(detail.fittingSize.height)
        let top = middle(lineH + smallH), lower = top + lineH
        // A flipped cell isn't assumed: y grows up, so the first line sits above the second.
        let firstY = isFlipped ? top : height - top - lineH, secondY = isFlipped ? lower : height - lower - smallH
        if inline {
            size.frame = NSRect(x: right - sizeWidth, y: middle(size.fittingSize.height), width: sizeWidth, height: ceil(size.fittingSize.height))
            right -= sizeWidth + gap
            if let badge {
                let h = badge.intrinsicContentSize.height
                badge.frame = NSRect(x: right - badgeWidth, y: middle(h), width: badgeWidth, height: h)
                right -= badgeWidth + gap
            }
        } else if let badge {
            let wide = max(sizeWidth, badgeWidth)
            size.frame = NSRect(x: right - sizeWidth, y: firstY, width: sizeWidth, height: lineH)
            let h = badge.intrinsicContentSize.height
            // On the second line, never reaching into the size's line.
            let y = isFlipped ? max(secondY + ((smallH - h) / 2).rounded(), firstY + lineH) : min(secondY + ((smallH - h) / 2).rounded(), firstY - h)
            badge.frame = NSRect(x: right - badgeWidth, y: y, width: badgeWidth, height: h)
            right -= wide + gap
        }
        let textWidth = max(0, right - x)
        title.frame = NSRect(x: x, y: firstY, width: textWidth, height: lineH)
        detail.frame = NSRect(x: x, y: secondY, width: textWidth, height: smallH)
    }
}

/// A small coloured pill with a word about a file kind (Issue #448).
final class AppsBadge: NSView {
    var text = "" { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var color = NSColor.clear { didSet { needsDisplay = true } }
    private static let font = NSFont.systemFont(ofSize: 11)

    static func width(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12 }
    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width(text), height: ceil((text as NSString).size(withAttributes: [.font: Self.font]).height) + 2)
    }
    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded()),
                                withAttributes: attributes)
    }
}

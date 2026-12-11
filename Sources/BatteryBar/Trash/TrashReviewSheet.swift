import AppKit

/// The review list as a native alert: a checkbox per item and the running total.
enum TrashReviewSheet {
    /// The indices to move, or nil when the owner cancels.
    static func ask(_ review: TrashReview) -> Set<Int>? {
        let panel = TrashReviewPanel(review)
        let alert = alert(review, panel: panel)
        NSApp.activate(ignoringOtherApps: true)
        guard DestructiveAlert.confirmed(alert.runModal()), panel.canMove else { return nil }
        return panel.chosen
    }

    /// The alert around `panel`; its action is enabled only while the panel can move.
    static func alert(_ review: TrashReview, panel: TrashReviewPanel) -> NSAlert {
        let alert = DestructiveAlert.make(review.title, informative: "Checked items go to the macOS Trash; nothing is deleted. To undo, open the Trash in Finder and use Put Back. The space is freed only when you empty the Trash.",
                                          action: review.button)
        alert.accessoryView = panel
        let move = DestructiveAlert.actionButton(alert)
        move.keyEquivalent = ""
        move.isEnabled = panel.canMove
        panel.onChange = { move.isEnabled = panel.canMove }
        return alert
    }
}

/// The alert's list: what is checked, the total, and whether moving may go ahead.
final class TrashReviewPanel: NSView {
    var onChange: () -> Void = {}
    private(set) var chosen: Set<Int>
    private let review: TrashReview
    private var boxes: [NSButton] = []
    private let total = NSTextField(labelWithString: "")
    private var mark: NSButton?

    /// Something is checked, and a large removal's review mark is ticked.
    var canMove: Bool { !chosen.isEmpty && (mark.map { $0.state == .on } ?? true) }

    init(_ review: TrashReview) {
        self.review = review
        chosen = Set(review.items.indices.filter { review.items[$0].checked && review.items[$0].enabled })
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 10))
        build()
        update()
    }
    required init?(coder: NSCoder) { nil }

    private func build() {
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        for (index, item) in review.items.enumerated() {
            let box = NSButton(checkboxWithTitle: "\(item.shownPath) — \(item.size)", target: self, action: #selector(toggled(_:)))
            box.state = item.checked && item.enabled ? .on : .off
            box.isEnabled = item.enabled
            box.tag = index
            box.lineBreakMode = .byTruncatingMiddle
            box.setAccessibilityIdentifier("trash.review.item.\(index)")
            box.toolTip = item.shownPath
            boxes.append(box)
            list.addArrangedSubview(box)
        }
        let document = FlippedList()
        document.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false

        total.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        total.setAccessibilityIdentifier("trash.review.total")
        var rows: [NSView] = [scroll, total]
        if review.needsReviewMark {
            let mark = NSButton(checkboxWithTitle: "I've reviewed these \(review.items.count) items", target: self, action: #selector(marked(_:)))
            mark.setAccessibilityIdentifier("trash.review.mark")
            self.mark = mark
            rows.append(mark)
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let listHeight = min(CGFloat(review.items.count) * 22 + 8, 260)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: 480),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: listHeight),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 6),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -6),
            list.topAnchor.constraint(equalTo: document.topAnchor, constant: 4),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -4),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ] + boxes.map { $0.widthAnchor.constraint(lessThanOrEqualTo: list.widthAnchor) })
        layoutSubtreeIfNeeded()
        setFrameSize(fittingSize)
    }

    private func update() {
        let count = review.items.count
        let picked = chosen.sorted().filter { review.bytes.indices.contains($0) && review.exact.indices.contains($0) }
        let known = picked.reduce(UInt64(0)) { $0 + review.bytes[$1] }
        // A part size counts what is known, said as "at least".
        let partial = picked.contains { !review.exact[$0] }
        let size: String
        if partial && known == 0 { size = "size unknown" }
        else if partial { size = "at least " + DiskText.size(known, unit: review.unit) }
        else { size = DiskText.size(known, unit: review.unit) }
        total.stringValue = "\(chosen.count) of \(count) item\(count == 1 ? "" : "s") · \(size)"
        onChange()
    }

    @objc private func toggled(_ sender: NSButton) {
        if sender.state == .on { chosen.insert(sender.tag) } else { chosen.remove(sender.tag) }
        update()
    }
    @objc private func marked(_ sender: NSButton) { onChange() }

    private final class FlippedList: NSView { override var isFlipped: Bool { true } }
}

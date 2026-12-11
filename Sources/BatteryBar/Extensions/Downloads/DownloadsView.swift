import AppKit

/// The Downloads view (Issue #219): paste a link, then a list with progress,
/// speed and time left, Pause, Resume, Cancel and Show in Finder. It follows the
/// app's DownloadManager while shown. Confined to the main thread.
final class DownloadsView: NSView {
    private let backButton = NSButton(title: "Extensions", target: nil, action: nil)
    private let linkField = NSTextField(string: "")
    private let startButton = NSButton(title: "Download", target: nil, action: nil)
    private let note = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "Downloads you start appear here.")
    private let list = NSStackView()
    private let downloads: () -> DownloadManager?
    private let back: () -> Void
    private var observed: (manager: DownloadManager, id: UInt64)?
    private var rows: [String: DownloadRow] = [:]
    /// A note about the last link pasted, until the next one starts.
    private var linkNote: String?
    /// Where Tab enters the view: the back link, then the link field.
    var firstControl: NSView? { backButton }
    /// Where the cursor goes when the view opens, ready for a paste.
    var linkControl: NSView { linkField }
    weak var exitKeyView: NSView? { didSet { chainKeys() } }

    static let defaultNote = "Finished files go to your Downloads folder."
    static let badLinkNote = "Paste a secure link that starts with https://."

    init(downloads: @escaping () -> DownloadManager?, back: @escaping () -> Void) {
        self.downloads = downloads
        self.back = back
        super.init(frame: .zero)
        setAccessibilityIdentifier("downloads.root")
        build()
        render()
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// Shown: follows the app's downloads.
    func start() {
        guard observed == nil, let manager = downloads() else { return render() }
        observed = (manager, manager.observe { [weak self] in self?.render() })
        render()
    }
    func stop() {
        if let observed { observed.manager.removeObserver(observed.id) }
        observed = nil
    }
    func ownersChanged() {
        let following = observed != nil || window != nil
        stop()
        if following { start() } else { render() }
    }

    private var manager: DownloadManager? { observed?.manager ?? downloads() }

    func render() {
        let manager = manager
        startButton.isEnabled = manager != nil
        note.stringValue = linkNote ?? Self.defaultNote
        note.textColor = linkNote != nil ? .systemRed : .secondaryLabelColor
        let items = Array((manager?.items ?? []).reversed())
        empty.isHidden = !items.isEmpty
        let ids = Set(items.map(\.id))
        for (id, row) in rows where !ids.contains(id) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        for (position, item) in items.enumerated() {
            let row = rows[item.id] ?? makeRow(item.id)
            switch list.arrangedSubviews.firstIndex(of: row) {
            case nil:
                list.insertArrangedSubview(row, at: min(position, list.arrangedSubviews.count))
                row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            case let index? where index != position:
                list.removeArrangedSubview(row)
                list.insertArrangedSubview(row, at: min(position, list.arrangedSubviews.count))
            default:
                break
            }
            row.update(item, speed: manager?.speed(item.id))
        }
        chainKeys()
    }

    private func makeRow(_ id: String) -> DownloadRow {
        let row = DownloadRow(id: id) { [weak self] action in self?.perform(action, id) }
        rows[id] = row
        return row
    }

    private func perform(_ action: DownloadRow.Action, _ id: String) {
        guard let manager else { return }
        switch action {
        case .pause: manager.pause(id)
        case .resume: manager.resume(id)
        case .reveal: manager.reveal(id)
        case .remove: manager.remove(id)
        }
        render()
    }

    @objc private func startClicked(_ sender: Any?) {
        guard let manager else { return }
        switch manager.add(linkField.stringValue) {
        case .started:
            linkField.stringValue = ""
            linkNote = nil
        case .notALink:
            linkNote = Self.badLinkNote
        }
        render()
    }
    @objc private func backClicked(_ sender: Any?) { back() }

    /// Tab: back, link, Download, then each row's buttons, then out of the page.
    private func chainKeys() {
        var chain: [NSView] = [backButton, linkField, startButton]
        for row in list.arrangedSubviews.compactMap({ $0 as? DownloadRow }) { chain += row.keyViews }
        for (view, next) in zip(chain, chain.dropFirst()) { view.nextKeyView = next }
        chain.last?.nextKeyView = exitKeyView
    }

    private func build() {
        backButton.bezelStyle = .inline
        backButton.isBordered = false
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.imagePosition = .imageLeading
        backButton.contentTintColor = .controlAccentColor
        backButton.setAccessibilityIdentifier("downloads.back")
        backButton.setAccessibilityLabel("Back to Extensions")
        backButton.target = self
        backButton.action = #selector(backClicked(_:))

        let title = NSTextField(labelWithString: "Downloads")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("downloads.title")

        linkField.placeholderString = "https://example.com/file.zip"
        linkField.setAccessibilityIdentifier("downloads.link")
        linkField.setAccessibilityLabel("Link to download")
        linkField.target = self
        linkField.action = #selector(startClicked(_:))
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = ""
        startButton.setAccessibilityIdentifier("downloads.start")
        startButton.target = self
        startButton.action = #selector(startClicked(_:))
        startButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let paste = NSStackView(views: [linkField, startButton])
        paste.spacing = 8

        note.font = .systemFont(ofSize: 12)
        note.setAccessibilityIdentifier("downloads.note")
        empty.font = .systemFont(ofSize: 13)
        empty.textColor = .secondaryLabelColor
        empty.setAccessibilityIdentifier("downloads.empty")

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let card = ExtensionsView.CardView()
        card.setAccessibilityIdentifier("downloads.list")
        card.addSubview(scroll)
        card.addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = false

        let content = NSStackView(views: [backButton, title, paste, note, card])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(14, after: title)
        content.setCustomSpacing(14, after: note)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -32),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24),
            paste.widthAnchor.constraint(equalTo: content.widthAnchor),
            card.widthAnchor.constraint(equalTo: content.widthAnchor),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 12),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            empty.topAnchor.constraint(equalTo: card.topAnchor, constant: 40)
        ])
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
}

/// One download in the list: name, progress, its line, and the buttons its state needs.
final class DownloadRow: NSView {
    enum Action { case pause, resume, reveal, remove }
    private let name = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let pauseButton = DownloadRow.symbolButton("pause.fill", id: "downloads.pause", label: "Pause")
    private let resumeButton = DownloadRow.symbolButton("play.fill", id: "downloads.resume", label: "Resume")
    private let retryButton = DownloadRow.symbolButton("arrow.clockwise", id: "downloads.retry", label: "Try again")
    private let revealButton = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let removeButton = DownloadRow.symbolButton("xmark", id: "downloads.remove", label: "Cancel")
    private let act: (Action) -> Void
    /// The row's buttons now shown, for Tab.
    var keyViews: [NSView] { [pauseButton, resumeButton, retryButton, revealButton, removeButton].filter { !$0.isHidden } }

    init(id: String, act: @escaping (Action) -> Void) {
        self.act = act
        super.init(frame: .zero)
        setAccessibilityIdentifier("downloads.row.\(id)")
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        name.setAccessibilityIdentifier("downloads.name")
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityIdentifier("downloads.status")
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.controlSize = .small
        progress.setAccessibilityIdentifier("downloads.progress")
        revealButton.bezelStyle = .rounded
        revealButton.controlSize = .small
        revealButton.setAccessibilityIdentifier("downloads.reveal")
        for (button, action) in [(pauseButton, Action.pause), (resumeButton, .resume), (retryButton, .resume),
                                 (revealButton, .reveal), (removeButton, .remove)] {
            button.target = self
            button.action = #selector(clicked(_:))
            button.tag = [Action.pause, .resume, .reveal, .remove].firstIndex(of: action) ?? 0
        }

        let icon = NSImageView(image: NSImage(systemSymbolName: "doc", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        icon.setAccessibilityElement(false)
        let words = NSStackView(views: [name, progress, status])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 4
        // The words take the free width, so every row's buttons line up at the right edge.
        words.setContentHuggingPriority(.init(1), for: .horizontal)
        words.setHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [pauseButton, resumeButton, retryButton, revealButton, removeButton])
        buttons.spacing = 6
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        let line = NSStackView(views: [icon, words, buttons])
        line.alignment = .centerY
        line.spacing = 12
        line.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        addSubview(rule)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            line.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            progress.widthAnchor.constraint(equalTo: words.widthAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }

    func update(_ download: Download, speed: Double?) {
        name.stringValue = download.name
        name.toolTip = download.url.absoluteString
        status.stringValue = DownloadFormat.line(download, speed: speed)
        if case .failed = download.state { status.textColor = .systemRed } else { status.textColor = .secondaryLabelColor }
        let unfinished = download.state == .running || download.state == .paused
        if unfinished, let total = download.total, total > 0 {
            progress.isHidden = false
            progress.doubleValue = min(1, Double(download.received) / Double(total))
        } else {
            progress.isHidden = true
        }
        let failed: Bool
        if case .failed = download.state { failed = true } else { failed = false }
        pauseButton.isHidden = download.state != .running
        resumeButton.isHidden = download.state != .paused
        retryButton.isHidden = !failed
        revealButton.isHidden = download.state != .done
        let finished = download.state == .done || failed
        removeButton.setAccessibilityLabel(finished ? "Remove from the list" : "Cancel")
        removeButton.toolTip = download.state == .done ? "Remove from the list (the file stays)"
            : finished ? "Remove from the list" : "Cancel"
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(download.name), \(status.stringValue)")
    }

    @objc private func clicked(_ sender: NSButton) {
        let actions: [Action] = [.pause, .resume, .reveal, .remove]
        act(actions[sender.tag])
    }

    private static func symbolButton(_ symbol: String, id: String, label: String) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(),
                              target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityIdentifier(id)
        button.setAccessibilityLabel(label)
        button.toolTip = label
        return button
    }
}

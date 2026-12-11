import AppKit
import BatteryBarCore
import BatteryBarPlatform

final class ExternalDisksView: NSView {
    typealias Confirmation = (ExternalDiskConfirmation, @escaping (Bool) -> Void) -> Void
    private let controller: () -> ExternalDisksController?
    private let back: () -> Void
    private let confirmAction: Confirmation?
    private let content = NSStackView()
    private let rows = NSStackView()
    private let scroll = NSScrollView()
    private let backButton = ActionButton("Extensions", id: "externalDisks.back")
    private var controls: [NSButton] = []
    private var observer: UUID?
    private weak var observed: ExternalDisksController?
    private var attached = false
    private var generation = UUID()
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(controller: @escaping () -> ExternalDisksController?, back: @escaping () -> Void, confirm: Confirmation? = nil) {
        self.controller = controller; self.back = back; confirmAction = confirm
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("externalDisks.root")
        backButton.performAction = back
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false; addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -32),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 28),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24)])
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.borderType = .noBorder
        rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 12
        let document = FlippedView(); document.translatesAutoresizingMaskIntoConstraints = false
        rows.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(rows); scroll.documentView = document
        NSLayoutConstraint.activate([document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor), rows.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            rows.topAnchor.constraint(equalTo: document.topAnchor), rows.bottomAnchor.constraint(equalTo: document.bottomAnchor)])
        content.addArrangedSubview(scroll)
        NSLayoutConstraint.activate([scroll.widthAnchor.constraint(equalTo: content.widthAnchor), scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80)])
        render()
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { OverviewPalette.pane(OverviewPalette.isDark(self)).setFill(); bounds.fill() }
    func start() {
        guard !attached else { return }; attached = true; generation = UUID()
        observed = controller(); observer = observed?.observe { [weak self] in self?.render() }
        observed?.refresh()
        render()
    }
    func stop() {
        attached = false; generation = UUID()
        if let observer { observed?.removeObserver(observer) }; observer = nil; observed = nil
    }
    func ownersChanged() { if attached { stop(); start() } else { render() } }
    private func label(_ text: String, size: CGFloat = 13, bold: Bool = false, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        field.textColor = secondary ? .secondaryLabelColor : .labelColor
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    private func render() {
        let oldFocusID = (window?.firstResponder as? NSView)?.accessibilityIdentifier()
        for view in content.arrangedSubviews { content.removeArrangedSubview(view); if view !== scroll { view.removeFromSuperview() } }
        for view in rows.arrangedSubviews { rows.removeArrangedSubview(view); view.removeFromSuperview() }
        controls = [backButton]
        content.addArrangedSubview(backButton)
        let title = NSTextField(labelWithString: "External Disks"); title.font = .systemFont(ofSize: 28, weight: .bold)
        let heading = NSStackView(views: [title]); heading.spacing = 12
        content.addArrangedSubview(heading)
        content.addArrangedSubview(label("Disconnect your external disks safely.", size: 15, secondary: true))
        let owner = controller(), busy = owner?.adapter.isBusy ?? false
        let note = InfoBackground(); note.translatesAutoresizingMaskIntoConstraints = false
        let noteText = label(busy ? "Keep disks connected. Leaving this page does not cancel a submitted request." : "Review the volumes before ejecting. Keep each disk connected until Haris says it is safe to unplug.", secondary: true)
        noteText.translatesAutoresizingMaskIntoConstraints = false; note.addSubview(noteText)
        content.addArrangedSubview(note)
        NSLayoutConstraint.activate([note.widthAnchor.constraint(equalTo: content.widthAnchor),
            noteText.leadingAnchor.constraint(equalTo: note.leadingAnchor, constant: 14), noteText.trailingAnchor.constraint(equalTo: note.trailingAnchor, constant: -14),
            noteText.topAnchor.constraint(equalTo: note.topAnchor, constant: 12), noteText.bottomAnchor.constraint(equalTo: note.bottomAnchor, constant: -12)])
        let refresh = ActionButton("Refresh", id: "externalDisks.refresh")
        refresh.isEnabled = owner != nil && !busy
        refresh.performAction = { [weak self] in self?.controller()?.refresh() }
        let all = ActionButton("Eject All…", id: "externalDisks.ejectAll")
        all.isEnabled = owner?.confirmation() != nil; all.performAction = { [weak self] in self?.requestEject(nil) }
        let eligible = owner?.snapshot.disks.filter(\.canEject).count ?? 0
        let summary = label(busy ? "Request in progress" : "\(eligible) \(eligible == 1 ? "disk" : "disks") ready", secondary: true)
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbar = NSStackView(views: [summary, spacer, refresh, all]); toolbar.spacing = 8
        controls += [refresh, all]
        if busy {
            let stop = ActionButton("Stop remaining", id: "externalDisks.stopRemaining")
            stop.performAction = { [weak self] in self?.controller()?.stopRemaining() }; toolbar.addArrangedSubview(stop); controls.append(stop)
        }
        content.addArrangedSubview(toolbar)
        toolbar.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        let disks = owner?.snapshot.disks.filter { $0.external != false && $0.physical != false } ?? []
        if owner?.loading == true { rows.addArrangedSubview(label("Reading disk details…", secondary: true)) }
        else if owner?.snapshot.available != true { rows.addArrangedSubview(label("Disk details unavailable. No eject actions are available.", secondary: true)) }
        else if disks.isEmpty { rows.addArrangedSubview(label("No external disks. Connect a disk to see it here.", secondary: true)) }
        else {
            if owner?.snapshot.complete == false { rows.addArrangedSubview(label("The disk list is incomplete. Eject All is unavailable.", secondary: true)) }
            for disk in disks { addRow(disk, owner) }
        }
        content.addArrangedSubview(scroll)
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        content.addArrangedSubview(label("Normal eject only. Haris never closes apps for you.", size: 11, secondary: true))
        linkKeys(); needsLayout = true
        if let id = oldFocusID, let replacement = controls.first(where: { $0.accessibilityIdentifier() == id && $0.isEnabled }) {
            window?.makeFirstResponder(replacement)
        }
    }
    static func failureText(_ refusal:ExternalDiskRefusal?)->String {
        let reason=refusal ?? ExternalDiskRefusal(status:0,message:nil)
        return reason.message + (reason.mayBeUnmounted ? " Ejection was not confirmed; the disk may already be unmounted." : "")
    }
    private func addRow(_ disk: ExternalDisk, _ owner: ExternalDisksController?) {
        let card = ExtensionsView.CardView(); card.translatesAutoresizingMaskIntoConstraints = false
        card.setAccessibilityElement(true); card.setAccessibilityRole(.group); card.setAccessibilityLabel(disk.name)
        let text = NSStackView(); text.orientation = .vertical; text.alignment = .leading; text.spacing = 7
        text.addArrangedSubview(label(Fmt.sanitized(disk.name), size: 15, bold: true))
        text.addArrangedSubview(label(Fmt.sanitized(disk.connection), size: 12, secondary: true))
        text.addArrangedSubview(label("Volumes: " + disk.volumes.map { Fmt.sanitized($0.name) }.joined(separator: ", "), size: 12, secondary: true))
        let status = owner?.adapter.statuses[disk.id]
        let words: String
        switch status {
        case .validating: words = "Checking disk identity…"
        case .unmounting: words = "Unmounting. Keep the disk connected."
        case .ejecting: words = "Ejecting. Keep the disk connected."
        case .awaitingSystem: words = "Waiting for macOS. Keep the disk connected."
        case .ejected: words = "Safe to unplug"
        case .failed: words = Self.failureText(owner?.adapter.refusals[disk.id])
        case .changed: words = "Disk details changed. Refresh and review before retrying."
        case .skipped: words = "Not submitted."
        case nil: words = disk.unavailableReason ?? "Ready to eject"
        }
        text.addArrangedSubview(label(words, size: 12, secondary: status != .ejected))
        let eject = ActionButton(status == .failed ? "Retry" : "Eject", id: "externalDisks.eject." + disk.id)
        eject.setAccessibilityLabel("Eject " + disk.name)
        eject.isEnabled = owner?.confirmation(for: [disk.id]) != nil && status != .ejected && status != .changed
        eject.performAction = { [weak self] in self?.requestEject([disk.id]) }
        let users = ActionButton("Apps using this disk", id: "externalDisks.users." + disk.id)
        users.setAccessibilityLabel("Apps using " + disk.name)
        users.isEnabled = disk.canEject && owner?.adapter.isBusy == false && status != .ejected
        users.performAction = { [weak self] in self?.showUsers(disk) }
        let actions = NSStackView(views: [eject, users]); actions.orientation = .vertical; actions.alignment = .trailing; actions.spacing = 8
        let icon = NSImageView(image: NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 26, weight: .regular); icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        let row = NSStackView(views: [icon, text, actions]); row.alignment = .top; row.spacing = 16
        row.translatesAutoresizingMaskIntoConstraints = false; card.addSubview(row)
        rows.addArrangedSubview(card)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            row.topAnchor.constraint(equalTo: card.topAnchor, constant: 16), row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            card.widthAnchor.constraint(equalTo: rows.widthAnchor), text.widthAnchor.constraint(greaterThanOrEqualToConstant: 200)])
        controls += [eject, users]
    }
    private func linkKeys() {
        let enabled = controls.filter(\.isEnabled)
        for (index, control) in enabled.enumerated() { control.nextKeyView = index + 1 < enabled.count ? enabled[index+1] : exitKeyView }
    }
    static func confirmationAlert(_ plan: ExternalDiskConfirmation) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = plan.disks.count == 1 ? "Eject this external disk?" : "Eject these external disks?"
        alert.informativeText = "Review every affected volume below and finish work on it before continuing. Haris will request normal ejection."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 220))
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let list = NSStackView(); list.orientation = .vertical; list.alignment = .leading; list.spacing = 10
        list.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView(); document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list); scroll.documentView = document
        for disk in plan.disks {
            let names = ([Fmt.sanitized(disk.name)] + disk.volumes.map { "• " + Fmt.sanitized($0.name) }).joined(separator: "\n")
            let field = NSTextField(wrappingLabelWithString: names)
            list.addArrangedSubview(field); field.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 4), list.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -4),
            list.topAnchor.constraint(equalTo: document.topAnchor, constant: 4), list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -4)])
        alert.accessoryView = scroll
        let cancel = alert.addButton(withTitle: "Cancel"); cancel.keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Eject").keyEquivalent = ""
        alert.window.initialFirstResponder = cancel
        return alert
    }
    private func requestEject(_ ids: [String]?) {
        guard attached, let plan = controller()?.confirmation(for: ids) else { return }
        let token = generation
        let completed: (Bool) -> Void = { [weak self] accepted in
            guard let self, attached, generation == token else { return }
            guard accepted else { controller()?.cancelConfirmation(); return }
            _ = controller()?.confirm(plan)
        }
        if let confirmAction { confirmAction(plan, completed); return }
        guard let window else { return }
        let alert = Self.confirmationAlert(plan)
        alert.beginSheetModal(for: window) { response in completed(response == .alertSecondButtonReturn) }
    }
    private func showUsers(_ disk: ExternalDisk) {
        let token = generation
        controller()?.users(of: disk.id) { [weak self] evidence in
            guard let self, attached, generation == token, let window else { return }
            let alert = NSAlert(); alert.messageText = "Apps using " + Fmt.sanitized(disk.name)
            if let evidence, evidence.available {
                let names = evidence.users.map(\.name).joined(separator: "\n")
                alert.informativeText = (names.isEmpty ? "No apps were identified. This does not prove the disk is unused." : names + "\n\nThese apps may use the disk; this does not prove which app prevented ejection.") + "\n\nVisibility is limited. Close apps yourself, then retry."
            } else { alert.informativeText = "Could not identify apps using this disk. The lookup was unavailable or incomplete; the disk may still be in use." }
            alert.addButton(withTitle: "Done"); alert.beginSheetModal(for: window)
        }
    }
    private final class InfoBackground: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(OverviewPalette.isDark(self) ? 0.16 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
    }
    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
    private final class ActionButton: NSButton {
        var performAction: () -> Void = {}
        init(_ title: String, id: String) {
            super.init(frame: .zero); self.title = title; bezelStyle = .rounded
            setAccessibilityIdentifier(id); target = self; action = #selector(clicked)
        }
        required init?(coder: NSCoder) { nil }
        @objc private func clicked() { performAction() }
    }
}

import AppKit
import BatteryBarCore

final class DiskSpeedView: NSView {
    private let controller: () -> DiskSpeedController?
    private let backButton = ActionButton("Extensions", id: "diskSpeed.back")
    private let choose = ActionButton("Choose Folder…", id: "diskSpeed.folder")
    private let startButton = ActionButton("Start Test", id: "diskSpeed.start")
    private let cancelButton = ActionButton("Cancel", id: "diskSpeed.cancel")
    private let folder = NSTextField(wrappingLabelWithString: "No folder selected")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let write = NSTextField(labelWithString: "Not measured")
    private let read = NSTextField(labelWithString: "Not measured")
    private let timestamp = NSTextField(labelWithString: "")
    private var attached = false
    private var panel: NSOpenPanel?
    private var generation = UUID()
    private weak var observed: DiskSpeedController?
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(controller: @escaping () -> DiskSpeedController?, back: @escaping () -> Void) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("diskSpeed.root")
        backButton.performAction = back
        choose.performAction = { [weak self] in self?.chooseFolder() }
        startButton.performAction = { [weak self] in self?.controller()?.start() }
        cancelButton.performAction = { [weak self] in self?.controller()?.cancel() }
        let title = NSTextField(labelWithString: "Disk Speed"); title.font = .systemFont(ofSize: 28, weight: .bold)
        let heading = NSStackView(views: [title]); heading.spacing = 12
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let notice = label("Writes up to 512 MiB of temporary test data and keeps 5 GiB free.\nMeasures sequential file performance. Other activity can affect the result.", 13)
        let folderRow = NSStackView(views: [folder, choose]); folderRow.distribution = .fill; folderRow.spacing = 16
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let results = NSStackView(views: [card([label("Write", 13), write]), card([label("Read", 13), read])])
        results.distribution = .fillEqually; results.spacing = 20
        write.font = .systemFont(ofSize: 23, weight: .semibold); read.font = write.font
        let controls = NSStackView(views: [NSView(), cancelButton, startButton]); controls.spacing = 12
        let content = NSStackView(views: [backButton, heading,
            label("Measure sequential file throughput in a folder you choose.", 15),
            card([notice], info: true), card([label("Test folder", 15, bold: true), folderRow]), results,
            status, timestamp, label("No test starts when this page opens.", 12), NSView(), controls])
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 18
        content.translatesAutoresizingMaskIntoConstraints = false; addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -32),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 28), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24)])
        for view in content.arrangedSubviews where view !== backButton && view !== heading {
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        for field in [folder, status, timestamp] { field.textColor = .secondaryLabelColor; field.font = .systemFont(ofSize: 13) }
        render()
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { OverviewPalette.pane(OverviewPalette.isDark(self)).setFill(); bounds.fill() }
    func start() { attached = true; ownersChanged() }
    func stop() {
        attached = false; generation = UUID(); panel?.cancel(nil); panel = nil
        observed?.onChange = {}; observed?.cancel(); observed = nil
    }
    func ownersChanged() {
        if attached { observed?.onChange = {}; observed = controller(); observed?.onChange = { [weak self] in self?.render() } }
        render()
    }
    private func render() {
        let owner = controller(), busy = owner?.busy == true
        folder.stringValue = owner?.folder?.path ?? "No folder selected"
        status.stringValue = owner?.startReason ?? owner?.message ?? "Unavailable"
        choose.isEnabled = owner != nil && !busy; startButton.isEnabled = owner?.canStart == true
        cancelButton.isHidden = !busy; cancelButton.isEnabled = owner?.stage != .stopping
        if let result = owner?.latest {
            write.stringValue = result.writeMBps.formatted(.number.precision(.fractionLength(1))) + " MB/s"
            read.stringValue = result.readMBps.formatted(.number.precision(.fractionLength(1))) + " MB/s"
            timestamp.stringValue = "Tested \(result.bytes / (1024 * 1024)) MiB · Last completed test: " + result.capturedAt.formatted(date: .abbreviated, time: .standard)
        } else { write.stringValue = "Not measured"; read.stringValue = "Not measured"; timestamp.stringValue = "" }
        linkKeys()
    }
    private func linkKeys() {
        let controls = [backButton, choose, cancelButton, startButton].filter { !$0.isHidden && $0.isEnabled }
        for (index, control) in controls.enumerated() { control.nextKeyView = index + 1 < controls.count ? controls[index + 1] : exitKeyView }
    }
    private func chooseFolder() {
        guard attached, controller()?.busy == false, let window, panel == nil else { return }
        let picker = NSOpenPanel(), token = generation
        picker.canChooseFiles = false; picker.canChooseDirectories = true; picker.allowsMultipleSelection = false
        picker.message = "Choose a local folder for temporary test data. Existing files are not measured."
        panel = picker
        picker.beginSheetModal(for: window) { [weak self] response in
            guard let self, generation == token, attached else { return }; panel = nil
            if response == .OK, let url = picker.url { controller()?.select(url) }
            window.makeFirstResponder(choose)
        }
    }
    private func label(_ text: String, _ size: CGFloat, bold: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular); return field
    }
    private func card(_ views: [NSView], info: Bool = false) -> NSView {
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        let card: NSView = info ? InfoBackground() : ExtensionsView.CardView(); stack.translatesAutoresizingMaskIntoConstraints = false; card.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16), stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)])
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return card
    }
    private final class InfoBackground: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(OverviewPalette.isDark(self) ? 0.16 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
    }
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

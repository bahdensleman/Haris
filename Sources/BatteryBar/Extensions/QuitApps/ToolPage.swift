import AppKit

/// Shared layout for the small, manually started E tools. No acquisition or permissions here.
class ToolPage: NSView {
    let backButton: ToolActionButton
    let titleLabel: NSTextField
    let subtitleLabel: NSTextField
    let note = ToolPage.label("")
    let body = ToolFlippedStack()
    let scroll = NSScrollView()
    let actions = NSStackView()
    let status = ToolPage.label("", size: 12)
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(id: String, title: String, subtitle: String, back: @escaping () -> Void) {
        backButton = ToolActionButton("‹ Extensions", id: id + ".back", action: back)
        titleLabel = Self.label(title, size: 28, bold: true); subtitleLabel = Self.label(subtitle, size: 15)
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier(id + ".root")
        subtitleLabel.textColor = .secondaryLabelColor; status.textColor = .secondaryLabelColor
        body.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 14
        body.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = body; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false; scroll.wantsLayer = true; scroll.layer?.cornerRadius = 12
        scroll.setAccessibilityIdentifier(id + ".list")
        body.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        actions.orientation = .horizontal; actions.spacing = 12
        [backButton, titleLabel, subtitleLabel, note, scroll, actions, status].forEach(addSubview)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { OverviewPalette.pane(OverviewPalette.isDark(self)).setFill(); bounds.fill(); scroll.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor }
    override func layout() {
        super.layout()
        let w = max(1, bounds.width - 64)
        backButton.frame = NSRect(x: 32, y: 22, width: 130, height: 30)
        titleLabel.frame = NSRect(x: 32, y: 72, width: w, height: 38)
        subtitleLabel.frame = NSRect(x: 32, y: 119, width: w, height: 44)
        note.frame = NSRect(x: 32, y: 166, width: w, height: 60)
        scroll.frame = NSRect(x: 32, y: 240, width: w, height: max(80, bounds.height - 370))
        actions.frame = NSRect(x: 32, y: bounds.height - 114, width: w, height: 38)
        status.frame = NSRect(x: 32, y: bounds.height - 66, width: w, height: 54)
    }
    static func label(_ text: String, size: CGFloat = 14, bold: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular); return label
    }
    func addBody(_ view: NSView) { body.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -32).isActive = true }
    func clearBody() { for view in body.arrangedSubviews { body.removeArrangedSubview(view); view.removeFromSuperview() } }
    func linkKeys() {
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        let controls: [NSView] = [backButton] + (buttons(body) + buttons(actions)).filter { $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor }
        for (i, control) in controls.enumerated() { control.nextKeyView = i + 1 < controls.count ? controls[i + 1] : exitKeyView }
    }
}
final class ToolActionButton: NSButton {
    var actionBlock: () -> Void
    init(_ title: String, id: String, action: @escaping () -> Void = {}) {
        actionBlock = action; super.init(frame: .zero); self.title = title; bezelStyle = .rounded
        setAccessibilityIdentifier(id); target = self; self.action = #selector(clicked)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func clicked() { actionBlock() }
}

final class ToolFlippedStack: NSStackView { override var isFlipped: Bool { true } }

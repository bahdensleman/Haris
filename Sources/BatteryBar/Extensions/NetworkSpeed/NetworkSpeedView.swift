import AppKit

final class NetworkSpeedView: NSView {
    private let controller: () -> NetworkSpeedController?
    private let backButton = ActionButton("Extensions", id: "networkSpeed.back")
    private let startButton = ActionButton("Start Test", id: "networkSpeed.start")
    private let cancelButton = ActionButton("Cancel", id: "networkSpeed.cancel")
    private let download = NSTextField(labelWithString: "Not measured"), upload = NSTextField(labelWithString: "Not measured")
    private let latency = NSTextField(labelWithString: "— ms"), responsiveness = NSTextField(labelWithString: "— RPM")
    private let status = NSTextField(wrappingLabelWithString: ""), timestamp = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private var attached = false
    private weak var observed: NetworkSpeedController?
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { linkKeys() } }
    init(controller: @escaping () -> NetworkSpeedController?, back: @escaping () -> Void) {
        self.controller = controller
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("networkSpeed.root"); backButton.performAction = back
        startButton.performAction = { [weak self] in self?.controller()?.start() }
        cancelButton.performAction = { [weak self] in self?.controller()?.cancel() }
        let title = NSTextField(labelWithString: "Network Speed"); title.font = .systemFont(ofSize: 28, weight: .bold)
        let heading = NSStackView(views: [title]); heading.spacing = 12
        let notice = card([label("Tests your connection using Apple’s servers.", 14),
            label("Uses data and may slow other apps. Data use is not capped by MB.\nStarts only when you choose Start Test.", 13)], info: true)
        let speeds = NSStackView(views: [card([label("Download", 13), download]),card([label("Upload", 13), upload])])
        speeds.distribution = .fillEqually; speeds.spacing = 20
        let quality = NSStackView(views: [card([label("Unloaded latency", 13), latency]),card([label("Responsiveness under load", 13), responsiveness])])
        quality.distribution = .fillEqually; quality.spacing = 20
        for field in [download,upload,latency,responsiveness] { field.font = .systemFont(ofSize: 23, weight: .semibold) }
        let controls = NSStackView(views: [NSView(),cancelButton,startButton]); controls.spacing = 12
        progress.style = .bar; progress.isIndeterminate = true; progress.isDisplayedWhenStopped = false
        let content = NSStackView(views: [backButton,heading,label("Test download, upload and connection responsiveness.",15),notice,speeds,quality,
            label("RPM is round trips per minute under load. Higher means more responsive.",12),progress,status,timestamp,NSView(),controls])
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 16
        content.translatesAutoresizingMaskIntoConstraints = false; addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: leadingAnchor,constant: 32),content.trailingAnchor.constraint(equalTo: trailingAnchor,constant: -32),
            content.topAnchor.constraint(equalTo: topAnchor,constant: 28),content.bottomAnchor.constraint(equalTo: bottomAnchor,constant: -24)])
        for view in content.arrangedSubviews where view !== backButton && view !== heading { view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        status.textColor = .secondaryLabelColor; timestamp.textColor = .secondaryLabelColor; timestamp.font = .systemFont(ofSize: 12)
        render()
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { OverviewPalette.pane(OverviewPalette.isDark(self)).setFill(); bounds.fill() }
    func start() { attached = true; ownersChanged() }
    func stop() { attached = false; observed?.onChange = {}; observed?.cancel(); observed = nil }
    func ownersChanged() {
        if attached { observed?.onChange = {}; observed = controller(); observed?.onChange = { [weak self] in self?.render() } }
        render()
    }
    private func render() {
        let owner = controller(); startButton.isEnabled = owner?.canStart == true
        if owner?.showsProgress == true { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }; progress.isHidden = owner?.showsProgress != true
        cancelButton.isHidden = owner?.busy != true; cancelButton.isEnabled = owner?.stage != .stopping
        status.stringValue = owner?.startReason ?? owner?.message ?? "Unavailable"
        if let result = owner?.latest {
            download.stringValue = Self.measurement(result.downloadMbps,unit:"Mbps"); upload.stringValue = Self.measurement(result.uploadMbps,unit:"Mbps")
            latency.stringValue = Self.measurement(result.latencyMS,unit:"ms")
            responsiveness.stringValue = Self.measurement(result.responsivenessRPM,unit:"RPM")
            timestamp.stringValue = "Last completed test: " + result.capturedAt.formatted(date: .abbreviated, time: .standard)
        }
        linkKeys()
    }
    static func measurement(_ value: Double?, unit: String, locale: Locale = .current) -> String {
        guard let value,value.isFinite,value>=0 else{return "— " + unit}
        return value.formatted(.number.locale(locale).precision(.fractionLength(1))) + " " + unit
    }
    private func linkKeys() {
        let controls = [backButton,cancelButton,startButton].filter { !$0.isHidden && $0.isEnabled }
        for (index,button) in controls.enumerated() { button.nextKeyView = index+1 < controls.count ? controls[index+1] : exitKeyView }
    }
    private func label(_ text: String,_ size: CGFloat) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text); field.font = .systemFont(ofSize: size); return field
    }
    private func card(_ views: [NSView], info: Bool = false) -> NSView {
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        let view: NSView = info ? InfoBackground() : ExtensionsView.CardView()
        stack.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: view.leadingAnchor,constant: 16),stack.trailingAnchor.constraint(equalTo: view.trailingAnchor,constant: -16),
            stack.topAnchor.constraint(equalTo: view.topAnchor,constant: 16),stack.bottomAnchor.constraint(equalTo: view.bottomAnchor,constant: -16)])
        for child in views { child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }; return view
    }
    private final class InfoBackground: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(OverviewPalette.isDark(self) ? 0.16 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds,xRadius: 8,yRadius: 8).fill()
        }
    }
    private final class ActionButton: NSButton {
        var performAction: () -> Void = {}
        init(_ title: String,id: String) { super.init(frame: .zero); self.title = title; bezelStyle = .rounded; setAccessibilityIdentifier(id); target = self; action = #selector(clicked) }
        required init?(coder: NSCoder) { nil }
        @objc private func clicked() { performAction() }
    }
}

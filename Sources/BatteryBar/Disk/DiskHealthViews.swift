import AppKit
import BatteryBarCore

/// The same words and symbols on both surfaces; no scan time enters this model.
enum DiskHealthText {
    static func summary(_ state: DiskHealthState) -> String {
        switch state {
        case .verified: return "No problems reported"
        case .failing: return "Drive reports a failure"
        case .notSupported: return "Drive check not supported"
        case .notAvailable: return "Drive check not available"
        case .readError: return "Couldn't read drive status"
        case .incomplete: return "Drive check incomplete"
        }
    }
    static func symbol(_ state: DiskHealthState) -> String {
        switch state {
        case .verified: return "checkmark.circle"
        case .failing: return "exclamationmark.octagon"
        case .readError: return "exclamationmark.circle"
        default: return "circle.dashed"
        }
    }
    static func tint(_ state: DiskHealthState) -> NSColor {
        switch state {
        case .verified: return .systemGreen
        case .failing: return .systemRed
        default: return .secondaryLabelColor
        }
    }
    static func age(_ snapshot: DiskHealthSnapshot, now: Double) -> String {
        let elapsed = max(0, now.isFinite ? now - snapshot.capturedAt : 0)
        let bounded = min(elapsed.isFinite ? elapsed : 0, Double(Int.max / 2))
        if bounded < 60 { return "just now" }
        return bounded < 3600 ? "\(Int(bounded / 60)) min" : "\(Int(bounded / 3600)) h"
    }
    static func checkedAge(_ snapshot: DiskHealthSnapshot, now: Double) -> String {
        let age = age(snapshot, now: now)
        return age == "just now" ? age : age + " ago"
    }
    static func store(_ state: DiskHealthState) -> String {
        switch state {
        case .verified: return "Verified"
        case .failing: return "Failing"
        case .notSupported: return "Not supported"
        case .notAvailable, .incomplete: return "Not available"
        case .readError: return "Couldn't read"
        }
    }
    static func type(_ store: DiskHealthStore) -> String? {
        guard let inside = store.internalDrive, let ssd = store.solidState else { return nil }
        return (inside ? "Internal " : "External ") + (ssd ? "SSD" : "drive")
    }
}

/// SF Symbol and tinted text, matching the Memory pressure status.
final class DiskHealthStatusView: NSView {
    private let label = OverviewLabel(id: "", font: .systemFont(ofSize: 10))
    private let icon = NSImageView()
    private let pointSize: CGFloat
    private let hangingSymbol: Bool
    override var wantsDefaultClipping: Bool { !hangingSymbol }
    override var isFlipped: Bool { true }
    init(id: String, pointSize: CGFloat = 10, hangingSymbol: Bool = false) {
        self.pointSize = pointSize
        self.hangingSymbol = hangingSymbol
        super.init(frame: .zero)
        setAccessibilityIdentifier(id)
        if hangingSymbol {
            if #available(macOS 14, *) { clipsToBounds = false }
            icon.imageScaling = .scaleProportionallyUpOrDown
        }
        addSubview(icon); addSubview(label)
    }
    required init?(coder: NSCoder) { nil }
    func show(_ snapshot: DiskHealthSnapshot?, now: Double, includeAge: Bool = true) {
        let state = snapshot?.result.state ?? .notAvailable
        let stale = snapshot.map { !$0.isFresh(at: now) } ?? false
        label.stringValue = DiskHealthText.summary(state)
        if stale, includeAge, let snapshot { label.stringValue += " · checked \(DiskHealthText.checkedAge(snapshot, now: now))" }
        label.textColor = DiskHealthText.tint(state)
        icon.image = NSImage(systemSymbolName: stale ? "clock" : DiskHealthText.symbol(state), accessibilityDescription: nil)
        icon.contentTintColor = DiskHealthText.tint(state)
        needsLayout = true
    }
    /// Keep the complete line readable in the title's remaining width.
    func fit(maxWidth: CGFloat) -> NSSize {
        var size = pointSize
        let gap: CGFloat = hangingSymbol ? 0 : 16
        let weight: NSFont.Weight = pointSize > 13 ? .semibold : .regular
        while size > 8, gap + OverviewMetrics.width(label.stringValue, .systemFont(ofSize: size, weight: weight)) > maxWidth { size -= 0.25 }
        label.font = .systemFont(ofSize: size, weight: weight)
        return NSSize(width: gap + OverviewMetrics.width(label.stringValue, label.font), height: max(12, OverviewMetrics.height(label.font)))
    }
    override func layout() { super.layout(); arrange() }
    func arrange() {
        let size: CGFloat = hangingSymbol ? 18 : 12
        icon.frame = NSRect(x: hangingSymbol ? -26 : 0, y: (bounds.height - size) / 2, width: size, height: size)
        label.place(x: hangingSymbol ? 0 : 16, midY: bounds.height / 2)
    }
}

/// Shared drive-detail content, hosted by the Extensions tool.
final class DiskHealthContent: OverviewCardView {
    /// AppKit adds a horizontal text inset even when titleRect reports none.
    /// Measure and draw the wrapping copy with the same text layout and origin.
    private final class WrappingCell: NSTextFieldCell {
        override func drawingRect(forBounds rect: NSRect) -> NSRect { rect }
        override func titleRect(forBounds rect: NSRect) -> NSRect { rect }
        override func cellSize(forBounds rect: NSRect) -> NSSize {
            let measured = attributedStringValue.boundingRect(
                with: NSSize(width: rect.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading])
            return NSSize(width: ceil(measured.width), height: ceil(measured.height))
        }
        override func drawInterior(withFrame frame: NSRect, in controlView: NSView) {
            attributedStringValue.draw(with: frame, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }
    private final class WrappingLabel: NSTextField {
        override class var cellClass: AnyClass? { get { WrappingCell.self } set {} }
    }
    // Match the Overview's compact links: cell drawing keeps newer AppKit's
    // view-backed button title from exceeding the measured font and bounds.
    private final class LinkCell: NSButtonCell {
        override func drawInterior(withFrame frame: NSRect, in controlView: NSView) {
            let font = font ?? .systemFont(ofSize: 12)
            let color = isEnabled ? (isHighlighted ? NSColor.labelColor : .controlAccentColor) : .disabledControlTextColor
            let size = NSSize(width: OverviewMetrics.width(title, font), height: OverviewMetrics.height(font))
            NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color]).draw(
                in: NSRect(x: frame.maxX - size.width, y: frame.midY - size.height / 2, width: size.width, height: size.height))
        }
    }
    private final class LinkButton: NSButton {
        override class var cellClass: AnyClass? { get { LinkCell.self } set {} }
    }
    let checkButton: NSButton = LinkButton(title: "Check now", target: nil, action: nil)
    var onCheck: () -> Void = {}
    private let age = OverviewLabel(id: "driveHealth.checked", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
    private let status = DiskHealthStatusView(id: "driveHealth.status", pointSize: 18, hangingSymbol: true)
    private let explanation = WrappingLabel(wrappingLabelWithString: "")
    private let backup = OverviewLabel(id: "driveHealth.backup", font: .systemFont(ofSize: 12, weight: .semibold), color: .systemRed)
    private var rows: [(OverviewLabel, OverviewLabel)] = []
    private var shownRows: [(String, String)] = []
    private(set) var contentHeight: CGFloat = 170
    init() {
        super.init(id: "driveHealth.card")
        backup.stringValue = "Back up your files now."
        explanation.font = .systemFont(ofSize: 13)
        explanation.textColor = .secondaryLabelColor
        explanation.setAccessibilityIdentifier("driveHealth.explanation")
        checkButton.isBordered = false
        checkButton.contentTintColor = .controlAccentColor
        checkButton.font = .systemFont(ofSize: 12)
        checkButton.setAccessibilityIdentifier("driveHealth.check")
        checkButton.target = self; checkButton.action = #selector(check)
        [age, status, explanation, backup, checkButton].forEach(addSubview)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func check() { onCheck() }
    func show(_ snapshot: DiskHealthSnapshot?, now: Double, checking: Bool, enabled: Bool) {
        status.show(snapshot, now: now, includeAge: false)
        age.stringValue = snapshot.map { "Checked \(DiskHealthText.checkedAge($0, now: now))" } ?? (checking ? "Checking…" : "Not checked yet")
        checkButton.title = checking ? "Checking…" : "Check now"
        checkButton.isEnabled = enabled && !checking
        let state = snapshot?.result.state ?? .notAvailable
        explanation.stringValue = "The drive's own S.M.A.R.T. check. It can't predict every failure, so keep backups."
        explanation.isHidden = state != .verified && state != .failing
        backup.isHidden = state != .failing
        var next: [(String, String)] = (snapshot?.result.stores ?? []).enumerated().map {
            ("Physical store \($0.offset + 1)", DiskHealthText.store($0.element.state))
        }
        let types = Array(Set((snapshot?.result.stores ?? []).compactMap(DiskHealthText.type))).sorted()
        if !types.isEmpty { next.append(("Type", types.joined(separator: " · "))) }
        if next.map({ $0.0 + $0.1 }) != shownRows.map({ $0.0 + $0.1 }) {
            for pair in rows { pair.0.removeFromSuperview(); pair.1.removeFromSuperview() }
            shownRows = next
            rows = next.enumerated().map { index, row in
                let name = OverviewLabel(id: "driveHealth.row.\(index).name", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
                let value = OverviewLabel(id: "driveHealth.row.\(index).value", font: .systemFont(ofSize: 11))
                name.stringValue = row.0; value.stringValue = row.1
                addSubview(name); addSubview(value); return (name, value)
            }
        }
        arrange(); needsLayout = true
    }
    override func layout() { super.layout(); arrange() }
    override func arrange() {
        let width = max(1, bounds.width), right = width - 20
        // The symbol hangs to the left of the text column. All explanatory
        // copy and row names start at the status text's measured origin.
        let left: CGFloat = 46
        let size = status.fit(maxWidth: max(1, right - left))
        status.frame = NSRect(x: left, y: 22, width: size.width, height: size.height); status.arrange()
        var y = status.frame.maxY + 12
        if !explanation.isHidden {
            let available = max(1, right - left)
            let measured = NSRect(x: 0, y: 0, width: available, height: .greatestFiniteMagnitude)
            let height = ceil(explanation.cell?.cellSize(forBounds: measured).height ?? 0)
            explanation.frame = NSRect(x: left, y: y, width: available, height: height)
            y += height + 8
        }
        if !backup.isHidden {
            let height = OverviewMetrics.height(backup.font)
            backup.place(x: left, midY: y + height / 2); y += height + 12
        }
        for (name, value) in rows {
            let height = max(OverviewMetrics.height(name.font), OverviewMetrics.height(value.font))
            name.place(x: left, midY: y + height / 2); value.place(right: right, midY: y + height / 2)
            y += height + 8
        }
        y += 12
        age.place(x: left, midY: y + 12)
        checkButton.frame = NSRect(x: right - 90, y: y, width: 90, height: 24)
        contentHeight = ceil(y + 24 + 18)
    }
}

/// One visible Extensions consumer of the app's shared controller. It never
/// constructs a reader; detached controls cannot request work.
final class DriveHealthView: NSView {
    private let backButton = NSButton(title: "Extensions", target: nil, action: nil)
    private let title = OverviewLabel(id: "driveHealth.title", font: .systemFont(ofSize: 28, weight: .bold))
    private let subtitle = OverviewLabel(id: "driveHealth.subtitle", font: .systemFont(ofSize: 15), color: .secondaryLabelColor)
    private let content = DiskHealthContent()
    private let health: () -> DiskHealthController?
    private let clock: () -> Double
    private let back: () -> Void
    private var attached = false
    private var observed: (controller: DiskHealthController, id: UUID)?
    private var stopAge: (() -> Void)?
    var firstControl: NSView? { backButton }
    weak var exitKeyView: NSView? { didSet { chainKeys() } }
    override var isFlipped: Bool { true }

    init(health: @escaping () -> DiskHealthController?,
         clock: @escaping () -> Double, back: @escaping () -> Void) {
        self.health = health; self.clock = clock
        self.back = back
        super.init(frame: .zero)
        setAccessibilityIdentifier("driveHealth.root")
        title.stringValue = "Drive Health"
        subtitle.stringValue = "What your startup drive reports about itself."
        backButton.bezelStyle = .inline
        backButton.isBordered = false
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.imagePosition = .imageLeading
        backButton.contentTintColor = .controlAccentColor
        backButton.setAccessibilityIdentifier("driveHealth.back")
        backButton.target = self; backButton.action = #selector(goBack)
        content.onCheck = { [weak self] in self?.checkNow() }
        [backButton, title, subtitle, content].forEach(addSubview)
        render()
    }
    required init?(coder: NSCoder) { nil }
    func start() {
        guard !attached else { return }
        attached = true
        ownersChanged()
    }
    func stop() {
        attached = false
        stopFollowing()
        render()
    }
    private func stopFollowing() {
        stopAge?(); stopAge = nil
        if let observed {
            observed.controller.removeChangeObserver(observed.id)
            observed.controller.demand(.extensionsTool, active: false)
        }
        observed = nil
    }
    func ownersChanged() {
        stopFollowing()
        if attached, let controller = health() {
            let id = controller.observeChanges { [weak self] in self?.render() }
            observed = (controller, id)
            controller.demand(.extensionsTool, active: true)
            stopAge = AlertsPageController.timer(60) { [weak self] in self?.render() }
        }
        render()
    }
    private func checkNow() {
        guard attached, let observed, !observed.controller.isReading else { return }
        observed.controller.checkNow()
    }
    @objc private func goBack() { guard attached else { return }; back() }
    private func render() {
        let controller = observed?.controller ?? health()
        content.show(controller?.snapshot, now: clock(), checking: controller?.isReading ?? false,
                     enabled: attached && observed != nil)
        chainKeys(); needsLayout = true
    }
    private func chainKeys() {
        backButton.nextKeyView = content.checkButton; content.checkButton.nextKeyView = exitKeyView
    }
    override func layout() {
        super.layout()
        backButton.frame = NSRect(x: 32, y: 24, width: 106, height: 24)
        title.place(x: 32, midY: 80)
        subtitle.place(x: 32, midY: 113)
        content.frame = NSRect(x: 32, y: 148, width: max(1, bounds.width - 64), height: content.contentHeight)
        content.arrange()
        content.setFrameSize(NSSize(width: content.frame.width, height: content.contentHeight))
    }
    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill(); bounds.fill()
    }
    deinit { stopFollowing() }
}

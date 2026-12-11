import AppKit
import BatteryBarCore

/// What a popover's rows do (1.2): open a main-window page, Settings, updates and Quit.
struct PopoverActions {
    var openPage: (WindowPage) -> Void = { _ in }
    var openSettings: () -> Void = {}
    var quit: () -> Void = {}
    var updates: () -> (any AppUpdates)? = { nil }
}

/// The last process list a popover showed, kept after it closes (#531). The runtime reads the
/// list again only at its 10 s pace, so a reopen before then shows this one at once instead of
/// an empty list. It is dropped once more than 20 s old, when the runtime itself would call it
/// stale, or once the runtime withdrew process readings (a wake from sleep, a forced refresh):
/// the runtime's clock stops during sleep, so its age alone cannot tell.
struct KeptProcessList {
    static let limit: Double = 20
    private var frame: MonitoringDelivery?
    private var withdrawals: UInt64 = 0

    /// `frames` as they are, remembering their process list; when they hold none, with the
    /// kept list added while it is still fit to show.
    mutating func frames(_ frames: [MonitoringDelivery], runtime: MenuMonitoringRuntime) -> [MonitoringDelivery] {
        let withdrawn = runtime.withdrawals(of: .processDetail)
        if let live = frames.first(where: { $0.source == .processDetail }) {
            frame = live; withdrawals = withdrawn
            return frames
        }
        let now = runtime.now
        guard let kept = frame, withdrawals == withdrawn, let at = kept.details.first?.capturedAt,
              at <= now, now - at <= Self.limit else {
            frame = nil
            return frames
        }
        return frames + [kept]
    }
}

/// One point of a popover chart; points join only within one segment.
struct PopoverChartPoint: Equatable {
    var minutesAgo: Double
    var percent: Double
    var segment: Int
}

/// Pieces every menu-bar popover is built from, in the approved Mac Performance Monitor style.
enum PopoverParts {
    /// An area that opens the popover's page when clicked.
    final class ClickArea: NSView {
        var onClick: () -> Void = {}
        func click() { onClick() }
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { click() }
        }
    }

    /// A small horizontal bar, filled to `fraction`.
    final class BarView: NSView {
        var fraction: Double = 0 { didSet { needsDisplay = true } }
        var color: NSColor = .systemOrange { didSet { needsDisplay = true } }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 2.5, yRadius: 2.5).fill()
            let width = bounds.width * CGFloat(min(max(fraction, 0), 1))
            guard width > 0 else { return }
            color.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(width, 3), height: bounds.height), xRadius: 2.5, yRadius: 2.5).fill()
        }
    }

    /// A short coloured note on a tinted rounded background (disk errors, the GPU list's "Metal").
    final class BadgeView: NSView {
        let label: NSTextField
        var color: NSColor = .systemGreen {
            didSet { label.textColor = color; needsDisplay = true }
        }
        init(id: String) {
            label = PopoverParts.label("", id: id, size: 10, weight: .medium)
            super.init(frame: .zero)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
                label.topAnchor.constraint(equalTo: topAnchor, constant: 2), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)])
            setContentHuggingPriority(.required, for: .horizontal)
            setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirtyRect: NSRect) {
            color.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
    }

    /// The start of a popover's app row (B7): the icon, then the name with its grey "System" or
    /// "Tool" badge. The name comes first: the badge shows only beside the whole name.
    final class AppLabel {
        let icon = NSImageView()
        let name: NSTextField
        let mark: BadgeView
        /// The name and badge side by side; it takes the row's spare width.
        let stack: NSStackView
        private static let placeholder = NSImage(systemSymbolName: "app", accessibilityDescription: nil)

        /// Ids are "<id>.icon", "<id>.name" and "<id>.mark".
        init(id: String) {
            icon.setAccessibilityIdentifier("\(id).icon")
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
            name = PopoverParts.label("", id: "\(id).name", size: 13)
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            mark = BadgeView(id: "\(id).mark")
            mark.color = .secondaryLabelColor
            mark.isHidden = true
            // The name and badge keep their own widths at the leading edge; the space left stays after them.
            stack = PopoverParts.row([name, mark], spacing: 4)
            stack.alignment = .centerY
            stack.distribution = .gravityAreas
            stack.setHuggingPriority(.init(1), for: .horizontal)
            stack.setContentHuggingPriority(.init(1), for: .horizontal)
            stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        /// Shows a row, or clears a hidden one; `room` is the width the name and badge share.
        func show(_ app: (name: String, mark: String?, icon: NSImage?)?, room: CGFloat) {
            name.stringValue = app?.name ?? ""
            mark.label.stringValue = app?.mark ?? ""
            icon.image = app.flatMap { $0.icon ?? Self.placeholder }
            mark.isHidden = app?.mark == nil || name.intrinsicContentSize.width + stack.spacing + mark.fittingSize.width > room
        }
    }

    /// Asks `identify` once per (pid, name) until `reset()`; the GPU and network popovers reset it
    /// with each sample, so a redraw between samples asks nothing (B7).
    final class PIDIdentities {
        private struct Key: Hashable { let pid: Int32, name: String }
        private var known: [Key: ProcessIdentity] = [:]
        private let identify: (Int32, String) -> ProcessIdentity
        init(_ identify: @escaping (Int32, String) -> ProcessIdentity) { self.identify = identify }
        func identity(_ pid: Int32, _ name: String) -> ProcessIdentity {
            let key = Key(pid: pid, name: name)
            if let identity = known[key] { return identity }
            let identity = identify(pid, name)
            known[key] = identity
            return identity
        }
        func reset() { known = [:] }
    }

    /// What a row shows without an identity source (tests, old callers): the raw name, no mark or icon.
    static func rawIdentity(_ record: ProcessRecord) -> ProcessIdentity {
        ProcessIdentity(key: record.groupKey ?? "process:" + record.rawExecutableName, name: processName(record.rawExecutableName) ?? "",
                        mark: nil, icon: nil, kind: record.kind ?? .other, isRunningApp: false)
    }

    /// What a pid-only row (GPU, network) shows without an identity source: one row per process, its raw name.
    static func rawIdentity(pid: Int32, name: String) -> ProcessIdentity {
        ProcessIdentity(key: "pid:\(pid) \(name)", name: processName(name) ?? "", mark: nil, icon: nil, kind: .other, isRunningApp: false)
    }

    /// What a row shows for `record` (B7), its name cleaned as `processName` cleans it, or nil
    /// when the raw name has nothing printable. The CPU text menu names its rows the same way.
    static func shown(_ record: ProcessRecord, _ identify: (ProcessRecord) -> ProcessIdentity) -> ProcessIdentity? {
        guard processName(record.rawExecutableName) != nil else { return nil }
        return cleaned(identify(record))
    }

    /// As `shown(_:_:)`, for a row that knows only its pid and kernel name (GPU, network).
    static func shown(pid: Int32, name: String, _ identify: (Int32, String) -> ProcessIdentity) -> ProcessIdentity? {
        guard processName(name) != nil else { return nil }
        return cleaned(identify(pid, name))
    }

    private static func cleaned(_ identity: ProcessIdentity) -> ProcessIdentity? {
        guard let name = processName(identity.name) else { return nil }
        return ProcessIdentity(key: identity.key, name: name, mark: identity.mark, icon: identity.icon, kind: identity.kind,
                               isRunningApp: identity.isRunningApp)
    }

    /// A process name as one clean line, or nil when nothing printable is left.
    static func processName(_ raw: String) -> String? {
        let name = Fmt.sanitized(raw).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    /// What a part says while its reading has no value: "Not available" after a failed
    /// read, otherwise (none yet, or still measuring) "Measuring…".
    static func waitingText(_ sample: DetailSample?) -> String {
        if case .unavailable? = sample?.state { return "Not available" }
        return "Measuring…"
    }

    /// Adds each process's newest `value` to its trail, keeping the last `length`. A process
    /// that left the list loses its trail, so a line never spans a time it was not measured.
    static func trails(_ old: [String: [Double]], records: [ProcessRecord], length: Int,
                       value: (ProcessRecord) -> Double) -> [String: [Double]] {
        var new: [String: [Double]] = [:]
        for (record, key) in zip(records, trailKeys(records)) {
            guard let key else { continue }
            new[key] = Array(((old[key] ?? []) + [value(record)]).suffix(length))
        }
        return new
    }

    /// One key per row: its group key (B7), so an app's trail goes on when one of its processes
    /// changes; otherwise its pid with its name, so a pid reused by another program starts over.
    /// Without either only a name seen once can be followed; repeated names cannot be told
    /// apart, so they get no trail.
    static func trailKeys(_ records: [ProcessRecord]) -> [String?] {
        var groups: [String: Int] = [:]
        for key in records.compactMap(\.groupKey) { groups[key, default: 0] += 1 }
        let grouped = records.map { $0.groupKey.flatMap { groups[$0] == 1 ? $0 : nil } }
        let names = records.map { processName($0.rawExecutableName) ?? "" }
        var unnamed: [String: Int] = [:]
        for index in records.indices where grouped[index] == nil && records[index].pid == nil { unnamed[names[index], default: 0] += 1 }
        return records.indices.map { index in
            if let group = grouped[index] { return group }
            if let pid = records[index].pid { return "\(pid) \(names[index])" }
            return unnamed[names[index]] == 1 ? names[index] : nil
        }
    }

    /// A percent history of the last `minutes`, oldest first, clamped to `clamp` (0–100 by
    /// default; nil keeps each value as read, as the temperature popover's degrees Celsius);
    /// a gap starts a new segment, so the line breaks there.
    static func chart(_ history: [HistoryObservation], now: Double, minutes: Double,
                      clamp: ClosedRange<Double>? = 0...100) -> [PopoverChartPoint] {
        history.compactMap { observation in
            guard case .value(let sample) = observation.content else { return nil }
            let value: Double
            switch sample.state {
            case .available(let number), .stale(let number): value = number.value
            default: return nil
            }
            let minutesAgo = (now - observation.at) / 60
            guard minutesAgo >= 0, minutesAgo <= minutes else { return nil }
            return PopoverChartPoint(minutesAgo: minutesAgo, percent: clamp.map { min(max(value, $0.lowerBound), $0.upperBound) } ?? value,
                                     segment: Int(truncatingIfNeeded: observation.segment))
        }
    }

    /// CPU % of one core, one decimal under 10 %.
    static func cpuText(_ percent: Double) -> String {
        percent < 10 ? String(format: "%.1f%%", percent) : String(format: "%.0f%%", percent)
    }

    static func label(_ text: String, id: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }

    /// A row of the action list: an icon, then its title, the whole width clickable.
    static func action(_ title: String, symbol: String, id: String) -> NSButton {
        let button = NSButton(title: title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage(),
                              target: nil, action: nil)
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.alignment = .left
        button.contentTintColor = .labelColor
        button.font = .systemFont(ofSize: 13)
        button.setAccessibilityIdentifier(id)
        return button
    }

    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    static func row(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = spacing
        return stack
    }

    static func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }
}

/// The rows at the foot of every popover: open its page, Settings…, updates, Quit, then the version.
final class PopoverFooter: NSObject {
    let stack: NSStackView
    let openRow: NSButton
    let settingsRow: NSButton
    let updatesRow: NSButton
    let quitRow: NSButton
    var onOpen: () -> Void = {}
    var onSettings: () -> Void = {}
    var onUpdates: () -> Void = {}
    var onQuit: () -> Void = {}

    /// Ids are "<prefix>.action.<row>" and "<prefix>.version".
    init(prefix: String, openTitle: String, openSymbol: String, version: String) {
        openRow = PopoverParts.action(openTitle, symbol: openSymbol, id: "\(prefix).action.open")
        settingsRow = PopoverParts.action("Settings…", symbol: "gearshape", id: "\(prefix).action.settings")
        updatesRow = PopoverParts.action("Check for Updates…", symbol: "arrow.down.circle", id: "\(prefix).action.updates")
        quitRow = PopoverParts.action("Quit Haris", symbol: "power", id: "\(prefix).action.quit")
        let versionLabel = PopoverParts.label("Haris \(version)", id: "\(prefix).version", size: 10, color: .tertiaryLabelColor)
        versionLabel.alignment = .center
        stack = PopoverParts.column([openRow, settingsRow, updatesRow, quitRow, versionLabel], spacing: 2)
        stack.setCustomSpacing(8, after: quitRow)
        super.init()
        openRow.target = self; openRow.action = #selector(open)
        settingsRow.target = self; settingsRow.action = #selector(settings)
        updatesRow.target = self; updatesRow.action = #selector(checkForUpdates)
        quitRow.target = self; quitRow.action = #selector(quit(_:))
        NSLayoutConstraint.activate([openRow, settingsRow, updatesRow, quitRow, versionLabel].map {
            $0.widthAnchor.constraint(equalTo: stack.widthAnchor)
        })
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    func refreshUpdateRow(_ shared: (any AppUpdates)?) {
        updatesRow.title = shared?.updateFound == true ? "Update Available…" : "Check for Updates…"
        updatesRow.isEnabled = shared?.canCheck == true
    }

    @objc private func open() { onOpen() }
    @objc private func settings() { onSettings() }
    @objc private func checkForUpdates() { onUpdates() }
    @objc private func quit(_ sender: Any?) { onQuit() }
}

/// A value over the last minutes on a fixed axis: 0–100 % labelled 0, 50 and 100 by default,
/// or `scale` with its own `tickLabels` (1.2 temperature popover: degrees Celsius).
final class PopoverChartView: NSView {
    var points: [PopoverChartPoint] = [] { didSet { needsDisplay = true } }
    var color = NSColor.systemGreen { didSet { needsDisplay = true } }
    /// The axis the points are drawn on (1.2 temperature popover: degrees Celsius).
    var scale: ClosedRange<Double> = 0...100 { didSet { needsDisplay = true } }
    /// The bottom, middle and top labels; nil labels them with the axis's own whole numbers.
    var tickLabels: [String]? { didSet { needsDisplay = true } }
    /// How far back the right edge's left side reaches.
    var minutes: Double = 120 { didSet { needsDisplay = true } }
    private static let gutter: CGFloat = 26

    override func draw(_ dirtyRect: NSRect) {
        let plot = NSRect(x: Self.gutter, y: 4, width: bounds.width - Self.gutter, height: bounds.height - 8)
        let span = scale.upperBound - scale.lowerBound
        guard span > 0, minutes > 0 else { return }
        /// The height of `value` on the axis, clamped to it so a point never leaves the plot.
        func y(_ value: Double) -> CGFloat {
            plot.minY + plot.height * CGFloat((min(max(value, scale.lowerBound), scale.upperBound) - scale.lowerBound) / span)
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                                                         .foregroundColor: NSColor.tertiaryLabelColor]
        let ticks = [scale.lowerBound, scale.lowerBound + span / 2, scale.upperBound]
        for (index, tick) in ticks.enumerated() {
            let at = y(tick)
            NSColor.separatorColor.setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plot.minX, y: at)); line.line(to: NSPoint(x: plot.maxX, y: at))
            line.lineWidth = 0.5
            line.stroke()
            let label = tickLabels.flatMap { index < $0.count ? $0[index] : nil } ?? Int(safely: tick).map(String.init) ?? ""
            let text = NSAttributedString(string: label, attributes: attributes)
            text.draw(at: NSPoint(x: Self.gutter - 4 - text.size().width, y: at - text.size().height / 2))
        }
        color.setStroke()
        for segment in Set(points.map(\.segment)).sorted() {
            let run = points.filter { $0.segment == segment }
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineJoinStyle = .round
            for (index, point) in run.enumerated() {
                let at = NSPoint(x: plot.minX + plot.width * CGFloat(1 - point.minutesAgo / minutes), y: y(point.percent))
                if index == 0 { path.move(to: at) } else { path.line(to: at) }
            }
            if run.count == 1, let only = run.first {
                let x = plot.minX + plot.width * CGFloat(1 - only.minutesAgo / minutes)
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 1.5, y: y(only.percent) - 1.5, width: 3, height: 3)).fill()
            } else {
                path.stroke()
            }
        }
    }
}

/// Two rates over the last minutes, mirrored on one scale (1.2 disk popover; the network
/// popover reuses it): `up` above the midline, `down` below it.
struct PopoverMirroredChart: Equatable {
    /// Each point's `percent` is its rate as 0–100 % of `peak`; a gap starts a new segment.
    var up: [PopoverChartPoint] = []
    var down: [PopoverChartPoint] = []
    /// The largest rate in either series, in bytes per second; 0 without one.
    var peak: Double = 0
}

extension PopoverMirroredChart {
    /// Two rate histories of the last `minutes`, each point a share of the one peak inside
    /// the window (disk and network popovers), so neither side looks busier than it is.
    /// A gap starts a new segment.
    init(up: [HistoryObservation], down: [HistoryObservation], now: Double, minutes: Double) {
        func values(_ history: [HistoryObservation]) -> [(minutesAgo: Double, value: Double, segment: Int)] {
            history.compactMap { observation in
                guard case .value(let sample) = observation.content else { return nil }
                let value: Double
                switch sample.state {
                case .available(let number), .stale(let number): value = max(number.value, 0)
                default: return nil
                }
                let minutesAgo = (now - observation.at) / 60
                guard minutesAgo >= 0, minutesAgo <= minutes else { return nil }
                return (minutesAgo, value, Int(truncatingIfNeeded: observation.segment))
            }
        }
        let above = values(up), below = values(down)
        let peak = (above + below).map(\.value).max() ?? 0
        func points(_ series: [(minutesAgo: Double, value: Double, segment: Int)]) -> [PopoverChartPoint] {
            series.map { PopoverChartPoint(minutesAgo: $0.minutesAgo, percent: peak > 0 ? $0.value / peak * 100 : 0, segment: $0.segment) }
        }
        self.init(up: points(above), down: points(below), peak: peak)
    }
}

/// Draws a `PopoverMirroredChart`: a midline, `up` rising above it and `down` falling below
/// it, both scaled to the same half height (100 % reaches the edge), with a faint fill.
final class PopoverMirroredChartView: NSView {
    var chart = PopoverMirroredChart() { didSet { needsDisplay = true } }
    var upColor = NSColor.secondaryLabelColor { didSet { needsDisplay = true } }
    var downColor = NSColor.secondaryLabelColor { didSet { needsDisplay = true } }
    /// How far back the left edge reaches.
    var minutes: Double = 120 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let plot = bounds.insetBy(dx: 1, dy: 2)
        guard plot.width > 0, plot.height > 0, minutes > 0 else { return }
        let mid = plot.midY, half = plot.height / 2
        // The peak lines at the top and bottom, and the midline between reads and writes.
        for (y, width) in [(plot.maxY, 0.5), (plot.minY, 0.5), (mid, 1.0)] as [(CGFloat, CGFloat)] {
            NSColor.separatorColor.setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plot.minX, y: y)); line.line(to: NSPoint(x: plot.maxX, y: y))
            line.lineWidth = width
            line.stroke()
        }
        draw(chart.up, color: upColor, plot: plot, mid: mid, height: half)
        draw(chart.down, color: downColor, plot: plot, mid: mid, height: -half)
    }

    /// One polyline per segment, `height` points from the midline at 100 % (negative: downwards).
    private func draw(_ points: [PopoverChartPoint], color: NSColor, plot: NSRect, mid: CGFloat, height: CGFloat) {
        for segment in Set(points.map(\.segment)).sorted() {
            let run = points.filter { $0.segment == segment }.map { point in
                NSPoint(x: plot.minX + plot.width * CGFloat(1 - min(max(point.minutesAgo, 0), minutes) / minutes),
                        y: mid + height * CGFloat(min(max(point.percent, 0), 100) / 100))
            }
            guard let first = run.first, let last = run.last else { continue }
            if run.count == 1 {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: first.x - 1.5, y: first.y - 1.5, width: 3, height: 3)).fill()
                continue
            }
            let line = NSBezierPath()
            line.move(to: first)
            run.dropFirst().forEach(line.line(to:))
            let area = line.copy() as! NSBezierPath
            area.line(to: NSPoint(x: last.x, y: mid)); area.line(to: NSPoint(x: first.x, y: mid)); area.close()
            color.withAlphaComponent(0.18).setFill()
            area.fill()
            color.setStroke()
            line.lineWidth = 1.5
            line.lineJoinStyle = .round
            line.stroke()
        }
    }
}

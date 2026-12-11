import AppKit

/// Fonts, metrics and width calculation for the compact menu bar widgets. Pure functions, so
/// item widths can be computed without a live status bar.
enum WidgetStyle {
    static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    /// secondaryLabelColor is too faint under menu bar vibrancy; a dynamic labelColor at 85 %
    /// still resolves per appearance.
    static var labelColor: NSColor { NSColor.labelColor.withAlphaComponent(0.85) }
    static let minContentWidth: CGFloat = 28
    static let columnGap: CGFloat = 14
    static let padding: CGFloat = 6
    /// The battery icon: a 21 pt body, a 1 pt gap and its cap, rounded up.
    static let glyphWidth: CGFloat = 24

    static func textWidth(_ text: String, _ font: NSFont) -> CGFloat {
        ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width)
    }

    /// Width of one label-over-value column: max(label, value template, 28 pt).
    static func columnWidth(label: String, template: String) -> CGFloat {
        max(textWidth(label, labelFont), textWidth(template, valueFont), minContentWidth)
    }

    /// Fixed status item width: content (min 28 pt per column) + 6 pt padding.
    static func width(for widget: BarWidget) -> CGFloat {
        let content: CGFloat
        switch widget {
        case let .labeled(label, template):
            content = columnWidth(label: label, template: template)
        case let .stacked(template):
            content = max(textWidth(template, valueFont), minContentWidth)
        case let .labeledColumns(columns):
            content = columns.map { columnWidth(label: $0.label, template: $0.template) }.reduce(0, +)
                + columnGap * CGFloat(max(columns.count - 1, 0))
        case .glyph:
            content = glyphWidth
        }
        return content + padding
    }
}

/// Draws a module's compact readout inside the status item button. Uses only dynamic label
/// colors, resolved against the button's effective appearance, so it works on light and dark
/// menu bars. Clicks pass through to the button.
final class BarWidgetView: NSView {
    let widget: BarWidget
    var lines: [String] = ["–"] {
        didSet { if lines != oldValue { needsDisplay = true } }
    }
    var glyph: BarGlyph? {
        didSet { if glyph != oldValue { needsDisplay = true } }
    }

    init(widget: BarWidget) {
        self.widget = widget
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let midY = bounds.midY
        switch widget {
        case let .labeled(label, _):
            drawColumn(label: label, value: lines.first ?? "–", x: 0, width: bounds.width, midY: midY)

        case let .stacked(template):
            // Left-aligned lines, block centred using the template width.
            let x = floor((bounds.width - WidgetStyle.textWidth(template, WidgetStyle.valueFont)) / 2)
            drawText(lines.first ?? "–", WidgetStyle.valueFont, .labelColor, x: x, baseline: midY + 1)
            drawText(lines.count > 1 ? lines[1] : "", WidgetStyle.valueFont, .labelColor, x: x, baseline: midY - 8)

        case let .labeledColumns(columns):
            let widths = columns.map { WidgetStyle.columnWidth(label: $0.label, template: $0.template) }
            let total = widths.reduce(0, +) + WidgetStyle.columnGap * CGFloat(max(columns.count - 1, 0))
            var x = floor((bounds.width - total) / 2)
            for (i, column) in columns.enumerated() {
                drawColumn(label: column.label, value: i < lines.count ? lines[i] : "–", x: x, width: widths[i], midY: midY)
                x += widths[i] + WidgetStyle.columnGap
            }

        case .glyph:
            drawGlyph(glyph ?? BarGlyph(fill: nil, tone: .normal, noBattery: false))
        }
    }

    /// The approved icon (B9 mockup, 2026-10-26): a horizontal body with its cap on the right, filled
    /// from the left by the charge; no fill before the first reading, a slash when there is no battery.
    private func drawGlyph(_ glyph: BarGlyph) {
        let x = floor((bounds.width - WidgetStyle.glyphWidth) / 2)
        let body = NSRect(x: x, y: bounds.midY - 5.5, width: 21, height: 11)
        let cap = NSRect(x: body.maxX + 1, y: bounds.midY - 2, width: 1.6, height: 4)
        if let fill = glyph.fill {
            let inner = body.insetBy(dx: 2, dy: 2)
            let tone: NSColor
            switch glyph.tone {
            case .normal: tone = .labelColor
            case .onCharger: tone = .systemGreen
            case .low: tone = .systemRed
            }
            tone.setFill()
            // At least 1.5 pt, so a nearly empty battery still shows.
            let width = max(inner.width * min(max(fill, 0), 1), 1.5)
            NSBezierPath(roundedRect: NSRect(x: inner.minX, y: inner.minY, width: width, height: inner.height), xRadius: 1.2, yRadius: 1.2).fill()
        }
        let outline = NSColor.labelColor.withAlphaComponent(0.45)
        outline.setStroke()
        let frame = NSBezierPath(roundedRect: body.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        frame.lineWidth = 1
        frame.stroke()
        outline.setFill()
        NSBezierPath(roundedRect: cap, xRadius: 0.8, yRadius: 0.8).fill()
        guard glyph.noBattery else { return }
        let slash = NSBezierPath()
        slash.move(to: NSPoint(x: body.minX - 1, y: body.minY - 2))
        slash.line(to: NSPoint(x: body.maxX + 2, y: body.maxY + 2))
        WidgetStyle.labelColor.setStroke()
        slash.lineWidth = 1.5
        slash.stroke()
    }

    /// Label (9 pt, baseline midY+2) over value (10 pt, baseline midY−8), both centred in the column.
    private func drawColumn(label: String, value: String, x: CGFloat, width: CGFloat, midY: CGFloat) {
        func centred(_ text: String, _ font: NSFont) -> CGFloat {
            x + floor((width - WidgetStyle.textWidth(text, font)) / 2)
        }
        drawText(label, WidgetStyle.labelFont, WidgetStyle.labelColor, x: centred(label, WidgetStyle.labelFont), baseline: midY + 2)
        drawText(value, WidgetStyle.valueFont, .labelColor, x: centred(value, WidgetStyle.valueFont), baseline: midY - 8)
    }

    /// Draws one line with its baseline at `baseline`.
    private func drawText(_ text: String, _ font: NSFont, _ color: NSColor, x: CGFloat, baseline: CGFloat) {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            .draw(at: NSPoint(x: x, y: baseline + font.descender))
    }
}

import AppKit

/// What the card header says for one hovered time.
struct ReportsChartReadout: Equatable {
    struct Entry: Equatable {
        let lineIndex: Int
        /// The line's name, nil for single-line charts.
        let name: String?
        /// The sample shown.
        let sample: ReportsSample
        /// "17%", "41.3°C".
        let valueText: String
    }
    /// The pointer's time.
    let hovered: Date
    /// The entry nearest to `hovered`, or `hovered` itself when there is none.
    let ruleTime: Date
    /// `ruleTime` formatted.
    let timeText: String
    /// In line order; empty = no reading here.
    let entries: [Entry]
    /// "14:35 · 17%", "14:35 · CPU 42% · Memory 61%", "14:35 · No reading here".
    var text: String {
        guard !entries.isEmpty else { return timeText + " · No reading here" }
        let values = entries.map { entry in (entry.name.map { name in "\(name) " } ?? "") + entry.valueText }
        return ([timeText] + values).joined(separator: " · ")
    }

    /// Equal when the header would show the same thing: the pointer's own time is ignored.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ruleTime == rhs.ruleTime && lhs.timeText == rhs.timeText && lhs.entries == rhs.entries
    }
}

/// The rule and dots the hosted chart draws while hovering.
struct ReportsChartHover: Equatable {
    struct Dot: Equatable {
        let at: Date
        /// `ChartDomain.fraction(value, in: yDomain)`.
        let y: Double
        let color: NSColor
    }
    let ruleTime: Date
    let dots: [Dot]
}

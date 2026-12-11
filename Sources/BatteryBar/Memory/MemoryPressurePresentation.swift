import AppKit

/// How a macOS memory pressure level looks (1.2): one symbol and tint per level, shared by
/// the Overview memory card and the memory popover so the two cannot drift apart.
enum MemoryPressurePresentation {
    enum Level: Equatable {
        case normal, warning, critical
        /// A level macOS reported that Haris has no name for.
        case other
        /// No level reported.
        case unknown

        /// The `kern.memorystatus_vm_pressure_level` value: 1 normal, 2 warning, 4 critical.
        init(_ raw: Int32?) {
            switch raw {
            case 1?: self = .normal
            case 2?: self = .warning
            case 4?: self = .critical
            case nil: self = .unknown
            default: self = .other
            }
        }
    }

    static func symbol(_ level: Level) -> String {
        switch level {
        case .normal: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .critical: return "exclamationmark.octagon"
        case .other, .unknown: return "circle.dashed"
        }
    }

    static func color(_ level: Level) -> NSColor {
        switch level {
        case .normal: return .systemGreen
        case .warning: return .systemOrange
        case .critical: return .systemRed
        case .other, .unknown: return .secondaryLabelColor
        }
    }
}

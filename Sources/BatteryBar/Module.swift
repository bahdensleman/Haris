import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// A value snapshot formatted from accepted frames for the UI.
struct ModuleSnapshot {
    /// SF Symbol name for the module (informational).
    var symbolName: String
    /// Compact text shown next to the icon in the menu bar.
    var barText: String
    /// Detail rows for the menu. Conventions:
    ///   "Label\tValue"  -> label left, value right-aligned
    ///   "Header:"       -> section header (no tab, ends with a colon)
    ///   "-"             -> separator
    var menuRows: [String]
    /// Lines drawn by the compact menu bar widget (defaults to `[barText]`; Network uses two).
    var barLines: [String]
    /// The battery's drawn icon; nil for every other module.
    var barGlyph: BarGlyph?

    init(symbolName: String, barText: String, menuRows: [String], barLines: [String]? = nil) {
        self.symbolName = symbolName
        self.barText = barText
        self.menuRows = menuRows
        self.barLines = barLines ?? [barText]
    }
}

/// How a module is drawn in the menu bar (see BarWidgetView).
enum BarWidget {
    /// Small label on top ("CPU"), value below ("5%"). `template` = widest value.
    case labeled(label: String, template: String)
    /// Two value lines (Network: "↓ 4 KB/s" / "↑ 4 KB/s"). `template` = widest line.
    case stacked(template: String)
    /// Several `.labeled`-style columns side by side ("CAP"/"100%", "CYC"/"4").
    /// Lines are one value per column.
    case labeledColumns([(label: String, template: String)])
    /// A drawn icon instead of text (Battery: a Mac-like battery filled by the charge).
    case glyph
}

/// The battery icon's state, derived from the accepted charge reading (B9, owner 2026-10-26).
struct BarGlyph: Equatable {
    /// Label colour on battery, green while the charger is connected, red at 20 % or less on battery.
    enum Tone: Equatable { case normal, onCharger, low }
    /// 0…1 of the body filled, or nil before the first reading (an empty outline).
    var fill: Double?
    var tone: Tone
    var noBattery: Bool
}

/// One menu bar module (CPU, GPU, RAM, …). The UI renders accepted frames on main.
protocol Module: AnyObject {
    var title: String { get }
    var symbolName: String { get }
    /// Polling interval of the fast path, in seconds.
    var interval: TimeInterval { get }
    /// Menu bar widget layout; its template sets the item's fixed width.
    var widget: BarWidget { get }
    /// Sample and return a snapshot. `force` = ignore internal caches (launch, wake, Refresh).
    func refresh(force: Bool) -> ModuleSnapshot
    /// Called when the module's menu is about to open. Return a snapshot to replace the
    /// current one (e.g. with on-demand data), or nil if nothing changed.
    func menuWillOpen() -> ModuleSnapshot?
}

extension Module {
    func menuWillOpen() -> ModuleSnapshot? { nil }
}

// MARK: - Shared formatting

extension Int {
    /// Rounded Int from a Double, or nil when the value is NaN/infinite or outside `range`
    /// (a plain `Int(x)` traps on those).
    init?(safely value: Double, in range: ClosedRange<Double> = -1e12...1e12) {
        guard value.isFinite, range.contains(value), let v = Int(exactly: value.rounded()) else { return nil }
        self = v
    }
}

/// Selected presentation of a raw Celsius temperature.
enum TemperatureUnit: String, CaseIterable {
    case celsius, fahrenheit
    var symbol: String { self == .celsius ? "°C" : "°F" }
    var spokenName: String { self == .celsius ? "Celsius" : "Fahrenheit" }
    func value(fromCelsius value: Double) -> Double? {
        guard value.isFinite else { return nil }
        let converted = self == .celsius ? value : value * 9 / 5 + 32
        return converted.isFinite ? converted : nil
    }
}

/// Selected presentation of a raw byte transfer rate.
enum NetworkUnit: String, CaseIterable {
    case bytes, bits
    var spokenName: String { self == .bytes ? "Bytes per second" : "Bits per second" }
    /// Converts a finite nonnegative rate, rejecting overflow.
    func value(fromBytesPerSecond value: Double) -> Double? {
        guard value.isFinite, value >= 0 else { return nil }
        let converted = self == .bytes ? value : value * 8
        return converted.isFinite ? converted : nil
    }
}

/// How memory and storage sizes are counted. Both are written "GB", as macOS does.
enum ByteUnit: String, CaseIterable {
    /// 1 GB = 1,024 MB, like Activity Monitor.
    case binary
    /// 1 GB = 1,000 MB, like Finder.
    case decimal
}
/// The memory and storage choices; the defaults are what the app always showed.
struct ByteUnits: Equatable {
    var memory = ByteUnit.binary
    var storage = ByteUnit.decimal
}
extension ByteUnits {
    /// The saved choices; storage is the schema's `capacityUnit`.
    init(_ schema: PreferencesSchema) {
        self.init(memory: ByteUnit(rawValue: schema.memoryUnit) ?? .binary, storage: ByteUnit(rawValue: schema.capacityUnit) ?? .decimal)
    }
}
extension ByteUnit {
    var countStyle: ByteCountFormatter.CountStyle { self == .binary ? .binary : .decimal }
}

enum Fmt {
    /// Formats the selected rate while preserving the legacy byte precision.
    static func rate(_ bytesPerSecond: Double, unit: NetworkUnit) -> String {
        guard unit == .bits else { return rate(bytesPerSecond) }
        guard let value = unit.value(fromBytesPerSecond: bytesPerSecond) else { return "–" }
        return scaledRate(value, units: ["b/s", "Kb/s", "Mb/s", "Gb/s"])
    }

    /// Decimal rate with at most three integer digits, so the menu bar text stays
    /// bounded: a value that would round to 1000 moves up a unit, and anything from
    /// 999.95 G up (no real link reaches it) shows as "999+".
    private static func scaledRate(_ v: Double, units: [String]) -> String {
        switch v {
        // v is finite and >= 0 here, and each case bounds it, so these Int() calls cannot trap.
        case ..<1_000:              return "\(Int(v)) \(units[0])"
        case ..<100_000:            return "\(Int(v / 1_000)) \(units[1])"
        case ..<999_950_000:        return String(format: "%.1f %@", v / 1_000_000, units[2])
        case ..<999_950_000_000:    return String(format: "%.1f %@", v / 1_000_000_000, units[3])
        default:                    return "999+ \(units[3])"
        }
    }

    static func temperature(_ value: Double?, unit: TemperatureUnit) -> String {
        guard let value, let converted = unit.value(fromCelsius: value), let whole = Int(safely: converted) else { return "–" }
        return "\(whole) \(unit.symbol)"
    }

    static func percent(_ value: Double) -> String {
        guard value.isFinite, let v = Int(safely: value) else { return "–" }
        return "\(v)%"
    }

    /// Strips characters that could alter how a menu row renders from strings that come from
    /// outside the app (process names, interface names): controls (Cc, incl. tab/newline/CR),
    /// format characters (Cf: bidi overrides, zero-width joiners), line/paragraph separators
    /// (U+2028/U+2029, which would render as a line break and fake an extra row) and private use.
    static func sanitized(_ text: String) -> String {
        let dropped: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse]
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !dropped.contains($0.properties.generalCategory) }))
    }

    static func percent1(_ value: Double) -> String {
        guard value.isFinite else { return "–" }
        return String(format: "%.1f%%", value)
    }

    /// `.memory` = binary units like Activity Monitor; `.file` = decimal like Finder.
    static func bytes(_ bytes: UInt64, style: ByteCountFormatter.CountStyle = .file) -> String {
        let f = ByteCountFormatter()
        f.countStyle = style
        return f.string(fromByteCount: Int64(clamping: bytes))
    }
    /// A memory or storage size counted the chosen way.
    static func bytes(_ bytes: UInt64, unit: ByteUnit) -> String { self.bytes(bytes, style: unit.countStyle) }

    /// Compact, decimal transfer rate: "512 B/s", "85 KB/s", "1.2 MB/s", "1.1 GB/s", "999+ GB/s".
    static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite else { return "–" }
        return scaledRate(max(0, bytesPerSecond), units: ["B/s", "KB/s", "MB/s", "GB/s"])
    }

    static func celsius(_ value: Double?) -> String {
        temperature(value, unit: .celsius)
    }

    static func row(_ label: String, _ value: String) -> String { "\(label)\t\(value)" }
}

// MARK: - sysctl helpers

enum Sysctl {
    static func int(_ name: String) -> Int? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        switch size {
        case 4: return Int(Int32(truncatingIfNeeded: value))
        default: return Int(value)
        }
    }

    static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        buf.append(0)   // guarantee termination even if the kernel didn't NUL-terminate
        return String(cString: buf)
    }
}

// The menu path formats accepted frames directly; it never asks a legacy driver to read.
extension Module {
    var category: ModuleCategory? {
        switch self {
        case is CPUModule: return .cpu
        case is GPUModule: return .gpu
        case is RAMModule: return .ram
        case is DiskModule: return .disk
        case is NetworkModule: return .network
        case is SensorsModule: return .sensors
        case is BatteryModule: return .battery
        default: return nil
        }
    }
    func renderAccepted(_ frames: [MonitoringDelivery], temperatureUnit: TemperatureUnit = .celsius, networkUnit: NetworkUnit = .bytes,
                        byteUnits: ByteUnits = ByteUnits()) -> ModuleSnapshot? {
        switch self {
        case let m as CPUModule: return m.render(frames)
        case let m as GPUModule: return m.render(frames, memoryUnit: byteUnits.memory)
        case let m as RAMModule: return m.render(frames, memoryUnit: byteUnits.memory)
        case let m as DiskModule: return m.render(frames, storageUnit: byteUnits.storage)
        case let m as NetworkModule: return m.render(frames, networkUnit: networkUnit)
        case let m as SensorsModule: return m.render(frames, temperatureUnit: temperatureUnit)
        case let m as BatteryModule: return m.render(frames)
        default: return nil
        }
    }
}

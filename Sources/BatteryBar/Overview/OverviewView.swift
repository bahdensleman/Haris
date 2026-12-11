import AppKit
import BatteryBarCore
import BatteryBarPlatform

// Overview presentation. The default is honest unavailable; an injected controller installs
// runtime-backed graphs and navigation without changing the reference card layout.

// MARK: - Display model

enum OverviewReading: Equatable {
    case measuring
    case value(Double, displayTime: Date, isStale: Bool)
    case unavailable(UnavailableReason)

    init(sample: MetricSample?, expecting: MetricUnit) {
        guard let sample else { self = .unavailable(.missingSource); return }
        guard sample.unit == expecting else { self = .unavailable(.failed); return }
        switch sample.state {
        case .measuring: self = .measuring
        case .available(let number): self = .value(number.value, displayTime: sample.displayTime, isStale: false)
        case .stale(let number): self = .value(number.value, displayTime: sample.displayTime, isStale: true)
        case .unavailable(let reason): self = .unavailable(reason)
        }
    }
}

/// Verbatim text reading (no numeric parsing); shown as the battery card's capacity row, named by its source.
enum OverviewTextReading: Equatable {
    case measuring
    case value(String, displayTime: Date, isStale: Bool)
    case unavailable(UnavailableReason)
}

enum OverviewLiveStatus: Equatable { case live, measuring, stale, notLive }

/// The Network card's connection rows (Issue #439).
enum OverviewConnection: Equatable {
    case measuring
    case unavailable(UnavailableReason)
    /// macOS reports no primary interface.
    case notConnected
    case connected(kind: NetworkConnectionKind?, name: String?, localIP: String?, router: String?, isStale: Bool)
}

struct OverviewDiskCategory: Equatable {
    let name: String
    let bytes: UInt64
}

/// Where the categories come from: the Disk page scan they were taken from.
struct OverviewDiskSource: Equatable {
    let scope: String
    let date: Date
    /// Refreshed by Haris on its own rather than scanned on the Disk page.
    var automatic = false
    /// 1.1.1 T1: categories whose size is partly from an earlier scan, and the oldest such date.
    var asOf: [String] = []
    var asOfDate: Date?
    /// A protected folder was never measured, so Other may hold it.
    var unmeasured = false
}

enum OverviewDiskReading: Equatable {
    case measuring
    case unavailable(UnavailableReason)
    case capacity(used: UInt64, total: UInt64, free: UInt64, displayTime: Date, isStale: Bool,
                  categories: [OverviewDiskCategory], source: OverviewDiskSource? = nil)
}

struct OverviewDisplay: Equatable {
    let liveStatus: OverviewLiveStatus
    let cpu, gpu, memory, temperature, fanRPM, download, upload: OverviewReading
    let batteryCharge, batteryHealth, batteryCycles, batteryTemperature: OverviewReading
    let batteryMaximumCapacity: OverviewTextReading
    /// Where the capacity figure came from; it names the battery card's row (nil: no figure).
    let batteryCapacitySource: CapacitySource?
    let disk: OverviewDiskReading
    let returnRefresh: ReturnRefreshState
    let connection: OverviewConnection
    /// The sensors list no fan and no fan speed was read: the CPU card shows the temperature alone.
    let fanless: Bool

    init(liveStatus: OverviewLiveStatus, cpu: OverviewReading, gpu: OverviewReading, memory: OverviewReading,
         temperature: OverviewReading, fanRPM: OverviewReading, download: OverviewReading, upload: OverviewReading,
         batteryCharge: OverviewReading, batteryHealth: OverviewReading, batteryCycles: OverviewReading,
         batteryTemperature: OverviewReading, disk: OverviewDiskReading,
         batteryMaximumCapacity: OverviewTextReading = .unavailable(.missingSource), batteryCapacitySource: CapacitySource? = nil,
         returnRefresh: ReturnRefreshState = .idle, connection: OverviewConnection = .unavailable(.missingSource),
         fanless: Bool = false) {
        self.liveStatus = liveStatus
        self.cpu = cpu; self.gpu = gpu; self.memory = memory; self.temperature = temperature
        self.fanRPM = fanRPM; self.download = download; self.upload = upload
        self.batteryCharge = batteryCharge; self.batteryHealth = batteryHealth
        self.batteryCycles = batteryCycles; self.batteryTemperature = batteryTemperature
        self.batteryMaximumCapacity = batteryMaximumCapacity
        self.batteryCapacitySource = batteryCapacitySource
        self.disk = disk
        self.returnRefresh = returnRefresh
        self.connection = connection
        self.fanless = fanless
    }

    static let unavailable = OverviewDisplay(
        liveStatus: .notLive, cpu: .unavailable(.missingSource), gpu: .unavailable(.missingSource),
        memory: .unavailable(.missingSource), temperature: .unavailable(.missingSource),
        fanRPM: .unavailable(.missingSource), download: .unavailable(.missingSource),
        upload: .unavailable(.missingSource), batteryCharge: .unavailable(.missingSource),
        batteryHealth: .unavailable(.missingSource), batteryCycles: .unavailable(.missingSource),
        batteryTemperature: .unavailable(.missingSource), disk: .unavailable(.missingSource))
}

// MARK: - Formatting (fixed en_US conventions, injected time zone)

struct OverviewFormat {
    static let dash = "—"
    /// Passive inspection count of `DateFormatter`s this type has created (Issue #388 tests).
    static private(set) var dateFormatterCreations = 0
    private let timeZone: TimeZone
    /// Presentation unit for Celsius readings; readings themselves stay raw Celsius.
    let temperatureUnit: TemperatureUnit
    /// Presentation unit for network rates; readings themselves stay raw bytes per second.
    let networkUnit: NetworkUnit
    /// How memory and storage sizes are counted; the Disk card uses the storage choice.
    let byteUnits: ByteUnits

    init(timeZone: TimeZone = .current, temperatureUnit: TemperatureUnit = .celsius, networkUnit: NetworkUnit = .bytes,
         byteUnits: ByteUnits = ByteUnits()) {
        self.timeZone = timeZone
        self.temperatureUnit = temperatureUnit
        self.networkUnit = networkUnit
        self.byteUnits = byteUnits
    }

    /// The same formatter (same injected time zone and other units) presenting temperatures in `unit`.
    func with(temperatureUnit unit: TemperatureUnit) -> OverviewFormat {
        OverviewFormat(timeZone: timeZone, temperatureUnit: unit, networkUnit: networkUnit, byteUnits: byteUnits)
    }

    /// The same formatter (same injected time zone and other units) selecting `unit` for network rates.
    func with(networkUnit unit: NetworkUnit) -> OverviewFormat {
        OverviewFormat(timeZone: timeZone, temperatureUnit: temperatureUnit, networkUnit: unit, byteUnits: byteUnits)
    }

    /// The same formatter (same injected time zone and other units) counting sizes with `units`.
    func with(byteUnits units: ByteUnits) -> OverviewFormat {
        OverviewFormat(timeZone: timeZone, temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: units)
    }

    /// Whole-number temperature in the selected unit; the raw Celsius domain was validated before conversion.
    private func temperatureNumber(_ celsius: Double) -> Int? {
        guard let converted = temperatureUnit.value(fromCelsius: celsius), converted.isFinite else { return nil }
        return Self.whole(converted)
    }

    /// The reading's number when it is finite and inside the unit's domain.
    func validValue(_ reading: OverviewReading, unit: MetricUnit) -> Double? {
        guard case .value(let x, _, _) = reading, x.isFinite else { return nil }
        let range: ClosedRange<Double>
        switch unit {
        case .percent: range = 0...100
        case .celsius: range = -50...200
        case .bytes, .bytesPerSecond, .count: range = 0...1e18
        case .watts, .seconds: return nil
        }
        return range.contains(x) ? x : nil
    }

    func text(_ reading: OverviewReading, unit: MetricUnit) -> String {
        guard let x = validValue(reading, unit: unit) else { return Self.dash }
        switch unit {
        case .percent: return "\(Self.whole(x))%"
        case .celsius:
            guard let n = temperatureNumber(x) else { return Self.dash }
            return "\(n) \(temperatureUnit.symbol)"
        case .bytes: return Self.scaled(x, perSecond: false)
        case .bytesPerSecond:
            // x is already inside the raw 0...1e18 B/s domain; bits conversion (x8) is not revalidated against it.
            guard let converted = networkUnit.value(fromBytesPerSecond: x), converted.isFinite else { return Self.dash }
            return Self.scaled(converted, perSecond: true, units: networkUnit == .bits ? Self.bitUnits : Self.byteUnits)
        case .count: return Self.grouped(UInt64(x.rounded(.toNearestOrAwayFromZero)))
        case .watts, .seconds: return Self.dash
        }
    }

    /// Fan speed in rpm (0...100000), grouped; nil when not a valid current/stale number.
    func rpm(_ reading: OverviewReading) -> String? {
        guard case .value(let x, _, _) = reading, x.isFinite, (0.0...100_000.0).contains(x) else { return nil }
        return Self.grouped(UInt64(x.rounded(.toNearestOrAwayFromZero)))
    }

    /// A storage size, counted the chosen way.
    func bytesText(_ bytes: UInt64) -> String {
        Self.scaled(Double(bytes), perSecond: false, units: Self.byteUnits, base: byteUnits.storage == .binary ? 1024 : 1000)
    }

    func caption(_ reading: OverviewReading, unit: MetricUnit) -> String? {
        switch reading {
        case .measuring: return "Measuring…"
        case .unavailable(let reason): return caption(reason: reason)
        case .value(_, let date, let stale):
            guard validValue(reading, unit: unit) != nil else { return "Unavailable" }
            return stale ? staleCaption(date) : nil
        }
    }

    /// Worst caption of the two network readings, independent of download/upload order.
    func networkCaption(_ download: OverviewReading, _ upload: OverviewReading) -> String? {
        func rank(_ caption: String) -> Int {
            switch caption {
            case "Unavailable": return 6
            case "Not connected": return 5
            case "Not supported": return 4
            case "No battery": return 3
            case "Measuring…": return 2
            default: return 1
            }
        }
        let captions = [caption(download, unit: .bytesPerSecond), caption(upload, unit: .bytesPerSecond)].compactMap { $0 }
        return captions.min { rank($0) != rank($1) ? rank($0) > rank($1) : $0 < $1 }
    }

    /// Semantic value color: stale secondary label, unavailable/measuring/invalid tertiary label, otherwise primary.
    func tone(_ reading: OverviewReading, unit: MetricUnit) -> NSColor {
        guard validValue(reading, unit: unit) != nil, case .value(_, _, let stale) = reading else {
            return OverviewPalette.unavailable
        }
        return stale ? OverviewPalette.stale : .labelColor
    }

    func rpmCaption(_ reading: OverviewReading) -> String? {
        if case .value = reading, rpm(reading) == nil { return "Unavailable" }
        return caption(reading, unit: .count)
    }

    func caption(reason: UnavailableReason) -> String {
        switch reason {
        case .baselineRequired: return "Measuring…"
        case .unsupported: return "Not supported"
        case .noBattery: return "No battery"
        case .missingSource: return "Not connected"
        case .nonFinite, .failed, .cancelled, .oversized: return "Unavailable"
        }
    }

    /// "From your scan of Home, Oct 20 at 10:42 AM"; just the scope when the date can't be shown.
    /// A refresh Haris made on its own: "Updated automatically, 2 hours ago", counted to `now`.
    func scanNote(_ source: OverviewDiskSource, now: Date) -> String {
        scanSource(source, now: now) + asOf(source)
    }
    /// " · Library and Documents as of Oct 20": sizes kept from an earlier scan (1.1.1 T1).
    private func asOf(_ source: OverviewDiskSource) -> String {
        DiskBreakdown.asOf(source.asOf, since: source.asOfDate, timeZone: timeZone)
    }
    private func scanSource(_ source: OverviewDiskSource, now: Date) -> String {
        if source.automatic { return "Updated automatically, \(DiskBreakdown.ago(source.date, now: now))" }
        let base = "From your scan of \(source.scope)"
        guard let time = timeString(source.date) else { return base }
        return "\(base), \(Self.formatter("MMM d", timeZone: timeZone).string(from: source.date)) at \(time)"
    }

    func staleCaption(_ date: Date) -> String {
        timeString(date).map { "Stale · \($0)" } ?? "Stale"
    }

    /// nil for dates that cannot be shown honestly.
    func timeString(_ date: Date) -> String? {
        let t = date.timeIntervalSince1970
        guard t.isFinite, abs(t) < 253_402_300_799 else { return nil }
        return Self.formatter("h:mm a", timeZone: timeZone).string(from: date)
    }

    /// One fixed en_US Gregorian formatter per time zone and pattern, made on first use (Issue #388).
    private struct FormatterKey: Hashable { let timeZone: TimeZone; let format: String }
    private static var formatters: [FormatterKey: DateFormatter] = [:]
    private static let formattersLock = NSLock()
    private static func formatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
        formattersLock.lock(); defer { formattersLock.unlock() }
        let key = FormatterKey(timeZone: timeZone, format: format)
        if let cached = formatters[key] { return cached }
        let formatter = DateFormatter()
        dateFormatterCreations += 1
        formatter.locale = Locale(identifier: "en_US")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        formatters[key] = formatter
        return formatter
    }

    // MARK: Spoken forms

    private func stateWord(_ reading: OverviewReading) -> String? {
        switch reading {
        case .measuring: return "measuring"
        case .unavailable: return "unavailable"
        case .value: return nil
        }
    }

    func spoken(_ reading: OverviewReading, unit: MetricUnit) -> String {
        if let word = stateWord(reading) { return word }
        guard let x = validValue(reading, unit: unit) else { return "invalid value" }
        switch unit {
        case .percent: return "\(Self.whole(x)) percent"
        case .celsius:
            guard let n = temperatureNumber(x) else { return "invalid value" }
            return "\(n) degrees \(temperatureUnit.spokenName)"
        default: return text(reading, unit: unit)
        }
    }

    func spokenRPM(_ reading: OverviewReading) -> String {
        if let word = stateWord(reading) { return word }
        return rpm(reading).map { "\($0) rpm" } ?? "invalid value"
    }

    func help(_ reading: OverviewReading) -> String? {
        guard case .value(_, let date, let stale) = reading else { return nil }
        return help(date: date, stale: stale)
    }

    func help(date: Date, stale: Bool) -> String {
        let time = timeString(date)
        if stale { return "Stale" + (time.map { ", as of \($0)" } ?? "") }
        return time.map { "Current, updated \($0)" } ?? "Current"
    }

    // MARK: Verbatim text readings

    /// The supplied text when it is a value with visible content; empty or blank text is not a value.
    private func shownText(_ reading: OverviewTextReading) -> (text: String, date: Date, stale: Bool)? {
        guard case .value(let text, let date, let stale) = reading,
              BatteryCapacityEstimate.validatedDisplayText(text) != nil else { return nil }
        return (text, date, stale)
    }

    func verbatimText(_ reading: OverviewTextReading) -> String { shownText(reading)?.text ?? Self.dash }

    /// Same value-color semantics as numeric readings: stale secondary, unavailable/measuring tertiary.
    func verbatimTone(_ reading: OverviewTextReading) -> NSColor {
        guard let shown = shownText(reading) else { return OverviewPalette.unavailable }
        return shown.stale ? OverviewPalette.stale : .labelColor
    }

    func verbatimSpoken(_ reading: OverviewTextReading) -> String {
        if let shown = shownText(reading) { return shown.text }
        if case .measuring = reading { return "measuring" }
        return "unavailable"
    }

    func verbatimHelp(_ reading: OverviewTextReading) -> String? {
        shownText(reading).map { help(date: $0.date, stale: $0.stale) }
    }

    func groupLabel(_ name: String, _ reading: OverviewReading, spoken: String, valid: Bool) -> String {
        switch reading {
        case .measuring: return "\(name), measuring"
        case .unavailable: return "\(name), unavailable"
        case .value(_, let date, let stale):
            guard valid else { return "\(name), invalid value" }
            if stale { return "\(name), stale" + (timeString(date).map { ", as of \($0)" } ?? "") }
            return "\(name) \(spoken)"
        }
    }

    // MARK: Numbers

    private static func whole(_ x: Double) -> Int { Int(x.rounded(.toNearestOrAwayFromZero)) }

    static func grouped(_ n: UInt64) -> String {
        let digits = Array(String(n))
        var out = ""
        for (index, ch) in digits.enumerated() {
            if index > 0 && (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return out
    }

    /// Decimal (1000-based) units with one decimal below 10, whole numbers above, and rollover after rounding.
    private static let byteUnits = ["B", "KB", "MB", "GB", "TB"]
    private static let bitUnits = ["b", "Kb", "Mb", "Gb", "Tb"]

    static func scaled(_ x: Double, perSecond: Bool) -> String {
        scaled(x, perSecond: perSecond, units: byteUnits)
    }

    private static func scaled(_ x: Double, perSecond: Bool, units: [String], base: Double = 1000) -> String {
        var k = 0
        while true {
            let s = x / pow(base, Double(k))
            let r = (k > 0 && s < 10) ? (s * 10).rounded(.toNearestOrAwayFromZero) / 10
                                      : s.rounded(.toNearestOrAwayFromZero)
            if r >= base && k < 4 { k += 1; continue }
            let whole = r.rounded(.towardZero)
            let tenth = Int(((r - whole) * 10).rounded())
            var out = grouped(UInt64(whole))
            if tenth > 0 { out += ".\(tenth)" }
            return "\(out) \(units[k])" + (perSecond ? "/s" : "")
        }
    }
}

// MARK: - Disk model

private struct OverviewDiskModel {
    struct Segment { let name: String; let bytes: UInt64; let color: NSColor; var isOther = false }
    let used: UInt64, total: UInt64, free: UInt64
    let segments: [Segment]
    /// The segments are the categories given, not just Used.
    let categorized: Bool
    /// B8: the named categories add up to more than the used space (files that
    /// share storage), so Other is left out rather than anything scaled.
    let overflow: Bool
    /// What the bar's fractions are of: the total, or more when files share storage.
    let scale: UInt64

    /// nil when totals are inconsistent, out of domain, or overflow. `limit` is how
    /// many categories are named; the rest is in Other.
    init?(used: UInt64, total: UInt64, free: UInt64, categories: [OverviewDiskCategory],
          limit: Int = DiskCategories.shownCount) {
        guard total > 0, total <= 1_000_000_000_000_000_000, used <= total, free <= total else { return nil }
        let (sum, overflow) = used.addingReportingOverflow(free)
        guard !overflow, sum <= total else { return nil }
        self.used = used; self.total = total; self.free = free

        // The largest categories, exactly as the disk popover lists them.
        let rows = DiskCategoryList.shown(categories, bytes: \.bytes, name: \.name, used: used, limit: limit)
        // Checked for overflow by `shown`, which gives no rows when the sum overflows.
        let namedSum = rows.named.reduce(UInt64(0)) { $0 + $1.bytes }
        var segs: [Segment] = []
        categorized = !rows.named.isEmpty
        self.overflow = categorized && rows.overflow
        if categorized {
            for (index, category) in rows.named.enumerated() {
                segs.append(Segment(name: category.name, bytes: category.bytes,
                                    color: OverviewPalette.diskColors[index % OverviewPalette.diskColors.count]))
            }
            if let other = rows.other {
                segs.append(Segment(name: "Other", bytes: other, color: OverviewPalette.gray, isOther: true))
            }
            let (shown, over) = namedSum.addingReportingOverflow(free)
            scale = over ? .max : max(total, shown)
        } else {
            if used > 0 { segs.append(Segment(name: "Used", bytes: used, color: OverviewPalette.diskColors[0])) }
            scale = total
        }
        segments = segs
    }

    /// What the Other row holds, shown when the pointer rests on it.
    static func otherHelp(_ source: OverviewDiskSource?) -> String {
        var parts = ["Space the scan couldn't attribute: macOS's helper volumes (virtual memory, recovery), other volumes"
                     + " on the same disk, protected or unreadable files, and the smaller categories."]
        if source?.scope == "Home" { parts.append("It also includes macOS, apps and everything outside your Home folder.") }
        if source?.unmeasured == true { parts.append("Some protected folders weren't measured without Full Disk Access.") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Palette and metrics

enum OverviewPalette {
    static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    private static func c(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
    static func sidebar(_ dark: Bool) -> NSColor { dark ? c(32, 35, 41) : c(234, 238, 246) }
    static func pane(_ dark: Bool) -> NSColor { dark ? c(23, 24, 28) : c(250, 250, 252) }
    static func card(_ dark: Bool) -> NSColor { dark ? c(35, 37, 43) : c(255, 255, 255) }
    static func track(_ dark: Bool) -> NSColor { dark ? c(61, 63, 68) : c(233, 234, 238) }
    static func border(_ dark: Bool) -> NSColor { dark ? c(52, 54, 60) : c(226, 228, 235) }
    static func separator(_ dark: Bool) -> NSColor { dark ? c(48, 50, 56) : c(238, 239, 244) }
    static let green = c(52, 199, 89)
    static let amber = c(255, 159, 10)
    static let gray = c(142, 142, 147)
    static let availableDot = c(174, 174, 178)
    /// Value text semantics: current = primary label, stale = secondary label,
    /// unavailable/measuring/invalid = tertiary label. Dynamic, so they follow the appearance.
    static let stale = NSColor.secondaryLabelColor
    static let unavailable = NSColor.tertiaryLabelColor
    /// One color per reading, the same on Overview and Reports.
    static let cpu = c(10, 132, 255), memory = c(175, 82, 222), temperature = c(255, 149, 0)
    static let network = c(48, 176, 199), charge = NSColor.systemGreen
    /// One per named disk category, in the approved mockup's order (B8); Other is `gray`.
    static let diskColors = [c(10, 132, 255), c(175, 82, 222), c(48, 176, 199), c(255, 149, 0), c(255, 55, 95)]
}

enum OverviewMetrics {
    static func width(_ text: String, _ font: NSFont?) -> CGFloat {
        ceil(NSAttributedString(string: text, attributes: [.font: font ?? NSFont.systemFont(ofSize: 13)]).size().width)
    }
    static func height(_ font: NSFont?) -> CGFloat {
        let f = font ?? NSFont.systemFont(ofSize: 13)
        return ceil(f.ascender - f.descender + f.leading)
    }
}

private func ovFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    .systemFont(ofSize: size, weight: weight)
}

// MARK: - Building blocks

final class OverviewLabelCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect { rect }
    override func titleRect(forBounds rect: NSRect) -> NSRect { rect }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        // NSTextFieldCell applies a small horizontal title inset even when its
        // title and drawing rects are overridden. Labels are measured exactly,
        // so draw the attributed title at the measured origin to avoid clipping
        // the final glyph at the view boundary.
        var title = attributedStringValue
        guard title.length > 0 else { return }
        // A label asked to truncate shows as much of its text as fits, ending in an ellipsis; the
        // stored string value stays complete.
        if lineBreakMode == .byTruncatingTail, title.size().width > cellFrame.width + 0.5 {
            title = Self.truncated(title, toFit: cellFrame.width)
        }
        let width = title.size().width
        let x = alignment == .right ? cellFrame.maxX - width : cellFrame.minX
        // NSAttributedString.draw(at:) uses the line-box origin in this flipped
        // text field, not a baseline coordinate.
        title.draw(at: NSPoint(x: x, y: cellFrame.minY))
    }

    /// Longest whole-character prefix followed by an ellipsis that fits `width` (just the ellipsis if none does).
    private static func truncated(_ title: NSAttributedString, toFit width: CGFloat) -> NSAttributedString {
        let attributes = title.attributes(at: 0, effectiveRange: nil)
        let characters = Array(title.string)
        func candidate(_ count: Int) -> NSAttributedString {
            NSAttributedString(string: String(characters.prefix(count)) + "…", attributes: attributes)
        }
        var low = 0, high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if candidate(mid).size().width <= width { low = mid } else { high = mid - 1 }
        }
        return candidate(low)
    }
}

/// Single-line label whose frame is sized from measured attributed text; clips by default and ellipsizes
/// only when `lineBreakMode` is `.byTruncatingTail` and its frame is narrower than the text.
final class OverviewLabel: NSTextField {
    override class var cellClass: AnyClass? { get { OverviewLabelCell.self } set {} }

    convenience init(id: String, font: NSFont, color: NSColor = .labelColor,
                     alignment: NSTextAlignment = .left, accessible: Bool = false) {
        self.init(labelWithString: "")
        self.font = font
        textColor = color
        self.alignment = alignment
        lineBreakMode = .byClipping
        maximumNumberOfLines = 1
        isSelectable = false
        setAccessibilityIdentifier(id)
        setAccessibilityElement(accessible)
    }

    func place(x: CGFloat, midY: CGFloat, maxWidth: CGFloat = .greatestFiniteMagnitude) {
        let h = OverviewMetrics.height(font)
        frame = NSRect(x: x, y: midY - h / 2, width: min(OverviewMetrics.width(stringValue, font), max(0, maxWidth)), height: h)
    }

    func place(right: CGFloat, midY: CGFloat, maxWidth: CGFloat = .greatestFiniteMagnitude) {
        let h = OverviewMetrics.height(font)
        let w = min(OverviewMetrics.width(stringValue, font), max(0, maxWidth))
        frame = NSRect(x: right - w, y: midY - h / 2, width: w, height: h)
    }

    func setOptional(_ text: String?) {
        stringValue = text ?? ""
        isHidden = text == nil
    }
}

final class OverviewDotView: NSView {
    var color: NSColor = OverviewPalette.gray { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    init(id: String) {
        super.init(frame: .zero)
        setAccessibilityIdentifier(id)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

final class OverviewBarView: NSView {
    var segments: [(fraction: CGFloat, color: NSColor)] = [] { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    init(id: String) {
        super.init(frame: .zero)
        setAccessibilityIdentifier(id)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        let dark = OverviewPalette.isDark(self)
        let capsule = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        OverviewPalette.track(dark).setFill()
        capsule.fill()
        guard !segments.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        capsule.addClip()
        var x: CGFloat = 0
        for segment in segments {
            let w = bounds.width * max(0, min(1, segment.fraction))
            segment.color.setFill()
            NSRect(x: x, y: 0, width: w, height: bounds.height).fill()
            x += w
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class OverviewBatteryGlyph: NSView {
    var fraction: CGFloat? { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    init(id: String) {
        super.init(frame: .zero)
        setAccessibilityIdentifier(id)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        let body = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.5, width: 97, height: 47), xRadius: 11, yRadius: 11)
        body.lineWidth = 3
        NSColor.tertiaryLabelColor.setStroke()
        body.stroke()
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 101, y: 17, width: 6, height: 16), xRadius: 3, yRadius: 3).fill()
        if let fraction {
            let w = 86 * max(0, min(1, fraction))
            guard w > 0 else { return }
            OverviewPalette.green.setFill()
            NSBezierPath(roundedRect: NSRect(x: 7, y: 7, width: w, height: 36), xRadius: 7, yRadius: 7).fill()
        }
    }
}

private func ovImageView(_ symbol: String, id: String, tint: NSColor) -> NSImageView {
    let view = NSImageView()
    view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.contentTintColor = tint
    view.setAccessibilityIdentifier(id)
    view.setAccessibilityElement(false)
    return view
}

private func ovFutureButton(_ id: String, title: String, help: String) -> NSButton {
    let button = NSButton(title: title, target: nil, action: nil)
    button.bezelStyle = .rounded
    button.font = ovFont(13)
    button.isEnabled = false
    button.toolTip = help
    button.setAccessibilityIdentifier("overview.button.\(id)")
    button.setAccessibilityLabel(title)
    button.setAccessibilityHelp(help)
    return button
}

private struct OverviewAXSpec {
    let label: String
    let value: String?
    let help: String?
    let source: NSView
}

/// Base card: painted in draw(_:), exposed as one accessibility group with explicit children.
class OverviewCardView: NSView {
    override var isFlipped: Bool { true }

    init(id: String) {
        super.init(frame: .zero)
        setAccessibilityIdentifier(id)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dark = OverviewPalette.isDark(self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        OverviewPalette.card(dark).setFill()
        path.fill()
        OverviewPalette.border(dark).setStroke()
        path.lineWidth = 1
        path.stroke()
        drawExtras(dark)
    }

    func drawExtras(_ dark: Bool) {}
    func arrange() {}

    fileprivate func title(_ text: String, id: String) -> OverviewLabel {
        let label = OverviewLabel(id: id, font: ovFont(13, .semibold))
        label.stringValue = text
        addSubview(label)
        return label
    }

    /// `controls` are real subviews (buttons, fields) exposed after the synthesized text children.
    fileprivate func setAX(label: String, children: [OverviewAXSpec], controls: [NSView] = []) {
        setAccessibilityLabel(label)
        let elements: [Any] = children.map { spec in
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityLabel(spec.label)
            if let value = spec.value { element.setAccessibilityValue(value) }
            if let help = spec.help { element.setAccessibilityHelp(help) }
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(spec.source.frame)
            return element
        }
        setAccessibilityChildren(elements + controls)
    }
}

// MARK: - Upper cards

/// Shared process-list presentation, with session-only expansion and no acquisition.
fileprivate class OverviewProcessSection: NSView {
    // Use AppKit's cell drawing for compact links. Its view-backed button
    // content can choose a larger title font than the measured cell on newer
    // macOS versions, overflowing a small borderless control.
    private final class LinkCell: NSButtonCell {
        private var titleSize: NSSize {
            NSSize(width: OverviewMetrics.width(title, font), height: OverviewMetrics.height(font))
        }
        private var symbolSize: NSSize {
            guard let image, image.size.height > 0 else { return .zero }
            let scale = min(1, 10 / image.size.height)
            return NSSize(width: ceil(image.size.width * scale), height: ceil(image.size.height * scale))
        }
        override var cellSize: NSSize {
            NSSize(width: titleSize.width + (image == nil ? 0 : 4 + symbolSize.width),
                   height: max(titleSize.height, symbolSize.height))
        }
        override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
            // Borderless links need only their text, symbol and the gap between
            // them; the standard button cell also reserves unused bezel padding.
            let color = isEnabled ? ((controlView as? NSButton)?.contentTintColor ?? .linkColor) : .disabledControlTextColor
            let titleRect = NSRect(x: cellFrame.minX, y: cellFrame.midY - titleSize.height / 2,
                                   width: titleSize.width, height: titleSize.height)
            NSAttributedString(string: title, attributes: [.font: font ?? ovFont(10),
                .foregroundColor: isHighlighted ? NSColor.labelColor : color]).draw(in: titleRect)
            let symbolRect = NSRect(x: titleRect.maxX + 4, y: cellFrame.midY - symbolSize.height / 2,
                                    width: symbolSize.width, height: symbolSize.height)
            image?.withSymbolConfiguration(.init(paletteColors: [color]))?.draw(
                in: symbolRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
    private final class LinkButton: NSButton {
        override class var cellClass: AnyClass? { get { LinkCell.self } set {} }
    }
    private final class Separator: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.setFill()
            bounds.fill()
        }
    }
    /// The grey "System" or "Tool" badge after a row's name (B7 mockup, option A).
    private final class MarkBadge: NSView {
        let label = OverviewLabel(id: "", font: ovFont(9), color: .secondaryLabelColor)
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            label.identifier = NSUserInterfaceItemIdentifier("overview.process.mark")
            addSubview(label)
        }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.secondaryLabelColor.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        }
    }
    private final class Row: NSView {
        let icon = NSImageView()
        let name = OverviewLabel(id: "", font: ovFont(11))
        let mark = MarkBadge(frame: .zero)
        let value = OverviewLabel(id: "", font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                  color: .secondaryLabelColor, alignment: .right)
        override var isFlipped: Bool { true }
        init(id: String) {
            super.init(frame: .zero)
            // Plain view identifiers, not accessibility ones: the page's accessible surface stays as it was.
            identifier = NSUserInterfaceItemIdentifier(id)
            icon.contentTintColor = .secondaryLabelColor
            name.identifier = NSUserInterfaceItemIdentifier("overview.process.name")
            value.identifier = NSUserInterfaceItemIdentifier("overview.process.value")
            icon.identifier = NSUserInterfaceItemIdentifier("overview.process.icon")
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.setAccessibilityElement(false)
            icon.isHidden = true
            mark.isHidden = true
            name.lineBreakMode = .byTruncatingTail
            [icon, name, mark, value].forEach(addSubview)
        }
        required init?(coder: NSCoder) { nil }
        func arrange(iconSize: CGFloat) {
            value.place(right: bounds.width, midY: bounds.midY, maxWidth: bounds.width)
            var x: CGFloat = 0
            if !icon.isHidden {
                icon.frame = NSRect(x: 0, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
                x = iconSize + 4
            }
            let room = max(0, value.frame.minX - 8 - x)
            let font = mark.label.font ?? ovFont(9)
            let textWidth = ceil(OverviewMetrics.width(mark.label.stringValue, font)), textHeight = OverviewMetrics.height(font)
            let badge = NSSize(width: textWidth + 8, height: min(bounds.height, ceil(textHeight) + 2))
            // The name comes first: the badge shows only beside the whole name.
            mark.isHidden = mark.label.stringValue.isEmpty
                || OverviewMetrics.width(name.stringValue, name.font) + 4 + badge.width > room
            guard !mark.isHidden else { return name.place(x: x, midY: bounds.midY, maxWidth: room) }
            name.place(x: x, midY: bounds.midY, maxWidth: room - badge.width - 4)
            mark.frame = NSRect(x: name.frame.maxX + 4, y: (bounds.height - badge.height) / 2, width: badge.width, height: badge.height)
            mark.label.frame = NSRect(x: 4, y: (badge.height - textHeight) / 2, width: textWidth, height: textHeight)
        }
    }
    private let title = OverviewLabel(id: "", font: ovFont(10), color: .secondaryLabelColor)
    private let info: NSImageView
    private let separators = [Separator(), Separator()]
    private let rows: [Row]
    private let unavailable = OverviewLabel(id: "", font: ovFont(11), color: .secondaryLabelColor)
    private let disclosure = LinkButton(title: "Show all 5", target: nil, action: nil)
    private let openButton: LinkButton?
    private let failure = OverviewLabel(id: "", font: ovFont(9), color: .secondaryLabelColor)
    private var count = 0
    private var expanded = false
    // Overview selects one size for both process cards after measuring the row.
    var usesLargeType = false
    var didResize: (() -> Void)?
    var openActivityMonitor: (() -> Void)?
    override var isFlipped: Bool { true }

    init(kind: String, title: String, tooltip: String, opensActivityMonitor: Bool = false) {
        info = ovImageView("info.circle", id: kind == "memory" ? "overview.memory.rssInfo" : "overview.cpu.info", tint: .secondaryLabelColor)
        openButton = opensActivityMonitor ? LinkButton(title: "Activity Monitor", target: nil, action: nil) : nil
        rows = (0..<5).map { Row(id: "overview.\(kind).row.\($0)") }
        super.init(frame: .zero)
        self.title.stringValue = title
        info.toolTip = tooltip
        unavailable.stringValue = "Not available right now"
        failure.stringValue = "Couldn't open Activity Monitor."
        failure.maximumNumberOfLines = 0
        failure.lineBreakMode = .byWordWrapping
        failure.isHidden = true
        for (index, separator) in separators.enumerated() {
            separator.setAccessibilityIdentifier("overview.\(kind).separator.\(index)")
            addSubview(separator)
        }
        [self.title, info, unavailable, failure].forEach(addSubview)
        rows.forEach(addSubview)
        for button in [disclosure, openButton].compactMap({ $0 }) {
            button.isBordered = false
            button.font = ovFont(9)
            button.contentTintColor = .linkColor
            button.alignment = .left
        }
        disclosure.target = self; disclosure.action = #selector(toggle)
        if let openButton {
            openButton.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .regular))
            openButton.imagePosition = .imageRight
            openButton.toolTip = "Open Activity Monitor"
            openButton.setAccessibilityIdentifier("overview.memory.openActivityMonitor")
            openButton.target = self; openButton.action = #selector(openMonitor)
            addSubview(openButton)
        }
        showRows([])
    }
    required init?(coder: NSCoder) { nil }

    func showRows(_ values: [(name: String, value: String, icon: NSImage?, mark: String?)]) {
        count = min(5, values.count)
        for (index, row) in rows.enumerated() {
            let shown = index < count ? values[index] : nil
            row.name.stringValue = shown?.name ?? ""
            row.value.stringValue = shown?.value ?? ""
            // The image is drawn scaled by the view; a shared icon object is never resized.
            row.icon.image = shown?.icon
            row.icon.isHidden = shown?.icon == nil
            row.mark.label.stringValue = shown?.mark ?? ""
            row.mark.isHidden = shown?.mark == nil
        }
        updateVisibility()
    }
    private var visibleCount: Int { min(count, expanded ? 5 : 3) }
    var keyControls: [NSView] { (disclosure.isHidden ? [] : [disclosure]) + (openButton.map { [$0] } ?? []) }
    private func updateVisibility() {
        for (index, row) in rows.enumerated() { row.isHidden = index >= visibleCount }
        unavailable.isHidden = count > 0
        disclosure.isHidden = count <= 3
        if disclosure.isHidden { disclosure.removeFromSuperview() }
        else {
            disclosure.title = expanded ? "Show fewer" : "Show all \(count)"
            if disclosure.superview == nil { addSubview(disclosure) }
        }
        needsLayout = true
    }
    func showOpenFailure(_ failed: Bool) {
        failure.isHidden = !failed
        didResize?()
    }
    @objc private func toggle() { expanded.toggle(); updateVisibility(); didResize?() }
    @objc private func openMonitor() { openActivityMonitor?() }
    func height(width: CGFloat) -> CGFloat { layoutContent(width: width, place: false) }
    override func layout() { super.layout(); arrange() }
    func arrange() { _ = layoutContent(width: bounds.width, place: true) }

    /// Use one measurement path for both cards. Wider cards get more breathing
    /// room; compact cards retain full text sizes and 14-point row targets.
    private func layoutContent(width: CGFloat, place: Bool) -> CGFloat {
        let width = max(0, width), roomy = usesLargeType
        let narrow = width < 150
        let rowHeight: CGFloat = roomy ? 18 : 14
        let gap: CGFloat = roomy ? 6 : (narrow ? 0 : 2)
        let titleFont = ovFont(roomy ? 11 : 10)
        let titleHeight = max(13, OverviewMetrics.height(titleFont) + 1)
        let footerHeight: CGFloat = narrow ? 11 : 14
        if place {
            title.font = titleFont
            unavailable.font = ovFont(roomy ? 12 : 11)
            for row in rows {
                row.mark.label.font = ovFont(roomy ? 10 : 9)
                row.name.font = ovFont(roomy ? 12 : 11)
                row.value.font = .monospacedDigitSystemFont(ofSize: roomy ? 12 : 11, weight: .regular)
            }
        }
        if place { separators[0].frame = NSRect(x: 0, y: 0, width: width, height: 1) }
        var y: CGFloat = roomy ? 7 : (narrow ? 1 : 4)
        if place {
            title.frame = NSRect(x: 0, y: y, width: min(OverviewMetrics.width(title.stringValue, titleFont), max(0, width - 18)), height: titleHeight)
            info.frame = NSRect(x: width - 12, y: y + (titleHeight - 12) / 2, width: 12, height: 12)
        }
        y += titleHeight + gap
        if count == 0 {
            if place { unavailable.place(x: 0, midY: y + rowHeight / 2, maxWidth: width) }
            y += rowHeight
        } else {
            for row in rows.prefix(visibleCount) {
                if place { row.frame = NSRect(x: 0, y: y, width: width, height: rowHeight); row.arrange(iconSize: roomy ? 14 : 12) }
                y += rowHeight
            }
        }
        y += gap
        if place { separators[1].frame = NSRect(x: 0, y: y, width: width, height: 1) }
        y += 1 + gap
        if !disclosure.isHidden, place {
            disclosure.frame = NSRect(x: 0, y: y, width: ceil(disclosure.cell?.cellSize.width ?? 0), height: footerHeight)
        }
        if let openButton, place {
            let buttonWidth = ceil(openButton.cell?.cellSize.width ?? 0)
            openButton.frame = NSRect(x: width - buttonWidth, y: y, width: buttonWidth, height: footerHeight)
        }
        y += footerHeight
        if !failure.isHidden {
            y += narrow ? 1 : 2
            // OverviewLabel draws at the measured origin without native cell
            // padding, keeping this fixed sentence on one line at minimum width.
            let height = OverviewMetrics.height(failure.font)
            if place { failure.frame = NSRect(x: 0, y: y, width: width, height: height) }
            y += height
        }
        return y
    }
}

fileprivate final class OverviewCPUProcesses: OverviewProcessSection {
    init() {
        super.init(kind: "cpu", title: "Top processes · CPU",
                   tooltip: "CPU % is measured over the past few seconds; 100% is one core.")
    }
    required init?(coder: NSCoder) { nil }
    /// Names, marks and icons for the rows; nil shows each record's own name (B7).
    var identify: ((ProcessRecord) -> ProcessIdentity)?
    func show(_ detail: ProcessDetail?) {
        // Preserve stable CPU ordering and distinct rows with duplicate names.
        let records = (detail?.records ?? []).enumerated().sorted {
            if $0.element.cpuPercent.value != $1.element.cpuPercent.value {
                return $0.element.cpuPercent.value > $1.element.cpuPercent.value
            }
            return $0.offset < $1.offset
        }.map(\.element)
        showRows(records.map { record in
            let value = record.cpuPercent.value
            var text = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value == 0 ? 0 : value)
            if text.hasSuffix(".0") { text.removeLast(2) }
            let identity = identify?(record)
            return (identity?.name ?? record.rawExecutableName, text + "%", identity?.icon, identity?.mark)
        })
    }
}

/// Pressure can live beside the aggregate value or above the byte summaries.
fileprivate final class OverviewMemoryPressure: NSView {
    private let label = OverviewLabel(id: "", font: ovFont(10))
    private let icon = ovImageView("circle.dashed", id: "", tint: .secondaryLabelColor)
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("overview.memory.pressure")
        addSubview(icon); addSubview(label)
    }
    required init?(coder: NSCoder) { nil }
    var contentWidth: CGFloat { 16 + OverviewMetrics.width(label.stringValue, label.font) }
    /// The symbol whose image is shown; the image is made again only when it changes.
    private var shownSymbol: String?
    func show(_ level: Int32?) {
        // The symbol and tint are shared with the memory popover.
        let pressure = MemoryPressurePresentation.Level(level)
        let color = MemoryPressurePresentation.color(pressure)
        switch pressure {
        case .normal: label.stringValue = "Normal pressure"
        case .warning: label.stringValue = "Warning pressure"
        case .critical: label.stringValue = "Critical pressure"
        case .other, .unknown: label.stringValue = "Pressure not available"
        }
        label.textColor = color
        let symbol = MemoryPressurePresentation.symbol(pressure)
        if symbol != shownSymbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            shownSymbol = symbol
        }
        icon.contentTintColor = color
    }
    func arrange() {
        icon.frame = NSRect(x: 0, y: 0, width: 12, height: 12)
        label.place(x: 16, midY: 6)
    }
}

/// Two titled values on one line: the left pair on the left edge, the right pair on the right edge
/// (Memory's Used | Swap, and the CPU card's Temperature | Fan since Issue #491).
fileprivate final class OverviewSummaryPair: NSView {
    let leftTitle: OverviewLabel, rightTitle: OverviewLabel
    let left: OverviewLabel, right: OverviewLabel
    /// Follows the card's process rows: 13 pt values when they use large type, else 12 pt.
    var usesLargeType = false
    /// A hidden right pair leaves the left value alone on its line (a Mac without a fan).
    var showsRight = true {
        didSet { rightTitle.isHidden = !showsRight; right.isHidden = !showsRight }
    }
    override var isFlipped: Bool { true }
    init(left leftName: String, right rightName: String, ids: (left: String, right: String),
         titleIDs: (left: String, right: String) = ("", "")) {
        leftTitle = OverviewLabel(id: titleIDs.left, font: ovFont(10), color: .secondaryLabelColor)
        rightTitle = OverviewLabel(id: titleIDs.right, font: ovFont(10), color: .secondaryLabelColor)
        left = OverviewLabel(id: ids.left, font: ovFont(12, .medium))
        right = OverviewLabel(id: ids.right, font: ovFont(12, .medium), alignment: .right)
        super.init(frame: .zero)
        leftTitle.stringValue = leftName; rightTitle.stringValue = rightName
        [leftTitle, rightTitle, left, right].forEach(addSubview)
    }
    required init?(coder: NSCoder) { nil }
    /// Keep each full-size value below its label. If both values are too wide,
    /// move the right-hand pair down far enough to avoid intersecting the left.
    private func summaryLayout(width: CGFloat) -> (font: NSFont, valueHeight: CGFloat, rightOffset: CGFloat, height: CGFloat) {
        let font = ovFont(usesLargeType ? 13 : 12, .medium)
        let valueHeight = OverviewMetrics.height(font)
        let leftWidth = OverviewMetrics.width(left.stringValue, font)
        let rightWidth = OverviewMetrics.width(right.stringValue, font)
        let rightLabelWidth = OverviewMetrics.width(rightTitle.stringValue, rightTitle.font)
        let offset: CGFloat = leftWidth + 8 + rightWidth > width ? valueHeight : 0
        // Normally the second label fits beside the first value. Very narrow
        // widths can instead require two fully stacked pairs.
        let rightOffset = offset > 0 && leftWidth + 8 + rightLabelWidth > width ? 12 + valueHeight : offset
        return (font, valueHeight, rightOffset, 12 + valueHeight + rightOffset + (rightOffset == 0 ? 3 : 0))
    }
    func height(width: CGFloat) -> CGFloat { summaryLayout(width: width).height }
    func arrange() {
        let summary = summaryLayout(width: bounds.width)
        left.font = summary.font; right.font = summary.font
        leftTitle.place(x: 0, midY: 6)
        rightTitle.place(right: bounds.width, midY: summary.rightOffset + 6)
        left.place(x: 0, midY: 12 + summary.valueHeight / 2)
        right.place(right: bounds.width, midY: summary.rightOffset + 12 + summary.valueHeight / 2)
    }
}

/// Memory summaries and the shared process section from independently valid receipts.
fileprivate final class OverviewMemoryProcesses: NSView {
    let pressure = OverviewMemoryPressure(frame: .zero)
    private let summary = OverviewSummaryPair(left: "Used", right: "Swap", ids: ("overview.memory.used", "overview.memory.swap"))
    private let section = OverviewProcessSection(kind: "memory", title: "Top processes · RSS",
        tooltip: "RSS is resident memory, not Activity Monitor's Memory column. Shared memory counts in each process, so rows don't add up to the total.", opensActivityMonitor: true)
    private var memory: MemoryDetail?
    private var records: [ProcessRecord] = []
    /// Names, marks and icons for the rows; nil shows each record's own name (B7).
    var identify: ((ProcessRecord) -> ProcessIdentity)?
    var didResize: (() -> Void)? {
        get { section.didResize }
        set { section.didResize = newValue }
    }
    var openActivityMonitor: (() -> Void)? {
        get { section.openActivityMonitor }
        set { section.openActivityMonitor = newValue }
    }
    var keyControls: [NSView] { section.keyControls }
    var usesLargeType: Bool {
        get { section.usesLargeType }
        set { section.usesLargeType = newValue; summary.usesLargeType = newValue }
    }
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        [summary, section].forEach(addSubview)
        show(memory: nil, processes: nil, unit: .binary)
    }
    required init?(coder: NSCoder) { nil }
    func show(memory: MemoryDetail?, processes: ProcessDetail?, unit: ByteUnit) {
        self.memory = memory
        records = processes?.memoryRecords ?? []
        reformat(unit: unit)
    }
    func reformat(unit: ByteUnit) {
        pressure.show(memory?.pressureLevel)
        func bytes(_ value: UInt64?) -> String {
            value.map { $0 == 0 ? "0 MB" : Fmt.bytes($0, unit: unit) } ?? "Not available"
        }
        summary.left.stringValue = bytes(memory?.used)
        summary.right.stringValue = bytes(memory?.swap?.used)
        section.showRows(records.map { record in
            let identity = identify?(record)
            return (identity?.name ?? record.rawExecutableName, bytes(record.rssBytes), identity?.icon, identity?.mark)
        })
    }
    func showOpenFailure(_ failed: Bool) { section.showOpenFailure(failed) }
    func height(width: CGFloat, pressureInline: Bool) -> CGFloat {
        (pressureInline ? 0 : 12) + summary.height(width: width) + section.height(width: width)
    }
    func arrange(pressureInline: Bool) {
        let y: CGFloat = pressureInline ? 0 : 12
        let summaryHeight = summary.height(width: bounds.width)
        summary.frame = NSRect(x: 0, y: y, width: bounds.width, height: summaryHeight)
        summary.arrange()
        section.frame = NSRect(x: 0, y: y + summaryHeight, width: bounds.width, height: section.height(width: bounds.width))
        section.arrange()
    }

}

final class OverviewUpperCard: OverviewCardView {
    enum Kind: String { case cpu, memory, network }
    let kind: Kind
    let slot = NSView()
    fileprivate let titleLabel: OverviewLabel
    fileprivate let value: OverviewLabel
    fileprivate let secondary: OverviewLabel
    fileprivate let captionLabel: OverviewLabel
    fileprivate let download: OverviewLabel
    fileprivate let upload: OverviewLabel
    fileprivate let downloadArrow: NSImageView
    fileprivate let uploadArrow: NSImageView
    fileprivate var processes: OverviewCPUProcesses?
    /// CPU only: the Temperature | Fan row under the chart, on Memory's Used | Swap line (Issue #491).
    fileprivate var sensors: OverviewSummaryPair?
    fileprivate var memoryProcesses: OverviewMemoryProcesses?
    /// Network only: Connection, Local IP and Router under the graph (Issue #439).
    fileprivate var connectionNames: [OverviewLabel] = []
    fileprivate var connectionValues: [OverviewLabel] = []
    fileprivate var badge: OverviewConnectionBadge?
    private var connectionSeparators: [CGFloat] = []
    static let connectionRowIDs = ["connection", "localIP", "router"]
    /// The rows start this far under the graph and end this far above the card's bottom. The upper row
    /// is already taller than the three rows need at every window size (at least 191 pt against 167 pt).
    static let connectionTopGap: CGFloat = 6, connectionBottomGap: CGFloat = 8, connectionMinimumPitch: CGFloat = 20

    init(kind: Kind, title: String) {
        self.kind = kind
        let k = kind.rawValue
        titleLabel = OverviewLabel(id: "overview.title.\(k)", font: ovFont(13, .semibold))
        value = OverviewLabel(id: "overview.value.\(k)", font: ovFont(26, .bold))
        secondary = OverviewLabel(id: "overview.secondary.\(k)", font: ovFont(11, .medium), color: .secondaryLabelColor)
        captionLabel = OverviewLabel(id: "overview.caption.\(k)", font: ovFont(10), color: .secondaryLabelColor)
        download = OverviewLabel(id: "overview.download", font: ovFont(13, .medium))
        upload = OverviewLabel(id: "overview.upload", font: ovFont(13, .medium))
        downloadArrow = ovImageView("arrow.down", id: "overview.download.arrow", tint: .systemBlue)
        uploadArrow = ovImageView("arrow.up", id: "overview.upload.arrow", tint: .systemGreen)
        super.init(id: "overview.card.\(k)")
        titleLabel.stringValue = title
        slot.setAccessibilityIdentifier("overview.graph.\(k)")
        slot.setAccessibilityElement(false)
        addSubview(titleLabel)
        addSubview(slot)
        if kind == .network {
            [downloadArrow, uploadArrow, download, upload].forEach(addSubview)
            let badge = OverviewConnectionBadge()
            badge.isHidden = true
            self.badge = badge
            addSubview(badge)
            for (id, name) in zip(Self.connectionRowIDs, ["Connection", "Local IP", "Router"]) {
                let label = OverviewLabel(id: "overview.network.\(id).label", font: ovFont(12), color: .secondaryLabelColor)
                label.stringValue = name
                let value = OverviewLabel(id: "overview.network.\(id)", font: ovFont(12, .medium))
                value.lineBreakMode = .byTruncatingTail
                value.stringValue = OverviewFormat.dash
                connectionNames.append(label); connectionValues.append(value)
                addSubview(label); addSubview(value)
            }
        } else {
            addSubview(value)
            if kind != .memory { addSubview(secondary) }
        }
        addSubview(captionLabel)
        captionLabel.isHidden = true
        if kind == .cpu {
            let sensors = OverviewSummaryPair(left: "Temperature", right: "Fan", ids: ("overview.cpu.temperature", "overview.cpu.fan"),
                                              titleIDs: ("overview.cpu.temperature.label", "overview.cpu.fan.label"))
            self.sensors = sensors
            addSubview(sensors)
            let processes = OverviewCPUProcesses()
            self.processes = processes
            addSubview(processes)
        }
        if kind == .memory {
            let memory = OverviewMemoryProcesses(frame: .zero)
            memoryProcesses = memory
            addSubview(memory)
            addSubview(memory.pressure)
        }
    }
    required init?(coder: NSCoder) { nil }

    func set(primary: String, secondary text: String?, caption: String?) {
        value.stringValue = primary
        if kind != .memory { secondary.stringValue = text ?? "" }
        captionLabel.setOptional(caption)
    }

    /// The CPU card's Temperature | Fan row; a Mac without a fan shows the temperature alone.
    func setSensors(temperature: String, temperatureTone: NSColor, fan: String, fanTone: NSColor, showsFan: Bool) {
        guard let sensors else { return }
        sensors.left.stringValue = temperature; sensors.left.textColor = temperatureTone
        sensors.right.stringValue = fan; sensors.right.textColor = fanTone
        sensors.showsRight = showsFan
    }

    func setNetwork(download dl: String, upload ul: String, caption: String?) {
        download.stringValue = dl
        upload.stringValue = ul
        captionLabel.setOptional(caption)
    }

    /// A connection shows its kind in the blue badge; every other state is plain text with dashes.
    func setConnection(_ connection: OverviewConnection) {
        guard kind == .network, connectionValues.count == 3, let badge else { return }
        let dash = OverviewFormat.dash
        var texts = [dash, dash, dash]
        var symbol: String?
        switch connection {
        case .measuring: texts[0] = "Measuring…"
        case .unavailable(let reason):
            switch reason {
            case .missingSource: break
            case .baselineRequired: texts[0] = "Measuring…"
            case .unsupported: texts[0] = "Not supported"
            default: texts[0] = "Unavailable"
            }
        case .notConnected: texts[0] = "Not connected"
        case .connected(let kind, let name, let ip, let router, _):
            switch kind {
            case .wifi?: texts[0] = "Wi-Fi"; symbol = "wifi"
            case .ethernet?: texts[0] = "Ethernet"; symbol = "cable.connector"
            default: texts[0] = name ?? "Connected"; symbol = "network"
            }
            texts[1] = ip ?? dash
            texts[2] = router ?? dash
        }
        var stale = false
        if case .connected(_, _, _, _, let old) = connection { stale = old }
        for (label, text) in zip(connectionValues, texts) {
            label.stringValue = text
            // An old reading keeps its values in a quieter tone, as the other cards' old values do.
            label.textColor = text == dash ? OverviewPalette.unavailable : stale ? .secondaryLabelColor : .labelColor
        }
        if let symbol {
            badge.show(symbol: symbol)
            if !stale { connectionValues[0].textColor = .systemBlue }
        } else if texts[0] != dash {
            connectionValues[0].textColor = .secondaryLabelColor
        }
        badge.isHidden = symbol == nil
    }

    /// Narrow cards (the smallest windows) use smaller names, a tighter gap and a smaller badge. A value
    /// steps down to 10 pt to show in full; the badge drops its icon before its text is shortened.
    /// Only a long name macOS gives can still be shortened, with an ellipsis.
    private func arrangeConnection(_ w: CGFloat) {
        guard let badge, connectionValues.count == 3 else { return }
        let compact = w - 32 < 150
        let gap: CGFloat = compact ? 6 : 10
        badge.padding = compact ? 5 : 7; badge.iconSize = compact ? 11 : 12; badge.iconGap = compact ? 3 : 4
        let top = slot.frame.maxY + Self.connectionTopGap
        let pitch = max(Self.connectionMinimumPitch, min(26, (bounds.height - Self.connectionBottomGap - top) / 3))
        connectionSeparators = []
        for index in 0..<3 {
            let rowTop = top + pitch * CGFloat(index)
            connectionSeparators.append(rowTop)
            let mid = rowTop + pitch / 2
            let name = connectionNames[index], value = connectionValues[index]
            name.font = ovFont(compact ? 10.5 : 12)
            name.place(x: 16, midY: mid)
            let room = max(0, w - 32 - name.frame.width - gap)
            let badged = index == 0 && !badge.isHidden
            let weight: NSFont.Weight = badged ? .semibold : .medium
            func fitted(_ extra: CGFloat) -> (size: CGFloat, fits: Bool) {
                var size: CGFloat = badged ? 11 : 12
                func fits() -> Bool { OverviewMetrics.width(value.stringValue, ovFont(size, weight)) + extra <= room }
                while size > 10 && !fits() { size -= 0.5 }
                return (size, fits())
            }
            if badged { badge.showsIcon = true }
            var fit = fitted(badged ? badge.chrome : 0)
            if badged && !fit.fits {
                badge.showsIcon = false
                fit = fitted(badge.chrome)
            }
            value.font = ovFont(fit.size, weight)
            let extra = badged ? badge.chrome : 0
            value.place(right: w - 16 - (badged ? badge.padding : 0), midY: mid, maxWidth: max(0, room - extra))
            if badged {
                let x = value.frame.minX - badge.chrome + badge.padding
                badge.frame = NSRect(x: x, y: mid - OverviewConnectionBadge.height / 2,
                                     width: w - 16 - x, height: OverviewConnectionBadge.height)
                badge.needsLayout = true
            }
        }
        needsDisplay = true
    }

    override func drawExtras(_ dark: Bool) {
        guard kind == .network else { return }
        OverviewPalette.separator(dark).setFill()
        for y in connectionSeparators { NSRect(x: 16, y: y, width: max(0, bounds.width - 32), height: 1).fill() }
    }

    override func arrange() {
        let w = bounds.width, win = w - 32
        let memoryGap: CGFloat = win < 150 ? 0 : 4
        titleLabel.place(x: 16, midY: 20)
        slot.frame = NSRect(x: 12, y: 69, width: max(0, w - 24), height: 24)
        if kind == .network { arrangeNetwork(win); arrangeConnection(w) } else { arrangeValue(w, win) }
        // Caption sits inside the graph slot (y69..105), top-left.
        captionLabel.place(x: slot.frame.minX + 4, midY: slot.frame.minY + 3 + OverviewMetrics.height(captionLabel.font) / 2)
        if let processes {
            var top = slot.frame.maxY + 4
            if let sensors {
                let height = sensors.height(width: win)
                sensors.frame = NSRect(x: 16, y: top, width: max(0, win), height: height)
                sensors.arrange()
                top += height
            }
            processes.frame = NSRect(x: 16, y: top, width: max(0, win), height: processes.height(width: win))
            processes.arrange()
        }
        if let memoryProcesses {
            let inline = memoryPressureFits
            let pressure = memoryProcesses.pressure
            pressure.frame = NSRect(x: inline ? w - 16 - pressure.contentWidth : 16,
                                    y: inline ? 43 : slot.frame.maxY + memoryGap,
                                    width: pressure.contentWidth, height: 12)
            pressure.arrange()
            memoryProcesses.frame = NSRect(x: 16, y: slot.frame.maxY + memoryGap, width: max(0, win),
                height: memoryProcesses.height(width: win, pressureInline: inline))
            memoryProcesses.arrange(pressureInline: inline)
        }
    }

    fileprivate var memoryPressureFits: Bool {
        guard let memoryProcesses else { return false }
        return OverviewMetrics.width(value.stringValue, ovFont(26, .bold)) + 8 + memoryProcesses.pressure.contentWidth <= bounds.width - 32
    }

    private func arrangeValue(_ w: CGFloat, _ win: CGFloat) {
        let hasSecondary = kind != .memory
        let big = ovFont(26, .bold), small = ovFont(11, .medium)
        let pw = OverviewMetrics.width(value.stringValue, big)
        let sw = hasSecondary ? OverviewMetrics.width(secondary.stringValue, small) : 0
        if pw + (hasSecondary ? 8 + sw : 0) <= win {
            value.font = big
            value.place(x: 16, midY: 49)
            if hasSecondary {
                secondary.font = small
                secondary.place(right: w - 16, midY: 52)
            }
            return
        }
        var size: CGFloat = 20
        while size > 16 && OverviewMetrics.width(value.stringValue, ovFont(size, .bold)) > win { size -= 1 }
        value.font = ovFont(size, .bold)
        let ph = OverviewMetrics.height(value.font)
        value.frame = NSRect(x: 16, y: 29, width: OverviewMetrics.width(value.stringValue, value.font), height: ph)
        if hasSecondary {
            let ss: CGFloat = sw > win ? 10 : 11
            secondary.font = ovFont(ss, .medium)
            secondary.frame = NSRect(x: 16, y: 54, width: OverviewMetrics.width(secondary.stringValue, secondary.font),
                                     height: OverviewMetrics.height(secondary.font))
        }
    }

    private func arrangeNetwork(_ win: CGFloat) {
        let f13 = ovFont(13, .medium)
        let dw = OverviewMetrics.width(download.stringValue, f13)
        let uw = OverviewMetrics.width(upload.stringValue, f13)
        let a1 = 16 + dw, a2 = 16 + uw
        func row(_ arrow: NSImageView, _ label: OverviewLabel, x: CGFloat, midY: CGFloat, size: CGFloat) {
            arrow.frame = NSRect(x: x, y: midY - 6.5, width: 13, height: 13)
            label.font = ovFont(size, .medium)
            label.place(x: x + 16, midY: midY)
        }
        if a1 + a2 + 8 <= win {
            row(downloadArrow, download, x: 16, midY: 49, size: 13)
            let gap = min(22, win - a1 - a2)
            row(uploadArrow, upload, x: 16 + a1 + gap, midY: 49, size: 13)
        } else {
            func fit(_ text: String) -> CGFloat {
                var size: CGFloat = 13
                while size > 11 && 16 + OverviewMetrics.width(text, ovFont(size, .medium)) > win { size -= 1 }
                return size
            }
            row(downloadArrow, download, x: 16, midY: 38, size: fit(download.stringValue))
            row(uploadArrow, upload, x: 16, midY: 58, size: fit(upload.stringValue))
        }
    }

    func refreshAX(label: String, children: [(label: String, value: String?, help: String?, secondary: Bool)]) {
        let sources: [NSView] = kind == .network ? [download, upload]
            : [value, secondary] + (sensors.map { [$0.left, $0.right] } ?? [])
        let specs = children.enumerated().map { index, child in
            OverviewAXSpec(label: child.label, value: child.value, help: child.help, source: sources[index])
        }
        setAX(label: label, children: specs, controls: slot.subviews)
    }
}

/// The Connection row's blue badge behind the kind's name, with its icon (Issue #439).
final class OverviewConnectionBadge: NSView {
    override var isFlipped: Bool { true }
    private(set) var symbolName: String?
    fileprivate let icon = ovImageView("network", id: "overview.network.connection.icon", tint: .systemBlue)
    static let height: CGFloat = 20
    /// Roomy cards use the larger chrome; narrow ones the smaller, and drop the icon when the text needs its room.
    fileprivate var padding: CGFloat = 7, iconSize: CGFloat = 12, iconGap: CGFloat = 4
    fileprivate var showsIcon: Bool { get { !icon.isHidden } set { icon.isHidden = !newValue } }
    /// The badge's width beyond its text.
    fileprivate var chrome: CGFloat { padding * 2 + (showsIcon ? iconSize + iconGap : 0) }

    init() {
        super.init(frame: .zero)
        setAccessibilityIdentifier("overview.network.connection.badge")
        setAccessibilityElement(false)
        addSubview(icon)
    }
    required init?(coder: NSCoder) { nil }

    func show(symbol: String) {
        guard symbol != symbolName else { return }
        symbolName = symbol
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: padding, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemBlue.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

// MARK: - Battery card

final class OverviewBatteryCard: OverviewCardView {
    fileprivate let titleLabel: OverviewLabel
    fileprivate let glyph = OverviewBatteryGlyph(id: "overview.battery.glyph")
    fileprivate let percent = OverviewLabel(id: "overview.battery.percent", font: ovFont(30, .semibold))
    fileprivate let bar = OverviewBarView(id: "overview.battery.bar")
    fileprivate let rowIDs = ["health", "cycles", "temperature"]
    fileprivate var rowLabels: [OverviewLabel] = []
    fileprivate var rowValues: [OverviewLabel] = []
    let viewButton = ovFutureButton("viewBattery", title: "View Battery",
                                    help: "Unavailable until battery is available")
    private var separators: [CGFloat] = []
    fileprivate let capacityExplanation = NSTextField(wrappingLabelWithString:
        "Read from macOS once a day. Not Apple's official health figure.")

    init() {
        titleLabel = OverviewLabel(id: "overview.title.battery", font: ovFont(13, .semibold))
        super.init(id: "overview.card.battery")
        titleLabel.stringValue = "Battery"
        [titleLabel, percent].forEach(addSubview)
        addSubview(glyph)
        addSubview(bar)
        let names = [OverviewView.capacityName(nil), "Cycles", "Temperature"]
        for (index, id) in rowIDs.enumerated() {
            let label = OverviewLabel(id: "overview.battery.\(id).label", font: ovFont(13), color: .secondaryLabelColor)
            label.stringValue = names[index]
            let valueLabel = OverviewLabel(id: "overview.battery.\(id)", font: ovFont(13, .medium))
            valueLabel.lineBreakMode = .byTruncatingTail
            rowLabels.append(label); rowValues.append(valueLabel)
            addSubview(label); addSubview(valueLabel)
        }
        capacityExplanation.font = ovFont(10)
        capacityExplanation.textColor = .secondaryLabelColor
        capacityExplanation.setAccessibilityIdentifier("overview.battery.capacityExplanation")
        capacityExplanation.isHidden = true
        addSubview(capacityExplanation)
        addSubview(viewButton)
    }
    required init?(coder: NSCoder) { nil }

    override func arrange() {
        let w = bounds.width, h = bounds.height
        titleLabel.place(x: 17, midY: 23)
        glyph.frame = NSRect(x: 17, y: 53, width: 108, height: 50)
        percent.place(x: 151, midY: 63)
        bar.frame = NSRect(x: 151, y: 89, width: max(0, w - 168), height: 12)
        let explanationWidth = max(0, w - 31)
        let explanationHeight = capacityExplanation.cell?.cellSize(forBounds:
            NSRect(x: 0, y: 0, width: explanationWidth, height: .greatestFiniteMagnitude)).height ?? 28
        // The estimate's explanation (and its 6 pt gap) takes room only when it is shown.
        let explanationRoom = capacityExplanation.isHidden ? 0 : explanationHeight + 6
        viewButton.frame = NSRect(x: 21, y: h - 37, width: 118, height: 24)
        // Reserve the explanation and button before distributing row spacing.
        // At the minimum window size, use the spare gap below the bar instead
        // of squeezing the row pitch below the text height when CPU expands.
        let minimumPitch = (rowLabels + rowValues).map { OverviewMetrics.height($0.font) }.max()! + 4
        // The minimum pitch leaves 2 pt below the last label. Reserve another
        // 10 pt so the footer keeps its 12 pt clearance even in a short card.
        let rowsBottom = viewButton.frame.minY - 10
        let rowsTop = min(121, rowsBottom - minimumPitch * 3 - explanationRoom)
        let pitch = min(31, (rowsBottom - rowsTop - explanationRoom) / 3)
        if rowsTop < glyph.frame.maxY + 4 {
            // At short heights, put charge, glyph and bar on one horizontal
            // strip above the detail rows. Text retains its normal font sizes.
            glyph.frame = NSRect(x: 17, y: 36, width: 108 * 32 / 50, height: 32)
            percent.place(x: 104, midY: 52)
            let barX = percent.frame.maxX + 12
            bar.frame = NSRect(x: barX, y: 46, width: max(0, w - 17 - barX), height: 12)
        }
        // The glyph draws in its original coordinates at either display size.
        glyph.bounds = NSRect(x: 0, y: 0, width: 108, height: 50)
        separators = []
        for index in rowIDs.indices {
            let top = rowsTop + pitch * CGFloat(index) + (index == 0 ? 0 : explanationRoom)
            separators.append(top)
            let mid = top + pitch / 2
            rowLabels[index].place(x: 17, midY: mid)
            // A long value (the verbatim capacity text) truncates before it reaches the row's name.
            rowValues[index].place(right: w - 17, midY: mid, maxWidth: w - 34 - rowLabels[index].frame.width - 10)
        }
        capacityExplanation.frame = NSRect(x: 17, y: rowLabels[0].frame.maxY + 3,
                                           width: explanationWidth, height: explanationHeight)
        needsDisplay = true
    }

    override func drawExtras(_ dark: Bool) {
        OverviewPalette.separator(dark).setFill()
        for y in separators { NSRect(x: 17, y: y, width: max(0, bounds.width - 34), height: 1).fill() }
    }

    func refreshAX(label: String, children: [(String, String, String?)]) {
        let sources: [NSView] = [percent] + rowValues
        setAX(label: label, children: children.enumerated().map { index, child in
            OverviewAXSpec(label: child.0, value: child.1, help: child.2, source: sources[index])
        }, controls: [viewButton])
    }
}

// MARK: - Disk card

final class OverviewDiskCard: OverviewCardView {
    fileprivate let titleLabel: OverviewLabel
    let healthStatus = DiskHealthStatusView(id: "overview.disk.health")
    fileprivate let icon = ovImageView("internaldrive.fill", id: "overview.disk.icon", tint: .secondaryLabelColor)
    fileprivate let summary = OverviewLabel(id: "overview.disk.summary", font: ovFont(13, .semibold))
    fileprivate let available = OverviewLabel(id: "overview.disk.available", font: ovFont(13), color: .secondaryLabelColor)
    fileprivate let bar = OverviewBarView(id: "overview.disk.bar")
    fileprivate let captionLabel = OverviewLabel(id: "overview.disk.caption", font: ovFont(11), color: .secondaryLabelColor)
    /// Under the legend: the scan the breakdown comes from, or how to get one.
    fileprivate let noteLabel = OverviewLabel(id: "overview.disk.note", font: ovFont(11), color: .secondaryLabelColor)
    fileprivate var dots: [OverviewDotView] = []
    fileprivate var names: [OverviewLabel] = []
    fileprivate var values: [OverviewLabel] = []
    let analyzeButton = ovFutureButton("analyzeDisk", title: "Analyze Disk",
                                       help: "Unavailable until disk analysis is available")
    /// Five categories, Other and Available (B8).
    static let slotCount = 7

    init() {
        titleLabel = OverviewLabel(id: "overview.title.disk", font: ovFont(13, .semibold))
        super.init(id: "overview.card.disk")
        titleLabel.stringValue = "Disk"
        healthStatus.isHidden = true
        addSubview(healthStatus)
        [titleLabel, summary, available, captionLabel, noteLabel].forEach(addSubview)
        noteLabel.isHidden = true
        addSubview(icon)
        addSubview(bar)
        for index in 0..<Self.slotCount {
            let dot = OverviewDotView(id: "overview.disk.legend.\(index).dot")
            let name = OverviewLabel(id: "overview.disk.legend.\(index).name", font: ovFont(13))
            // Cut short on screen if a window is ever too narrow for a category name.
            name.lineBreakMode = .byTruncatingTail
            let value = OverviewLabel(id: "overview.disk.legend.\(index).value", font: ovFont(13), color: .secondaryLabelColor)
            dot.isHidden = true; name.isHidden = true; value.isHidden = true
            dots.append(dot); names.append(name); values.append(value)
            addSubview(dot); addSubview(name); addSubview(value)
        }
        addSubview(analyzeButton)
    }
    required init?(coder: NSCoder) { nil }

    fileprivate typealias LegendRow = (name: String, value: String, color: NSColor, help: String?)
    fileprivate typealias Legend = (rows: [LegendRow], segments: [(fraction: CGFloat, color: NSColor)], note: String?)
    /// B8 (owner, 2026-10-26): the legend, bar and note naming the largest `limit`
    /// categories; nil while the card shows no categories.
    fileprivate var legendFor: ((Int) -> Legend)? { didSet { fittedLimit = nil } }
    private var fittedLimit: Int?

    /// As many of the largest categories as fit below the summary and its bar, at
    /// least one; the rest is in Other. The disk popover always names all of them.
    fileprivate func fitLegend() {
        guard let legendFor, bounds.height > 0 else { return }
        var limit = DiskCategories.shownCount
        var legend = legendFor(limit)
        let noteHeight = legend.note == nil ? 0 : OverviewMetrics.height(noteLabel.font) + 3
        let legendBottom = bounds.height - 37 - 2 - noteHeight
        let pitch = (names + values).map { OverviewMetrics.height($0.font) }.max()! + 1
        // 72: below the compact summary (to 60) and its bar (arrange()).
        let room = Int(((legendBottom - 72) / pitch).rounded(.down))
        while limit > 1, legend.rows.count > room {
            limit -= 1
            legend = legendFor(limit)
        }
        guard limit != fittedLimit else { return }
        fittedLimit = limit
        noteLabel.setOptional(legend.note)
        setLegend(legend.rows)
        bar.segments = legend.segments
    }

    fileprivate func setLegend(_ rows: [LegendRow]) {
        for index in 0..<Self.slotCount {
            let visible = index < rows.count
            dots[index].isHidden = !visible; names[index].isHidden = !visible; values[index].isHidden = !visible
            names[index].stringValue = visible ? rows[index].name : ""
            values[index].stringValue = visible ? rows[index].value : ""
            names[index].toolTip = visible ? rows[index].help : nil
            values[index].toolTip = visible ? rows[index].help : nil
            if visible { dots[index].color = rows[index].color }
        }
    }

    override func arrange() {
        fitLegend()
        let w = bounds.width, h = bounds.height
        titleLabel.place(x: 17, midY: 23)
        if !healthStatus.isHidden {
            let size = healthStatus.fit(maxWidth: w - 17 - titleLabel.frame.maxX - 8)
            healthStatus.frame = NSRect(x: w - 17 - size.width, y: 23 - size.height / 2, width: size.width, height: size.height)
            healthStatus.arrange()
        }
        icon.frame = NSRect(x: 17, y: 43, width: 34, height: 34)
        summary.place(x: 68, midY: 52)
        available.place(right: w - 17, midY: 52)
        bar.frame = NSRect(x: 17, y: 86, width: max(0, w - 37), height: 13)
        analyzeButton.frame = NSRect(x: w - 14 - 102, y: h - 37, width: 102, height: 24)
        let count = max(1, names.filter { !$0.isHidden }.count)
        let base = min(24, max(19, 19 + (h - 242) / 4))
        // The scan note gets its own strip above the footer, including when all
        // five legend rows are present. Reclaim the gap below the bar as needed
        // while keeping at least one point between the measured row texts.
        let noteHeight = noteLabel.isHidden ? 0 : OverviewMetrics.height(noteLabel.font)
        let legendBottom = analyzeButton.frame.minY - 2 - (noteLabel.isHidden ? 0 : noteHeight + 3)
        let minimumPitch = (names + values).map { OverviewMetrics.height($0.font) }.max()! + 1
        let legendTop = min(116, legendBottom - minimumPitch * CGFloat(count))
        let pitch = min(base, (legendBottom - legendTop) / CGFloat(count))
        if legendTop < bar.frame.maxY + 4 {
            // Keep the capacity summary and bar above a full five-row legend.
            icon.frame = NSRect(x: 17, y: 36, width: 24, height: 24)
            summary.place(x: 68, midY: 48)
            available.place(right: w - 17, midY: 48)
            bar.frame = NSRect(x: 17, y: legendTop - 12, width: max(0, w - 37), height: 8)
        }
        for index in 0..<Self.slotCount {
            let mid = legendTop + pitch * CGFloat(index) + pitch / 2
            dots[index].frame = NSRect(x: 17, y: mid - 6, width: 12, height: 12)
            values[index].place(right: w - 17, midY: mid)
            names[index].place(x: 40, midY: mid, maxWidth: values[index].frame.minX - 12 - 40)
        }
        noteLabel.place(x: 17, midY: legendTop + pitch * CGFloat(count) + 3 + noteHeight / 2)
        captionLabel.place(x: 17, midY: h - 25)
    }

    func refreshAX(label: String, children: [(String, String, String?)], rowHelp: String? = nil) {
        let sources: [NSView] = [summary, available]
        var specs = children.enumerated().map { index, child in
            OverviewAXSpec(label: child.0, value: child.1, help: child.2, source: sources[min(index, 1)])
        }
        // Required breakdown: one child per visible legend row, carrying the disk sample's state and time.
        for index in 0..<Self.slotCount where !names[index].isHidden {
            specs.append(OverviewAXSpec(label: names[index].stringValue, value: values[index].stringValue,
                                        help: rowHelp, source: names[index]))
        }
        if !noteLabel.isHidden { specs.append(OverviewAXSpec(label: noteLabel.stringValue, value: "", help: nil, source: noteLabel)) }
        setAX(label: label, children: specs, controls: [analyzeButton])
    }
}

// MARK: - Specs line

/// The header's specs line and its hover details; parts that aren't known are left out, never guessed.
struct OverviewSpecsText: Equatable {
    /// nil when nothing is known: the header keeps its original subtitle.
    var line: String?
    var details: String?
    /// Model, chip with its cores, memory, disk and macOS.
    var chips: [String]
    /// The model is known, so the first chip is the model chip.
    var hasModel: Bool

    /// Memory and disk sizes are counted with `units`.
    init(_ specs: DeviceSpecs, units sizes: ByteUnits = ByteUnits()) {
        let cores = specs.cpuCores.reduce(0) { $0 + $1.count }
        let cpu = cores > 0 ? "\(cores)-core CPU" : nil
        let gpu = specs.gpuCores.map { "\($0)-core GPU" }
        let units = [cpu, gpu].compactMap { $0 }
        // Spoken and shown from the same known parts: cores count even without a chip name.
        let chip = specs.chip.map { $0 + (units.isEmpty ? "" : " (\(units.joined(separator: ", ")))") }
            ?? (units.isEmpty ? nil : units.joined(separator: ", "))
        let memory = specs.memoryBytes.map { Fmt.bytes($0, unit: sizes.memory) }
        let disk = specs.diskBytes.map { Fmt.bytes($0, unit: sizes.storage) }
        let parts = [specs.modelName ?? specs.modelIdentifier, chip, memory, disk, specs.systemVersion.map { "macOS \($0)" }]
        let present = parts.compactMap { $0 }
        line = present.isEmpty ? nil : present.joined(separator: " · ")
        let chipGroup = [specs.chip, cpu, gpu].compactMap { $0 }
        hasModel = specs.modelName != nil || specs.modelIdentifier != nil
        chips = [specs.modelName ?? specs.modelIdentifier, chipGroup.isEmpty ? nil : chipGroup.joined(separator: " · "),
                 memory, disk, specs.systemVersion.map { "macOS \($0)" }].compactMap { $0 }

        let named = specs.cpuCores.filter { !$0.name.isEmpty }
        let kinds = named.count > 1 && named.count == specs.cpuCores.count
            ? " (" + named.map { "\($0.count) \($0.name)" }.joined(separator: " and ") + " cores)" : ""
        let chipDetail = [specs.chip, cpu.map { $0 + kinds }, gpu].compactMap { $0 }
        let rows: [(String, String?)] = [
            ("Model", specs.modelName), ("Model identifier", specs.modelIdentifier),
            ("Chip", chipDetail.isEmpty ? nil : chipDetail.joined(separator: ", ")),
            ("Memory", memory), ("Startup disk", disk),
            ("macOS", specs.systemVersion.map { $0 + (specs.systemBuild.map { " (\($0))" } ?? "") }),
            ("Display", specs.display), ("Battery design capacity", specs.batteryDesignCapacity.map { Self.grouped($0) + " mAh" })]
        let shown = rows.compactMap { row in row.1.map { "\(row.0): \($0)" } }
        details = shown.isEmpty ? nil : shown.joined(separator: "\n")
    }

    private static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

/// One specs chip under the title; the model chip is tinted blue, the rest neutral.
final class OverviewSpecsChip: NSView {
    let label: OverviewLabel
    let highlighted: Bool
    override var isFlipped: Bool { true }

    init(_ text: String, index: Int, highlighted: Bool) {
        self.highlighted = highlighted
        label = OverviewLabel(id: "overview.specs.chip.\(index)", font: ovFont(12, highlighted ? .semibold : .regular),
                              color: highlighted ? .systemBlue : .labelColor)
        label.stringValue = text
        super.init(frame: .zero)
        setAccessibilityElement(false)
        addSubview(label)
    }
    required init?(coder: NSCoder) { nil }

    var fittingWidth: CGFloat { OverviewMetrics.width(label.stringValue, label.font) + 16 }
    static var height: CGFloat { OverviewMetrics.height(ovFont(12)) + 6 }

    override func layout() {
        super.layout()
        let h = OverviewMetrics.height(label.font)
        label.frame = NSRect(x: 8, y: (bounds.height - h) / 2, width: max(0, bounds.width - 16), height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = OverviewPalette.isDark(self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if highlighted {
            NSColor.systemBlue.withAlphaComponent(dark ? 0.28 : 0.14).setFill()
            path.fill()
        } else {
            OverviewPalette.card(dark).setFill()
            path.fill()
            OverviewPalette.border(dark).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }
}

/// The specs chips under the title, read by VoiceOver as one "This Mac" line.
final class OverviewSpecsRow: NSView {
    private(set) var chips: [OverviewSpecsChip] = []
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        setAccessibilityIdentifier("overview.header.specs")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("This Mac")
    }
    required init?(coder: NSCoder) { nil }

    func show(_ text: OverviewSpecsText) {
        chips.forEach { $0.removeFromSuperview() }
        chips = text.chips.enumerated().map { OverviewSpecsChip($0.element, index: $0.offset, highlighted: text.hasModel && $0.offset == 0) }
        chips.forEach(addSubview)
        toolTip = text.details
        setAccessibilityValue(text.line)
        setAccessibilityHelp(text.details)
        arrange()
    }

    /// Left to right; a chip that doesn't fit is left out whole, with every chip after it. The model chip always shows.
    func arrange() {
        var x: CGFloat = 0
        for (index, chip) in chips.enumerated() {
            let width = chip.fittingWidth
            let fits = x + width <= bounds.width
            let kept = chip.highlighted
            chip.isHidden = !fits && !kept || index > 0 && chips[index - 1].isHidden
            guard !chip.isHidden else { continue }
            chip.frame = NSRect(x: x, y: 0, width: fits ? width : max(0, bounds.width - x), height: bounds.height)
            chip.needsLayout = true
            x += width + 6
        }
    }
}

// MARK: - Overview

final class OverviewView: NSView, TabLoopPage {
    private var duration: NSSegmentedControl?
    private var lastControl: NSView?
    private var keyControls: [NSView] = []
    var firstControl: NSView? { duration }
    /// Where Tab goes after the last button; the window shell sets it to its sidebar.
    weak var exitKeyView: NSView? { didSet { lastControl?.nextKeyView = exitKeyView ?? duration } }
    private var selectDuration: ((HistoryWindow) -> Void)?
    private var navigate: ((WindowPage) -> Void)?

    func connect(graphs: [SparklineView], navigate: @escaping (WindowPage) -> Void, select: @escaping (HistoryWindow) -> Void) {
        self.navigate = navigate; selectDuration = select
        for (i, graph) in graphs.enumerated() {
            let slot = graphSlot(for: [Card.cpu, .memory, .network, .network][i])
            slot.addSubview(graph)
        }
        let control = NSSegmentedControl(labels: ["1m", "5m"], trackingMode: .selectOne, target: self, action: #selector(durationChanged(_:)))
        control.selectedSegment = 0
        control.setAccessibilityIdentifier("overview.duration")
        control.setAccessibilityLabel("Graph duration")
        control.setAccessibilityHelp("Choose one minute or five minutes of history")
        duration = control; addSubview(control)
        let buttons = [batteryCard.viewButton, diskCard.analyzeButton]
        for (i, button) in buttons.enumerated() {
            button.isEnabled = true; button.target = self; button.action = #selector(navigateButton(_:)); button.tag = i
            // Once connected, the button says where it goes instead of "Unavailable".
            let help = "Opens the " + ["Battery", "Disk"][i] + " page"
            button.toolTip = help
            button.setAccessibilityHelp(help)
        }
        updateKeyViewLoop()
        arrange()
    }
    private func updateKeyViewLoop() {
        guard let duration else { return }
        keyControls.forEach { $0.nextKeyView = nil }
        keyControls = [duration, batteryCard.viewButton, diskCard.analyzeButton]
            + (cpuCard.processes?.keyControls ?? []) + (memoryCard.memoryProcesses?.keyControls ?? [])
        for (control, next) in zip(keyControls, keyControls.dropFirst()) { control.nextKeyView = next }
        lastControl = keyControls.last
        lastControl?.nextKeyView = exitKeyView ?? duration
    }
    func setWindow(_ window: HistoryWindow) { duration?.selectedSegment = window == .oneMinute ? 0 : 1 }
    @objc private func durationChanged(_ sender: NSSegmentedControl) { selectDuration?(sender.selectedSegment == 0 ? .oneMinute : .fiveMinutes) }
    @objc private func navigateButton(_ sender: NSButton) { navigate?([WindowPage.battery, .disk][sender.tag]) }
    enum Card { case cpu, memory, network }
    static let referenceSize = NSSize(width: 856, height: 640)
    static let subtitle = "Your Mac at a glance"

    private var format: OverviewFormat
    private let titleLabel = OverviewLabel(id: "overview.header.title", font: ovFont(28, .bold), accessible: true)
    private let subtitleLabel = OverviewLabel(id: "overview.header.subtitle", font: ovFont(15), color: .secondaryLabelColor, accessible: true)
    private let specsRow = OverviewSpecsRow()
    private let statusLabel = OverviewLabel(id: "overview.header.status", font: ovFont(13, .medium), color: .secondaryLabelColor, accessible: true)
    private let statusDot = OverviewDotView(id: "overview.header.statusdot")
    private let refreshLabel = OverviewLabel(id: "overview.header.refresh.status", font: ovFont(11, .medium),
                                             color: .secondaryLabelColor, alignment: .right, accessible: true)
    private let refreshSpinner: NSProgressIndicator = {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isIndeterminate = true
        indicator.isDisplayedWhenStopped = false
        indicator.isHidden = true
        indicator.setAccessibilityIdentifier("overview.header.refresh")
        indicator.setAccessibilityElement(false)
        return indicator
    }()
    /// True only between an actual startAnimation and its matching stopAnimation.
    private var refreshAnimating = false
    /// Passive inspection count of page layout passes (Issue #388 tests).
    private(set) var arrangeCount = 0
    private let cpuCard = OverviewUpperCard(kind: .cpu, title: "CPU")
    private let memoryCard = OverviewUpperCard(kind: .memory, title: "Memory")
    private let networkCard = OverviewUpperCard(kind: .network, title: "Network")
    private let batteryCard = OverviewBatteryCard()
    private let diskCard = OverviewDiskCard()

    override var isFlipped: Bool { true }

    /// Deterministic default (GMT); the app passes the user's zone explicitly.
    init(display: OverviewDisplay = .unavailable,
         format: OverviewFormat = OverviewFormat(timeZone: TimeZone(secondsFromGMT: 0) ?? .current)) {
        self.format = format
        super.init(frame: .zero)
        setAccessibilityIdentifier("overview.root")
        titleLabel.stringValue = "Overview"
        subtitleLabel.stringValue = Self.subtitle
        specsRow.isHidden = true
        [titleLabel, subtitleLabel, specsRow, statusLabel, statusDot, refreshLabel, refreshSpinner].forEach(addSubview)
        [cpuCard, memoryCard, networkCard, batteryCard, diskCard].forEach(addSubview)
        cpuCard.processes?.didResize = { [weak self] in self?.arrangeOrDefer() }
        memoryCard.memoryProcesses?.didResize = { [weak self] in self?.arrangeOrDefer() }
        apply(display, temperatureUnit: format.temperatureUnit, networkUnit: format.networkUnit)
    }
    required init?(coder: NSCoder) { nil }

    /// Every time shown (labels, help, accessibility) uses the injected zone, never the system one.
    convenience init(display: OverviewDisplay = .unavailable, timeZone: TimeZone) {
        self.init(display: display, format: OverviewFormat(timeZone: timeZone))
    }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        arrange()
    }

    // Leaving the hierarchy or the window ends any refresh animation; it never resumes without a new refreshing state.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview == nil { haltRefreshIndicator() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { haltRefreshIndicator() }
    }

    private func haltRefreshIndicator() {
        if refreshAnimating { refreshSpinner.stopAnimation(nil); refreshAnimating = false }
        refreshSpinner.isHidden = true
        refreshLabel.setOptional(nil)
        refreshLabel.setAccessibilityLabel(nil)
        needsLayout = true
    }

    private func applyRefresh(_ state: ReturnRefreshState) {
        let text: String?
        switch state {
        case .refreshing: text = "Refreshing readings"
        case .failed: text = "Refresh failed"
        case .deferred: text = "Update scheduled"
        case .idle, .complete: text = nil
        }
        refreshLabel.setOptional(text)
        refreshLabel.setAccessibilityLabel(text)
        if state == .refreshing {
            refreshSpinner.isHidden = false
            if !refreshAnimating { refreshSpinner.startAnimation(nil); refreshAnimating = true }
        } else {
            if refreshAnimating { refreshSpinner.stopAnimation(nil); refreshAnimating = false }
            refreshSpinner.isHidden = true
        }
    }

    func graphSlot(for card: Card) -> NSView {
        switch card {
        case .cpu: return cpuCard.slot
        case .memory: return memoryCard.slot
        case .network: return networkCard.slot
        }
    }

    func setDiskHealth(_ snapshot: DiskHealthSnapshot?, now: Double) {
        diskCard.healthStatus.isHidden = false
        diskCard.healthStatus.show(snapshot, now: now)
        arrangeOrDefer()
    }

    /// Names, marks and icons for both process cards; nil shows each record's own name (B7).
    var identify: ((ProcessRecord) -> ProcessIdentity)? {
        get { cpuCard.processes?.identify }
        set { cpuCard.processes?.identify = newValue; memoryCard.memoryProcesses?.identify = newValue }
    }

    /// Only the controller's existing freshness/generation gates authorize rows.
    func setCPUProcesses(_ processes: ProcessDetail?) {
        cpuCard.processes?.show(processes)
        arrangeOrDefer()
    }

    /// Presents independently verified memory summaries and process rankings.
    func setMemoryDetails(_ memory: MemoryDetail?, processes: ProcessDetail?) {
        memoryCard.memoryProcesses?.show(memory: memory, processes: processes, unit: format.byteUnits.memory)
        arrangeOrDefer()
    }
    var openActivityMonitor: (() -> Void)? {
        get { memoryCard.memoryProcesses?.openActivityMonitor }
        set { memoryCard.memoryProcesses?.openActivityMonitor = newValue }
    }
    func showActivityMonitorFailure(_ failed: Bool) { memoryCard.memoryProcesses?.showOpenFailure(failed) }

    // MARK: Layout

    private var batchDepth = 0
    private var arrangePending = false
    /// Runs `body` with one layout pass at its end: inside it, `apply`, `setCPUProcesses`,
    /// `setMemoryDetails` and the other content setters only mark the page for layout (Issue #388).
    /// Outside a batch they lay out immediately, as before.
    func performBatch(_ body: () -> Void) {
        batchDepth += 1
        body()
        batchDepth -= 1
        if batchDepth == 0, arrangePending {
            arrangePending = false
            arrange()
        }
    }
    private func arrangeOrDefer() {
        if batchDepth > 0 { arrangePending = true } else { arrange() }
    }

    private func arrange() {
        arrangeCount += 1
        updateKeyViewLoop()
        let w = bounds.width, h = bounds.height
        guard w > 0, h > 0 else { refreshAccessibility(); return }
        titleLabel.place(x: 24, midY: 54)
        subtitleLabel.place(x: 24, midY: 82)
        // The specs chips stop before the 1m/5m control.
        specsRow.frame = NSRect(x: 24, y: 84 - OverviewSpecsChip.height / 2, width: max(0, w - 141 - 12 - 24), height: OverviewSpecsChip.height)
        specsRow.arrange()
        statusLabel.place(right: w - 21, midY: 55)
        statusDot.frame = NSRect(x: statusLabel.frame.minX - 6 - 10, y: 50, width: 10, height: 10)
        // Refresh indicator and its generic status sit left of the live-status dot, inside the header band.
        refreshSpinner.frame = NSRect(x: statusDot.frame.minX - 12 - 14, y: 48, width: 14, height: 14)
        refreshLabel.place(right: refreshSpinner.frame.minX - 6, midY: 55)

        // Issue #491: CPU, Memory and Network share the row until the freed slot is decided.
        let upperW = max(0, (w - 65) / 3)
        let contentWidth = max(0, upperW - 32)
        // Both cards share the same content inset and process rhythm. Measure
        // pressure placement using this layout's width before assigning frames.
        let primaryWidth = OverviewMetrics.width(memoryCard.value.stringValue, ovFont(26, .bold))
        let pressureInline = primaryWidth + 8 + (memoryCard.memoryProcesses?.pressure.contentWidth ?? 0) <= contentWidth
        let memoryTop: CGFloat = contentWidth < 150 ? 93 : 97
        func selectProcessType(large: Bool) {
            cpuCard.processes?.usesLargeType = large
            cpuCard.sensors?.usesLargeType = large
            memoryCard.memoryProcesses?.usesLargeType = large
        }
        func upperHeight() -> CGFloat {
            let cpuHeight = 97 + (cpuCard.sensors?.height(width: contentWidth) ?? 0)
                + (cpuCard.processes?.height(width: contentWidth) ?? 0) + 12
            let memoryHeight = memoryTop + (memoryCard.memoryProcesses?.height(width: contentWidth, pressureInline: pressureInline) ?? 0) + 12
            return max(cpuHeight, memoryHeight)
        }
        // Reserve the header (109), inter-row gap (15), bottom margin (15),
        // and 212 points for the unchanged Battery/Disk contents. At height
        // 620 this gives a 269-point budget, below the 280-point ceiling.
        let upperBudget = max(0, h - 109 - 15 - 15 - 212)
        selectProcessType(large: contentWidth >= 220)
        var upperH = upperHeight()
        if contentWidth >= 220 && upperH > upperBudget {
            selectProcessType(large: false)
            upperH = upperHeight()
        }
        for (index, card) in [cpuCard, memoryCard, networkCard].enumerated() {
            card.frame = NSRect(x: 24 + CGFloat(index) * (upperW + 10), y: 109, width: upperW, height: upperH)
            card.arrange()
        }
        let batteryW = max(0, (w - 60) / 2.054)
        let diskW = max(0, w - 60 - batteryW)
        // Battery and Disk run to the page's bottom margin.
        let wideY = 109 + upperH + 15
        let wideH = max(0, h - wideY - 15)
        batteryCard.frame = NSRect(x: 24, y: wideY, width: batteryW, height: wideH)
        diskCard.frame = NSRect(x: 24 + batteryW + 15, y: wideY, width: diskW, height: wideH)
        batteryCard.arrange()
        diskCard.arrange()
        duration?.frame = NSRect(x: w - 141, y: 76, width: 120, height: 24)
        for card in [cpuCard, memoryCard, networkCard] {
            let graphs = card.slot.subviews
            for (i, graph) in graphs.enumerated() {
                // Keep state captions in their existing strip above graph pixels.
                let graphHeight = max(0, card.slot.bounds.height - (card.captionLabel.isHidden ? 0 : 14))
                let height = graphHeight / CGFloat(max(1, graphs.count))
                graph.frame = NSRect(x: 0, y: CGFloat(i) * height, width: card.slot.bounds.width, height: height)
            }
        }
        refreshAccessibility()
    }

    // MARK: Content

    private var current = OverviewDisplay.unavailable
    /// The specs last shown, written again when the memory or storage choice changes.
    private var shownSpecs: DeviceSpecs?

    /// Presents `display` (raw Celsius) with temperatures in `temperatureUnit`, keeping the injected time zone.
    /// `temperatureUnit` keeps its established default: omitting it resets to Celsius.
    /// `networkUnit` nil retains the formatter's current network unit; an explicit value (including `.bytes`) replaces it.
    /// Writes this Mac's specs under the title; with nothing known the original subtitle stays.
    func applySpecs(_ specs: DeviceSpecs) {
        shownSpecs = specs
        let text = OverviewSpecsText(specs, units: format.byteUnits)
        specsRow.show(text)
        specsRow.isHidden = text.chips.isEmpty
        subtitleLabel.isHidden = !specsRow.isHidden
        arrangeOrDefer()
    }

    /// `byteUnits` nil keeps the current memory and storage choice; a new choice also rewrites the specs.
    func apply(_ display: OverviewDisplay, temperatureUnit: TemperatureUnit = .celsius, networkUnit: NetworkUnit? = nil,
               byteUnits: ByteUnits? = nil) {
        current = display
        format = format.with(temperatureUnit: temperatureUnit)
        if let networkUnit { format = format.with(networkUnit: networkUnit) }
        if let byteUnits, byteUnits != format.byteUnits {
            format = format.with(byteUnits: byteUnits)
            if let shownSpecs { applySpecs(shownSpecs) }
            memoryCard.memoryProcesses?.reformat(unit: byteUnits.memory)
        }
        let f = format

        let statusText: String
        let dot: NSColor
        switch display.liveStatus {
        case .live: statusText = "Live"; dot = OverviewPalette.green
        case .measuring: statusText = "Measuring"; dot = OverviewPalette.amber
        case .stale: statusText = "Stale"; dot = OverviewPalette.amber
        case .notLive: statusText = "Not live"; dot = OverviewPalette.gray
        }
        statusLabel.stringValue = statusText
        statusLabel.setAccessibilityLabel("Status: \(statusText)")
        statusDot.color = dot
        applyRefresh(display.returnRefresh)

        cpuCard.set(primary: f.text(display.cpu, unit: .percent), secondary: "GPU " + f.text(display.gpu, unit: .percent),
                    caption: f.caption(display.cpu, unit: .percent))
        memoryCard.set(primary: f.text(display.memory, unit: .percent), secondary: nil,
                       caption: f.caption(display.memory, unit: .percent))
        let fan = f.rpm(display.fanRPM)
        cpuCard.setSensors(temperature: f.text(display.temperature, unit: .celsius),
                           temperatureTone: f.tone(display.temperature, unit: .celsius),
                           fan: fan.map { "\($0) rpm" } ?? OverviewFormat.dash,
                           fanTone: fan != nil ? f.tone(display.fanRPM, unit: .count) : OverviewPalette.unavailable,
                           showsFan: !display.fanless)
        networkCard.setNetwork(download: f.text(display.download, unit: .bytesPerSecond),
                               upload: f.text(display.upload, unit: .bytesPerSecond),
                               caption: f.networkCaption(display.download, display.upload))
        networkCard.setConnection(display.connection)
        // Semantic colors only; geometry is unaffected.
        cpuCard.value.textColor = f.tone(display.cpu, unit: .percent)
        memoryCard.value.textColor = f.tone(display.memory, unit: .percent)
        networkCard.download.textColor = f.tone(display.download, unit: .bytesPerSecond)
        networkCard.upload.textColor = f.tone(display.upload, unit: .bytesPerSecond)
        // GPU is already secondary text: stale keeps secondary, unavailable/measuring/invalid is tertiary.
        let gpuValid = f.validValue(display.gpu, unit: .percent) != nil
        cpuCard.secondary.textColor = gpuValid ? .secondaryLabelColor : OverviewPalette.unavailable

        applyBattery(display)
        applyDisk(display.disk)
        arrangeOrDefer()
        needsDisplay = true
    }

    static func capacityName(_ source: CapacitySource?) -> String {
        source == .estimate ? "Raw capacity estimate" : "Maximum Capacity"
    }

    private func applyBattery(_ d: OverviewDisplay) {
        let f = format
        batteryCard.percent.stringValue = f.text(d.batteryCharge, unit: .percent)
        batteryCard.percent.textColor = f.tone(d.batteryCharge, unit: .percent)
        // First row is the verbatim capacity text; numeric batteryHealth is never shown here. It is named by the
        // figure's source, and only Haris's own estimate carries the estimate explanation.
        batteryCard.rowLabels[0].stringValue = Self.capacityName(d.batteryCapacitySource)
        batteryCard.capacityExplanation.isHidden = d.batteryCapacitySource != .estimate
        batteryCard.rowValues[0].stringValue = f.verbatimText(d.batteryMaximumCapacity)
        batteryCard.rowValues[0].textColor = f.verbatimTone(d.batteryMaximumCapacity)
        let rows: [(OverviewReading, MetricUnit)] = [(d.batteryCycles, .count), (d.batteryTemperature, .celsius)]
        for (offset, row) in rows.enumerated() {
            batteryCard.rowValues[offset + 1].stringValue = f.text(row.0, unit: row.1)
            batteryCard.rowValues[offset + 1].textColor = f.tone(row.0, unit: row.1)
        }
        let charge = f.validValue(d.batteryCharge, unit: .percent)
        batteryCard.glyph.fraction = charge.map { CGFloat($0 / 100) }
        batteryCard.bar.segments = charge.map { [(CGFloat($0 / 100), OverviewPalette.green)] } ?? []
    }

    private func applyDisk(_ reading: OverviewDiskReading) {
        let f = format
        var summary = OverviewFormat.dash, available = OverviewFormat.dash
        var caption: String?
        var diskStale = false
        var legend: OverviewDiskCard.Legend = ([], [], nil)
        /// With categories: the legend naming as many as the card fits.
        var legendFor: ((Int) -> OverviewDiskCard.Legend)?
        switch reading {
        case .measuring: caption = "Measuring…"
        case .unavailable(let reason): caption = f.caption(reason: reason)
        case .capacity(let used, let total, let free, let date, let stale, let categories, let source):
            func legendNaming(_ model: OverviewDiskModel) -> OverviewDiskCard.Legend {
                var result: OverviewDiskCard.Legend = ([], [], nil)
                for segment in model.segments {
                    result.rows.append((segment.name, f.bytesText(segment.bytes), segment.color,
                                        segment.isOther ? OverviewDiskModel.otherHelp(source) : nil))
                    result.segments.append((CGFloat(Double(segment.bytes) / Double(model.scale)), segment.color))
                }
                result.rows.append(("Available", f.bytesText(model.free), OverviewPalette.availableDot, nil))
                if model.categorized {
                    result.note = source.map { f.scanNote($0, now: date) + (model.overflow ? " · some files share storage" : "") }
                } else {
                    // A record from before categories names no folders: it asks for a new scan.
                    result.note = source == nil ? "Analyze Disk to see what uses space." : "Scan your disk again to see what uses space."
                }
                return result
            }
            if let model = OverviewDiskModel(used: used, total: total, free: free, categories: categories) {
                summary = "\(f.bytesText(model.used)) used of \(f.bytesText(model.total))"
                available = "\(f.bytesText(model.free)) available"
                caption = stale ? f.staleCaption(date) : nil
                diskStale = stale
                legend = legendNaming(model)
                if model.categorized {
                    legendFor = { limit in
                        OverviewDiskModel(used: used, total: total, free: free, categories: categories, limit: limit).map(legendNaming)
                            ?? legend
                    }
                }
            } else {
                caption = "Unavailable"
            }
        }
        diskCard.summary.textColor = summary == OverviewFormat.dash ? OverviewPalette.unavailable
            : (diskStale ? OverviewPalette.stale : .labelColor)
        // Current and stale stay secondary; measuring, unavailable and invalid are tertiary.
        diskCard.available.textColor = available == OverviewFormat.dash ? OverviewPalette.unavailable : .secondaryLabelColor
        diskCard.summary.stringValue = summary
        diskCard.available.stringValue = available
        diskCard.captionLabel.setOptional(caption)
        diskCard.noteLabel.setOptional(legend.note)
        diskCard.setLegend(legend.rows)
        diskCard.bar.segments = legend.segments
        diskCard.legendFor = legendFor
        diskCard.fitLegend()
    }

    // MARK: Accessibility

    private func refreshAccessibility() {
        let f = format, d = current
        func spoken(_ r: OverviewReading, _ u: MetricUnit) -> String { f.spoken(r, unit: u) }
        func group(_ name: String, _ r: OverviewReading, _ u: MetricUnit) -> String {
            f.groupLabel(name, r, spoken: spoken(r, u), valid: f.validValue(r, unit: u) != nil)
        }
        var cpuRows = [("CPU usage", spoken(d.cpu, .percent), f.help(d.cpu), false),
                       ("GPU usage", spoken(d.gpu, .percent), f.help(d.gpu), true),
                       ("Temperature", spoken(d.temperature, .celsius), f.help(d.temperature), true)]
        if !d.fanless { cpuRows.append(("Fan speed", f.spokenRPM(d.fanRPM), f.help(d.fanRPM), true)) }
        cpuCard.refreshAX(label: group("CPU", d.cpu, .percent), children: cpuRows)
        memoryCard.refreshAX(label: group("Memory", d.memory, .percent), children: [
            ("Memory usage", spoken(d.memory, .percent), f.help(d.memory), false)])
        networkCard.refreshAX(label: networkLabel(d), children: [
            ("Download speed", spoken(d.download, .bytesPerSecond), f.help(d.download), false),
            ("Upload speed", spoken(d.upload, .bytesPerSecond), f.help(d.upload), true)])
        batteryCard.refreshAX(label: group("Battery", d.batteryCharge, .percent), children: [
            ("Charge", spoken(d.batteryCharge, .percent), f.help(d.batteryCharge)),
            (Self.capacityName(d.batteryCapacitySource), f.verbatimSpoken(d.batteryMaximumCapacity), f.verbatimHelp(d.batteryMaximumCapacity)),
            ("Cycles", spoken(d.batteryCycles, .count), f.help(d.batteryCycles)),
            ("Temperature", spoken(d.batteryTemperature, .celsius), f.help(d.batteryTemperature))])
        refreshDiskAccessibility(d.disk)
        var children: [NSView] = [titleLabel, specsRow.isHidden ? subtitleLabel : specsRow, statusLabel]
        if !refreshLabel.isHidden { children.append(refreshLabel) }
        if let duration { children.append(duration) }
        children += [cpuCard, memoryCard, networkCard, batteryCard, diskCard]
        setAccessibilityChildren(children)
    }

    private func refreshDiskAccessibility(_ reading: OverviewDiskReading) {
        let f = format
        let ready = diskCard.summary.stringValue != OverviewFormat.dash
        var state = "unavailable"
        var label = "Disk, unavailable"
        var help: String?
        switch reading {
        case .measuring:
            state = "measuring"; label = "Disk, measuring"
        case .unavailable:
            break
        case .capacity(_, _, _, let date, let stale, _, _):
            guard ready else { break }
            help = f.help(date: date, stale: stale)
            state = ""
            label = "Disk, \(diskCard.summary.stringValue)"
            if stale { label += ", stale" + (f.timeString(date).map { ", as of \($0)" } ?? "") }
        }
        diskCard.refreshAX(label: label, children: [
            ("Disk usage", ready ? diskCard.summary.stringValue : state, help ?? (diskCard.captionLabel.isHidden ? nil : diskCard.captionLabel.stringValue)),
            ("Disk available", ready ? diskCard.available.stringValue : state, help)], rowHelp: help)
    }

    private func networkLabel(_ d: OverviewDisplay) -> String {
        let f = format
        let dlValid = f.validValue(d.download, unit: .bytesPerSecond) != nil
        let ulValid = f.validValue(d.upload, unit: .bytesPerSecond) != nil
        guard dlValid || ulValid else {
            if case .measuring = d.download { return "Network, measuring" }
            if case .measuring = d.upload { return "Network, measuring" }
            return "Network, unavailable"
        }
        var label = "Network, download \(f.spoken(d.download, unit: .bytesPerSecond)), upload \(f.spoken(d.upload, unit: .bytesPerSecond))"
        for reading in [d.download, d.upload] {
            if case .value(_, let date, true) = reading {
                label += ", stale" + (f.timeString(date).map { ", as of \($0)" } ?? "")
                break
            }
        }
        return label
    }
}

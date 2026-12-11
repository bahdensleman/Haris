import Foundation

enum ReportsPeriod: Int, CaseIterable {
    case today, yesterday, week, month
    var title: String { ["Today", "Yesterday", "7 days", "30 days"][rawValue] }
}

struct ReportsSample: Equatable {
    let at: Date
    let value: Double
}

/// The period's totals; nil when no point in it had that reading.
struct ReportsSummary: Equatable {
    var onBattery: TimeInterval?
    var plugIns: Int?
    var cpuAverage: Double?
    var hottest: Double?
}

/// Pure calculations over saved points.
enum ReportsModel {
    /// A gap longer than this between two points is time asleep or with the app closed.
    static func breaks(after interval: TimeInterval) -> TimeInterval { interval * 1.5 }

    /// Today and Yesterday follow calendar days; 7 and 30 days end now.
    static func range(_ period: ReportsPeriod, now: Date, calendar: Calendar) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        switch period {
        case .today:
            return DateInterval(start: today, end: calendar.date(byAdding: .day, value: 1, to: today) ?? now)
        case .yesterday:
            return DateInterval(start: calendar.date(byAdding: .day, value: -1, to: today) ?? today, end: today)
        case .week:
            return DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now)
        case .month:
            return DateInterval(start: now.addingTimeInterval(-Double(ReportsRecorder.keptDays) * 86_400), end: now)
        }
    }
    /// The points recorded inside the range, oldest first. A point at the very
    /// start belongs to the time before it.
    static func points(_ history: ReportsHistory, in range: DateInterval) -> [ReportPoint] {
        history.points.filter { $0.at > range.start && $0.at <= range.end }.sorted { $0.at < $1.at }
    }
    static func summary(_ points: [ReportPoint], interval: TimeInterval = ReportsRecorder.interval) -> ReportsSummary {
        var summary = ReportsSummary()
        let plugged = points.compactMap(\.onCharger)
        if !plugged.isEmpty {
            summary.onBattery = Double(plugged.filter { !$0 }.count) * interval
            summary.plugIns = points.reduce(0) { $0 + ($1.plugIns ?? 0) }
        }
        let cpu = points.compactMap(\.cpu)
        if !cpu.isEmpty { summary.cpuAverage = cpu.reduce(0, +) / Double(cpu.count) }
        summary.hottest = points.compactMap(\.temperature).max()
        return summary
    }
    /// Lines to draw: a new segment starts after a gap, a start or wake, or a missing reading.
    static func segments(_ points: [ReportPoint], interval: TimeInterval = ReportsRecorder.interval,
                         _ value: (ReportPoint) -> Double?) -> [[ReportsSample]] {
        var segments: [[ReportsSample]] = [], current: [ReportsSample] = []
        for point in points {
            guard let reading = value(point) else {
                if !current.isEmpty { segments.append(current); current = [] }
                continue
            }
            if let last = current.last, point.resumed == true || point.at.timeIntervalSince(last.at) > breaks(after: interval) {
                segments.append(current); current = []
            }
            current.append(ReportsSample(at: point.at, value: reading))
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }
    /// Spans while charging, each point covering the interval before it.
    static func chargingBands(_ points: [ReportPoint], interval: TimeInterval = ReportsRecorder.interval) -> [DateInterval] {
        var bands: [DateInterval] = []
        for point in points where point.charging == true {
            let band = DateInterval(start: point.at.addingTimeInterval(-interval), end: point.at)
            if let last = bands.last, band.start <= last.end {
                bands[bands.count - 1] = DateInterval(start: last.start, end: max(last.end, band.end))
            } else {
                bands.append(band)
            }
        }
        return bands
    }
}

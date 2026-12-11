import Foundation

/// Immutable recorded values for one export, including the preceding point used
/// to describe continuity at the selected period's boundary.
struct ReportsCSVSnapshot {
    let points: [ReportPoint]
    let health: [ReportHealth]
    let predecessor: ReportPoint?

    var isEmpty: Bool { points.isEmpty && health.isEmpty }
}

/// The fixed, allowlisted Reports CSV format. No display formatting is used.
enum ReportsCSV {
    private static let header = [
        "row_kind", "timestamp_utc", "nominal_interval_seconds", "charge_percent",
        "charging", "on_charger", "cpu_average_percent", "memory_average_percent",
        "cpu_temperature_max_c", "plug_in_count", "resumed", "gap_before",
        "raw_capacity_estimate_percent", "cycle_count"
    ]

    /// Selects (start, end] points and the same independent health window as Reports.
    static func snapshot(_ history: ReportsHistory, range: DateInterval, now: Date) -> ReportsCSVSnapshot {
        let points = ReportsModel.points(history, in: range)
        let cutoff = now.addingTimeInterval(-Double(ReportsRecorder.keptDays) * 86_400)
        let health = history.health.filter { $0.day.addingTimeInterval(86_400) > cutoff && $0.day <= now }
            .sorted { $0.day < $1.day }
        let predecessor = history.points.filter { $0.at <= range.start }.max { $0.at < $1.at }
        return ReportsCSVSnapshot(points: points, health: health, predecessor: predecessor)
    }

    /// UTF-8 without BOM, CRLF records, UTC instants and original numeric precision.
    /// The context parameters are deliberately ignored: CSV always uses °C and
    /// decimal dots, regardless of the UI's unit or locale.
    static func data(_ snapshot: ReportsCSVSnapshot, locale _: Locale = .current,
                     temperatureUnit _: TemperatureUnit = .celsius) -> Data {
        let date = ISO8601DateFormatter()
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var output = record(header)
        var previous = snapshot.predecessor
        for point in snapshot.points.sorted(by: { $0.at < $1.at }) {
            let gap: Bool?
            if point.resumed == true { gap = true }
            else { gap = previous.map { point.at.timeIntervalSince($0.at) > 450 } }
            output += record([
                "point", date.string(from: point.at), "300", number(point.charge),
                boolean(point.charging), boolean(point.onCharger), number(point.cpu),
                number(point.memory), number(point.temperature), point.plugIns.map(String.init) ?? "",
                boolean(point.resumed), boolean(gap), "", ""
            ])
            previous = point
        }
        for day in snapshot.health.sorted(by: { $0.day < $1.day }) {
            output += record(["daily_health", date.string(from: day.day)] + Array(repeating: "", count: 10)
                + [number(day.capacity), day.cycles.map(String.init) ?? ""])
        }
        return Data(output.utf8)
    }

    /// Escapes a text cell using CSV's doubled-quote convention.
    static func escape(_ cell: String) -> String {
        guard cell.contains(",") || cell.contains("\"") || cell.contains("\r") || cell.contains("\n") else { return cell }
        return "\"" + cell.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func record(_ cells: [String]) -> String { cells.map(escape).joined(separator: ",") + "\r\n" }
    private static func boolean(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "" }
    private static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        return value == 0 ? "0" : String(value)
    }
}

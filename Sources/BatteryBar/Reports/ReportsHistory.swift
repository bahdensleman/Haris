import Foundation

/// One point of the local history, covering the `ReportsRecorder.interval`
/// before `at`. A reading the Mac didn't give stays nil, never zero.
struct ReportPoint: Codable, Equatable {
    var at: Date
    /// Battery charge in percent, the last reading.
    var charge: Double?
    var charging: Bool?
    var onCharger: Bool?
    /// Average CPU use in percent.
    var cpu: Double?
    /// Average memory use in percent of the total.
    var memory: Double?
    /// Highest temperature in °C.
    var temperature: Double?
    /// Times the charger was connected during this point's interval.
    var plugIns: Int? = nil
    /// The first point after BatteryBar started or the Mac woke: never joined to the one before.
    var resumed: Bool? = nil
}

/// Battery health read on one calendar day.
struct ReportHealth: Codable, Equatable {
    /// The start of the day.
    var day: Date
    /// Maximum capacity in percent.
    var capacity: Double?
    var cycles: Int?
}

/// Everything the Reports page shows, as saved on this Mac.
struct ReportsHistory: Codable, Equatable {
    static let currentVersion = 1
    var version = ReportsHistory.currentVersion
    var points: [ReportPoint] = []
    var health: [ReportHealth] = []

    /// Only the last `days` days.
    func pruned(now: Date, days: Int = ReportsRecorder.keptDays) -> ReportsHistory {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var kept = self
        kept.points = points.filter { $0.at >= cutoff }
        // A day stays while any part of it is inside the kept days.
        kept.health = health.filter { $0.day.addingTimeInterval(86_400) > cutoff }
        return kept
    }
}

protocol ReportsPersistence {
    /// nil when nothing was saved yet.
    func load() throws -> Data?
    func save(_ data: Data) throws
}

/// ~/Library/Application Support/Haris/reports-history.json, on this Mac only.
struct ReportsFile: ReportsPersistence {
    let url: URL
    static var live: ReportsFile {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ReportsFile(url: base.appendingPathComponent("Haris", isDirectory: true)
            .appendingPathComponent("reports-history.json"))
    }
    func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
    func save(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }
}

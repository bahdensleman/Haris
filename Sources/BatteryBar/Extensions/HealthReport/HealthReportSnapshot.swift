import Foundation
import BatteryBarCore

enum HealthReportSection: String, CaseIterable, Hashable {
    case system, battery, load, storage, connection, speed
    var title: String {
        switch self {
        case .system: return "System"
        case .battery: return "Battery"
        case .load: return "Load and temperature"
        case .storage: return "Storage and drive health"
        case .connection: return "Current connection"
        case .speed: return "Latest speed results"
        }
    }
}
struct HealthReportReading: Equatable {
    let label: String
    let value: String
    let source: String
    let observedAt: Date?
    let freshness: String
}
struct HealthReportSnapshot {
    let id: UUID
    let createdAt: Date
    let rows: [HealthReportSection: [HealthReportReading]]
    static func capture(samples: [MetricSample], health: DiskHealthSnapshot? = nil,
                        diskSpeed: DiskSpeedResult? = nil, networkSpeed: NetworkSpeedResult? = nil,
                        version: String, now: Date, monotonic: Double) -> HealthReportSnapshot {
        // Fixed labels and typed scalars only. Detail payloads and device identifiers
        // are deliberately not accepted by this boundary. No source acquisition.
        func scalar(_ id: String, _ label: String, _ unit: MetricUnit, _ suffix: String,
                    scale: Double = 1) -> HealthReportReading {
            guard let sample = samples.first(where: { $0.id.rawValue == id }), sample.unit == unit else {
                return .init(label: label, value: "Unavailable", source: "Existing monitoring", observedAt: nil, freshness: "Unavailable")
            }
            var value = "Unavailable", freshness = "Unavailable"
            switch sample.state {
            case .available(let number), .stale(let number):
                value = (number.value / scale).formatted(.number.precision(.fractionLength(0...1))) + " " + suffix
                if case .stale = sample.state { freshness = "Stale" }
                else { freshness = monotonic >= sample.capturedAt && monotonic - sample.capturedAt <= 60 ? "Current held reading" : "Stale" }
            case .unavailable(.noBattery): value = "Not present"; freshness = "Not present"
            case .measuring: value = "Not measured"; freshness = "Not measured"
            case .unavailable: break
            }
            return .init(label: label, value: value, source: "Existing monitoring", observedAt: sample.displayTime, freshness: freshness)
        }
        func fixed(_ label: String, _ value: String, source: String = "Application", at: Date? = nil, freshness: String = "Snapshot") -> HealthReportReading {
            .init(label: label, value: value, source: source, observedAt: at, freshness: freshness)
        }
        // A bundle value is not trusted as free text: only a bounded numeric version.
        let safeVersion = version.range(of: #"^[0-9]+(\.[0-9]+){1,3}$"#, options: .regularExpression) != nil && version.count <= 32 ? version : "Unavailable"
        var rows: [HealthReportSection: [HealthReportReading]] = [
            .system: [fixed("Platform", "macOS"), fixed("Haris version", safeVersion),
                      fixed("System details", "Unavailable", source: "No additional acquisition")],
            .battery: [scalar("battery.charge", "Battery charge", .percent, "%"),
                       scalar("battery.health", "Battery capacity estimate", .percent, "%"),
                       scalar("battery.cycles", "Charge cycles", .count, "cycles"),
                       scalar("battery.temperature", "Battery temperature", .celsius, "°C"),
                       scalar("battery.live-power", "Battery power", .watts, "W")],
            .load: [scalar("cpu.usage", "CPU usage", .percent, "%"), scalar("gpu.usage", "GPU usage", .percent, "%"),
                    scalar("memory.used", "Memory used", .bytes, "GiB", scale: 1_073_741_824),
                    scalar("memory.total", "Memory total", .bytes, "GiB", scale: 1_073_741_824),
                    scalar("sensors.temperature", "Temperature", .celsius, "°C"), scalar("sensors.fan-speed", "Fan speed", .count, "RPM")],
            .storage: [scalar("disk.used", "Storage used", .bytes, "GiB", scale: 1_073_741_824),
                       scalar("disk.read-rate", "Disk read activity", .bytesPerSecond, "MB/s", scale: 1_000_000),
                       scalar("disk.write-rate", "Disk write activity", .bytesPerSecond, "MB/s", scale: 1_000_000)],
            .connection: [scalar("network.download-rate", "Download activity", .bytesPerSecond, "MB/s", scale: 1_000_000),
                          scalar("network.upload-rate", "Upload activity", .bytesPerSecond, "MB/s", scale: 1_000_000),
                          fixed("Internet access", "Not tested", source: "Activity is not an Internet reachability test")], .speed: []]
        var healthText = "Not measured"
        if let health {
            switch health.result.state {
            case .verified: healthText = "Verified"
            case .failing: healthText = "Failing"
            case .notSupported: healthText = "Not supported"
            case .notAvailable: healthText = "Unavailable"
            case .readError: healthText = "Read error"
            case .incomplete: healthText = "Incomplete"
            }
        }
        rows[.storage, default: []].append(fixed("Drive health", healthText, source: "Existing drive health result", at: health?.checkedAt,
            freshness: health.map { $0.isFresh(at: monotonic) ? "Held result" : "Stale" } ?? "Not measured"))
        func speed(_ label: String, _ value: Double?, _ unit: String, _ at: Date?, _ method: String) -> HealthReportReading {
            let text = value.flatMap { $0.isFinite && $0 >= 0 ? $0.formatted(.number.precision(.fractionLength(0...1))) + " " + unit : nil } ?? "Not measured"
            return fixed(label, text, source: method, at: at, freshness: value == nil ? "Not measured" : "Last successful test; not current speed")
        }
        rows[.speed] = [speed("Disk write", diskSpeed?.writeMBps, "MB/s", diskSpeed?.capturedAt, "Sequential file test; flush included"),
                       speed("Disk read", diskSpeed?.readMBps, "MB/s", diskSpeed?.capturedAt, "Sequential file test"),
                       speed("Network download", networkSpeed?.downloadMbps, "Mbps", networkSpeed?.capturedAt, "Apple networkQuality"),
                       speed("Network upload", networkSpeed?.uploadMbps, "Mbps", networkSpeed?.capturedAt, "Apple networkQuality"),
                       speed("Unloaded latency", networkSpeed?.latencyMS, "ms", networkSpeed?.capturedAt, "Apple networkQuality"),
                       speed("Responsiveness", networkSpeed?.responsivenessRPM, "RPM", networkSpeed?.capturedAt, "Apple networkQuality; response under load")]
        return .init(id: UUID(), createdAt: now, rows: rows)
    }
}
struct HealthReportPreview {
    let snapshot: HealthReportSnapshot
    let sections: Set<HealthReportSection>
}

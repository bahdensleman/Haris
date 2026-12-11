import Foundation
import BatteryBarCore
import BatteryBarPlatform

internal typealias Shell = BatteryBarPlatform.Shell

/// Formats immutable accepted source frames. Live renders come from the runtime's main-thread
/// deliveries, so `identify` (B7, the main-thread-only resolver) is only called there.
final class CPUModule: Module {
    let title = "CPU"
    let symbolName = "cpu"
    let interval: TimeInterval = 2
    let widget = BarWidget.labeled(label: "CPU", template: "100%")
    private let driver: any ModuleDriving
    /// Names the "Top processes:" rows (B7); nil keeps the raw names.
    private let identify: ((ProcessRecord) -> ProcessIdentity)?
    init(driver: any ModuleDriving, identify: ((ProcessRecord) -> ProcessIdentity)? = nil) {
        self.driver = driver
        self.identify = identify
    }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .cpu, force: force))
    }
    func menuWillOpen() -> ModuleSnapshot? { render(driver.menuOpen(category: .cpu)) }
    func render(_ frames: [MonitoringDelivery]) -> ModuleSnapshot {
        let d = ModuleDisplay.detail(.cpu, in: frames)
        guard case .cpu(let cpu)? = d.value else {
            return ModuleSnapshot(symbolName: symbolName, barText: "–", menuRows: ["CPU:", Fmt.row("Total", d.status)])
        }
        let total = cpu.userPercent.value + cpu.systemPercent.value
        var rows = ["CPU:", Fmt.row("Total", Fmt.percent1(total)),
            Fmt.row("User", Fmt.percent1(cpu.userPercent.value)), Fmt.row("System", Fmt.percent1(cpu.systemPercent.value)),
            Fmt.row("Idle", Fmt.percent1(cpu.idlePercent.value))]
        if cpu.topologyVerified {
            for level in cpu.levels {
                rows.append(Fmt.row("\(Fmt.sanitized(level.name)) cores (\(level.cpuIndices.count))", level.busyPercent.map { Fmt.percent1($0.value) } ?? "–"))
            }
        }
        if cpu.loadAverages.allSatisfy({ $0 != nil }) {
            rows.append(Fmt.row("Load average", cpu.loadAverages.map { String(format: "%.2f", $0!.value) }.joined(separator: "  ")))
        }
        let p = ModuleDisplay.detail(.processes, in: frames)
        if case .processes(let processes)? = p.value {
            let processRows = processes.records.compactMap { record -> String? in
                guard let name = name(record) else { return nil }
                return Fmt.row(name.count > 28 ? String(name.prefix(27)) + "…" : name, String(format: "%.1f%%", record.cpuPercent.value))
            }
            if !processRows.isEmpty { rows += ["-", "Top processes:"] + processRows }
        }
        ModuleDisplay.stale(&rows, d.stale || p.stale)
        return ModuleSnapshot(symbolName: symbolName, barText: Fmt.percent(total), menuRows: rows)
    }

    /// The raw name, or the one the CPU popover shows for the same record (B7).
    private func name(_ record: ProcessRecord) -> String? {
        if let identify { return PopoverParts.shown(record, identify)?.name }
        let name = Fmt.sanitized(record.rawExecutableName).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

/// App-side projection only: no clock reads or acquisition while formatting.
enum ModuleDisplay {
    struct Detail {
        let sample: DetailSample?
        var value: ModuleDetail? {
            switch sample?.state { case .available(let value)?, .stale(let value)?: return value; default: return nil }
        }
        var status: String { if case .measuring? = sample?.state { return "measuring…" }; return "unavailable" }
        var stale: Bool { if case .stale? = sample?.state { return true }; return false }
        var missing: String { if sample == nil { return "…" }; if case .measuring? = sample?.state { return "…" }; return "–" }
    }
    static func detail(_ kind: DetailKind, in frames: [MonitoringDelivery]) -> Detail {
        Detail(sample: frames.flatMap(\.details).first { $0.kind == kind })
    }
    static func metric(_ name: String, in frames: [MonitoringDelivery]) -> MetricSample? {
        frames.flatMap(\.samples).first { $0.id.rawValue == name }
    }
    static func metricText(_ sample: MetricSample?, format: (Double) -> String) -> String {
        switch sample?.state {
        case .available(let value)?, .stale(let value)?: return format(value.value)
        case .measuring?: return "measuring…"
        default: return "unavailable"
        }
    }
    static func isStale(_ sample: MetricSample?) -> Bool { if case .stale? = sample?.state { return true }; return false }
    static func stale(_ rows: inout [String], _ stale: Bool) { if stale { rows.append(Fmt.row("Status", "stale")) } }
    static func percent(_ used: UInt64, _ total: UInt64) -> Int {
        total == 0 ? 0 : Int(safely: min(Double(used) / Double(total) * 100, 100), in: 0...100) ?? 0
    }
}

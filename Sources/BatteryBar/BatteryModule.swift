import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Formats immutable accepted source frames on the existing module background queue.
final class BatteryModule: Module {
    let title = "Battery"
    let symbolName = "battery.100percent"
    let interval: TimeInterval = 30
    let widget = BarWidget.glyph
    private let driver: any ModuleDriving
    private let formatUpdated: (Date) -> String
    init(driver: any ModuleDriving,
         formatUpdated: @escaping (Date) -> String = {
             DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short)
         }) {
        self.driver = driver
        self.formatUpdated = formatUpdated
    }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .battery, force: force))
    }
    func render(_ frames: [MonitoringDelivery]) -> ModuleSnapshot {
        let q = ModuleDisplay.detail(.batteryCharge, in: frames), h = ModuleDisplay.detail(.batteryHealth, in: frames)
        var soc = "–", charging = false, cycles = h.missing, capacity = h.missing, condition = h.missing
        var glyph = BarGlyph(fill: nil, tone: .normal, noBattery: false)
        var healthCapacity = "–", healthCycles = "–"
        // macOS's figure is its maximum capacity; only Haris's own figure is named and explained as an estimate.
        var capacityRows = [Fmt.row("Maximum Capacity", capacity)]
        if case .batteryCharge(let charge)? = q.value {
            soc = charge.chargePercent.map { Fmt.percent($0.value) } ?? "–"
            charging = charge.charging == true
            glyph.noBattery = charge.presence == .absent
            glyph.fill = charge.chargePercent.map { min(max($0.value / 100, 0), 1) }
            // Green whenever the charger is connected, charging or full; red at 20 % or less on battery.
            if charge.powerSource == .adapter { glyph.tone = .onCharger }
            else if charge.powerSource == .battery, let percent = charge.chargePercent?.value, percent <= 20 { glyph.tone = .low }
        }
        if case .batteryHealth(let health)? = h.value {
            cycles = health.cycles.map(String.init) ?? "–"
            capacity = health.capacityEstimateText ?? "–"
            condition = BatteryInfo.displayCondition(health.rawCondition) ?? "–"
            (healthCapacity, healthCycles) = (capacity, cycles)
            capacityRows = health.capacitySource == .estimate && health.capacityEstimateText != nil
                ? [Fmt.row("Raw capacity estimate", capacity), "Read from macOS once a day. Not Apple's official health figure."]
                : [Fmt.row("Maximum Capacity", capacity)]
        }
        // The icon's tooltip, with "–" for a missing part; "Charge –" alone until anything is read.
        let tooltip = glyph.noBattery ? "No battery"
            : q.value == nil && h.value == nil ? "Charge –"
            : "Charge \(soc) · Health \(healthCapacity) · \(healthCycles) cycles"
        let acceptedWall = h.sample?.displayTime ?? q.sample?.displayTime
        let updated = acceptedWall.map(formatUpdated) ?? "–"
        var rows = ["Battery:", Fmt.row("State of Charge", soc + (charging ? "  (charging)" : "")), Fmt.row("Cycle Count", cycles),
            Fmt.row("Condition", condition)] + capacityRows + [Fmt.row("Updated", updated)]
        ModuleDisplay.stale(&rows, q.stale || h.stale)
        var snapshot = ModuleSnapshot(symbolName: symbolName, barText: tooltip, menuRows: rows)
        snapshot.barGlyph = glyph
        return snapshot
    }
}

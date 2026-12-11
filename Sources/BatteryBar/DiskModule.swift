import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Formats immutable accepted source frames on the existing module background queue.
final class DiskModule: Module {
    let title = "Disk"
    let symbolName = "internaldrive"
    let interval: TimeInterval = 2
    let widget = BarWidget.labeled(label: "SSD", template: "100%")
    private let driver: any ModuleDriving
    init(driver: any ModuleDriving) { self.driver = driver }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .disk, force: force))
    }
    func render(_ frames: [MonitoringDelivery], storageUnit: ByteUnit = .decimal) -> ModuleSnapshot {
        let d = ModuleDisplay.detail(.diskCapacity, in: frames)
        var rows = ["Startup disk:"]
        var bar = "–"
        if case .diskCapacity(let disk)? = d.value {
            bar = "\(ModuleDisplay.percent(disk.used, disk.total))%"
            rows += [Fmt.row("Used", bar), Fmt.row("Used / Total", "\(Fmt.bytes(disk.used, unit: storageUnit)) of \(Fmt.bytes(disk.total, unit: storageUnit))"),
                     Fmt.row("Free", Fmt.bytes(disk.free, unit: storageUnit))]
        } else { rows.append(Fmt.row("Capacity", d.status)) }
        let read = ModuleDisplay.metric("disk.read-rate", in: frames), write = ModuleDisplay.metric("disk.write-rate", in: frames)
        rows += ["-", "Activity:", Fmt.row("Read", ModuleDisplay.metricText(read, format: Fmt.rate)), Fmt.row("Write", ModuleDisplay.metricText(write, format: Fmt.rate))]
        ModuleDisplay.stale(&rows, d.stale || ModuleDisplay.isStale(read) || ModuleDisplay.isStale(write))
        return ModuleSnapshot(symbolName: symbolName, barText: bar, menuRows: rows)
    }
}

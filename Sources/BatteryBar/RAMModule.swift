import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Formats immutable accepted source frames on the existing module background queue.
final class RAMModule: Module {
    let title = "RAM"
    let symbolName = "memorychip"
    let interval: TimeInterval = 2
    let widget = BarWidget.labeled(label: "RAM", template: "100%")
    private let driver: any ModuleDriving
    init(driver: any ModuleDriving) { self.driver = driver }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .ram, force: force))
    }
    func render(_ frames: [MonitoringDelivery], memoryUnit: ByteUnit = .binary) -> ModuleSnapshot {
        let d = ModuleDisplay.detail(.memory, in: frames)
        guard case .memory(let memory)? = d.value else {
            return ModuleSnapshot(symbolName: symbolName, barText: "–", menuRows: ["Memory:", Fmt.row("Status", d.status)])
        }
        let mem = { (bytes: UInt64) in SystemInfo.format(bytes, style: memoryUnit.countStyle) }
        let percent = ModuleDisplay.percent(memory.used, memory.total)
        var rows = ["Memory:", Fmt.row("Used", "\(percent)%"),
            Fmt.row("Used / Total", "\(mem(memory.used)) of \(mem(memory.total))"), Fmt.row("App memory", mem(memory.app)),
            Fmt.row("Wired", mem(memory.wired)), Fmt.row("Compressed", mem(memory.compressed)), Fmt.row("Cached files", mem(memory.cached))]
        if let swap = memory.swap { rows.append(Fmt.row("Swap used", swap.total == 0 ? "0 MB" : "\(mem(swap.used)) of \(mem(swap.total))")) }
        var pressure: String
        switch memory.pressureLevel { case 1?: pressure = "Normal"; case 2?: pressure = "Warning"; case 4?: pressure = "Critical"; case let level?: pressure = "Level \(level)"; default: pressure = "–" }
        if let free = memory.freePercent { pressure += " (\(Int(safely: free.value) ?? 0)% free)" }
        rows.append(Fmt.row("Memory pressure", pressure))
        ModuleDisplay.stale(&rows, d.stale)
        return ModuleSnapshot(symbolName: symbolName, barText: "\(percent)%", menuRows: rows)
    }
}

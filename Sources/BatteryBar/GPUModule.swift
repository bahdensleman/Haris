import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Formats immutable accepted source frames on the existing module background queue.
final class GPUModule: Module {
    let title = "GPU"
    let symbolName = "display"
    let interval: TimeInterval = 2
    let widget = BarWidget.labeled(label: "GPU", template: "100%")
    private let driver: any ModuleDriving
    init(driver: any ModuleDriving) { self.driver = driver }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .gpu, force: force))
    }
    func render(_ frames: [MonitoringDelivery], memoryUnit: ByteUnit = .binary) -> ModuleSnapshot {
        let d = ModuleDisplay.detail(.gpu, in: frames)
        guard case .gpu(let gpu)? = d.value else {
            return ModuleSnapshot(symbolName: symbolName, barText: "–", menuRows: ["GPU:", Fmt.row("Status", d.status)])
        }
        let percent: (FiniteNumber) -> String = { "\(Int($0.value))%" }
        var rows = ["GPU:"]
        if let raw = gpu.model {
            let model = Fmt.sanitized(raw)
            rows.append(Fmt.row("Model", gpu.cores.map { "\(model) (\($0)-core)" } ?? model))
        }
        rows += [Fmt.row("Utilization", gpu.devicePercent.map(percent) ?? "–"),
            Fmt.row("Renderer", gpu.rendererPercent.map(percent) ?? "–"), Fmt.row("Tiler", gpu.tilerPercent.map(percent) ?? "–"),
            Fmt.row("Memory in use", gpu.memoryBytes.map { Fmt.bytes($0, unit: memoryUnit) } ?? "–")]
        ModuleDisplay.stale(&rows, d.stale)
        return ModuleSnapshot(symbolName: symbolName, barText: gpu.devicePercent.map(percent) ?? "–", menuRows: rows)
    }
}

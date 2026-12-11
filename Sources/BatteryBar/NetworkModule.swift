import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Formats immutable accepted source frames on the existing module background queue.
final class NetworkModule: Module {
    let title = "Network"
    let symbolName = "arrow.up.arrow.down"
    let interval: TimeInterval = 1
    /// Widest text Fmt.rate can produce (at most three integer digits, see scaledRate).
    let widget = BarWidget.stacked(template: "↓ 888.8 MB/s")
    private let driver: any ModuleDriving
    init(driver: any ModuleDriving) { self.driver = driver }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .network, force: force))
    }
    func menuWillOpen() -> ModuleSnapshot? { render(driver.menuOpen(category: .network)) }
    func render(_ frames: [MonitoringDelivery], networkUnit: NetworkUnit = .bytes) -> ModuleSnapshot {
        let d = ModuleDisplay.detail(.networkTraffic, in: frames), iface = ModuleDisplay.detail(.networkInterface, in: frames)
        var rows = ["Network:"]
        if case .networkInterface(let interface)? = iface.value, let raw = interface.bsdName {
            let name = Fmt.sanitized(raw)
            rows += [Fmt.row("Interface", interface.displayName.map { "\(Fmt.sanitized($0)) (\(name))" } ?? name), Fmt.row("Local IP", interface.ipv4.map(Fmt.sanitized) ?? "–")]
        } else if iface.value != nil { rows.append(Fmt.row("Interface", "not connected")) }
        else { rows.append(Fmt.row("Interface", iface.status)) }
        let down: String, up: String, totalIn: String, totalOut: String
        let downBar: String, upBar: String
        if case .networkTraffic(let traffic)? = d.value {
            func missingRate(_ name: String) -> String {
                guard let sample = ModuleDisplay.metric(name, in: frames) else { return "measuring…" }
                return ModuleDisplay.metricText(sample, format: { Fmt.rate($0, unit: networkUnit) })
            }
            down = traffic.downRate.map { Fmt.rate($0.value, unit: networkUnit) } ?? missingRate("network.download-rate")
            up = traffic.upRate.map { Fmt.rate($0.value, unit: networkUnit) } ?? missingRate("network.upload-rate")
            downBar = traffic.downRate.map { Fmt.rate($0.value, unit: networkUnit) } ?? "–"
            upBar = traffic.upRate.map { Fmt.rate($0.value, unit: networkUnit) } ?? "–"
            totalIn = traffic.totalIn.map { Fmt.bytes($0) } ?? "–"; totalOut = traffic.totalOut.map { Fmt.bytes($0) } ?? "–"
        } else { down = d.status; up = d.status; totalIn = "–"; totalOut = "–"; downBar = "–"; upBar = "–" }
        rows += ["-", Fmt.row("Download", down), Fmt.row("Upload", up), Fmt.row("Total in (since launch)", totalIn), Fmt.row("Total out (since launch)", totalOut)]
        ModuleDisplay.stale(&rows, d.stale || iface.stale)
        let lines = ["↓ \(downBar)", "↑ \(upBar)"]
        return ModuleSnapshot(symbolName: symbolName, barText: lines.joined(separator: " "), menuRows: rows, barLines: lines)
    }
}

import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Formats immutable accepted source frames on the existing module background queue.
final class SensorsModule: Module {
    let title = "Sensors"
    let symbolName = "thermometer.medium"
    let interval: TimeInterval = 5
    let widget = BarWidget.labeled(label: "TMP", template: "-100°C")
    private let driver: any ModuleDriving
    init(driver: any ModuleDriving) { self.driver = driver }
    static func temperatureStatus(_ celsius: Double?, unit: TemperatureUnit) -> String {
        guard let celsius, celsius.isFinite, (-100...200).contains(celsius),
              let converted = unit.value(fromCelsius: celsius), let rounded = Int(safely: converted) else { return "–" }
        return "\(rounded)\(unit.symbol)"
    }
    func refresh(force: Bool) -> ModuleSnapshot {
        render(driver.read(category: .sensors, force: force))
    }
    func render(_ frames: [MonitoringDelivery], temperatureUnit: TemperatureUnit = .celsius) -> ModuleSnapshot {
        let d = ModuleDisplay.detail(.sensors, in: frames)
        guard case .sensors(let sensors)? = d.value else {
            return ModuleSnapshot(symbolName: symbolName, barText: "–", menuRows: ["Temperature:", Fmt.row("Sensors", d.status)])
        }
        var rows = ["Temperature:"]
        if sensors.hidCapability == .unavailable { rows.append(Fmt.row("Sensors", "unavailable")) }
        else { rows += [Fmt.row("CPU (max)", Fmt.temperature(sensors.cpuMaximum?.value, unit: temperatureUnit)), Fmt.row("CPU (average)", Fmt.temperature(sensors.cpuAverage?.value, unit: temperatureUnit)), Fmt.row("SSD", Fmt.temperature(sensors.ssd?.value, unit: temperatureUnit)), Fmt.row("Battery", Fmt.temperature(sensors.battery?.value, unit: temperatureUnit))] }
        if !sensors.fans.isEmpty {
            rows += ["-", "Fans:"]
            for (i, fan) in sensors.fans.enumerated() {
                let maximum = fan.maximum.flatMap { Int(safely: $0.value) }.map { " / \($0)" } ?? ""
                rows.append(Fmt.row("Fan \(i+1)", "\(Int(safely: fan.rpm.value).map(String.init) ?? "–")\(maximum) RPM"))
            }
        }
        ModuleDisplay.stale(&rows, d.stale)
        let bar = Self.temperatureStatus(sensors.cpuMaximum?.value, unit: temperatureUnit)
        return ModuleSnapshot(symbolName: symbolName, barText: bar, menuRows: rows)
    }
}

import Foundation
import BatteryBarPlatform

struct BatteryInfo {
    var stateOfCharge: Int?
    var isCharging: Bool = false
    var cycleCount: Int?
    var condition: String?
    var maximumCapacity: String?
    static func readCharge() -> (Int?, Bool) {
        let reader = ModuleNativeReaders(operations: .live())
        guard case .batteryCharge(let charge)? = reader.compatibilityDetail(.batteryCharge, kind: .batteryCharge) else { return (nil, false) }
        return (charge.chargePercent.flatMap { Int(safely: $0.value, in: 0...100) }, charge.charging == true)
    }
    static func readHealth() -> (cycles: Int?, condition: String?, maxCapacity: String?)? {
        let reader = ModuleNativeReaders(operations: .live())
        guard case .batteryHealth(let health)? = reader.compatibilityDetail(.batteryHealth, kind: .batteryHealth) else { return nil }
        return (health.cycles.map(Int.init), displayCondition(health.rawCondition), health.rawMaximumCapacity.map(Fmt.sanitized))
    }
    static func displayCondition(_ raw: String?) -> String? {
        guard let raw = raw.map(Fmt.sanitized) else { return nil }
        switch raw {
        case "Good": return "Normal"
        case "Fair": return "Service Recommended"
        case "Poor", "Check Battery": return "Service Battery"
        default: return raw
        }
    }
}

import Foundation
import BatteryBarPlatform

/// Compatibility facade; topology acquisition and validation live in Platform.
struct CPUTopology {
    struct Level { let name: String; let cpus: [Int] }
    let levels: [Level]
    let verified: Bool
    static func load() -> CPUTopology {
        let reader = ModuleNativeReaders(operations: .live())
        let topology = reader.compatibilityTopology()
        return CPUTopology(levels: topology.levels.map { Level(name: Fmt.sanitized($0.name), cpus: $0.cpuIndices.map(Int.init)) }, verified: topology.verified)
    }
}

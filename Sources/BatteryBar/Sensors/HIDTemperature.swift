import Foundation
import BatteryBarPlatform

/// Serial-queue compatibility facade. Construction performs no native acquisition.
final class HIDTemperature {
    struct Reading { let name: String; let celsius: Double }
    private let reader = ModuleNativeReaders(operations: .live())
    init?() {}
    func reloadServices() { reader.compatibilityHIDReload() }
    func read() -> [Reading] { reader.compatibilityHIDReadings().map { Reading(name: $0.name, celsius: $0.celsius) } }
}

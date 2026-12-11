import Foundation
import BatteryBarPlatform

/// Serial-queue compatibility facade sharing Platform's bounded 80-byte SMC protocol.
final class SMC {
    private let reader = ModuleNativeReaders(operations: .live())
    init?() {}
    func read(_ key: String) -> (type: String, bytes: [UInt8])? { reader.compatibilitySMCRead(key) }
    func number(_ key: String) -> Double? { reader.compatibilitySMCNumber(key) }
    func fans() -> [(rpm: Double, max: Double?)] { reader.compatibilitySMCFans().map { ($0.rpm.value, $0.maximum?.value) } }
}

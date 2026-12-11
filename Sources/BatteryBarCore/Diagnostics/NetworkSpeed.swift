import Foundation
import CoreFoundation

public struct NetworkSpeedResult: Equatable {
    public let capturedAt: Date
    public let downloadMbps: Double
    public let uploadMbps: Double
    public let latencyMS: Double?
    public let responsivenessRPM: Double?
    public static func parse(_ data: Data, exitCode: Int32, capturedAt: Date) -> NetworkSpeedResult? {
        guard exitCode == 0, data.count <= 1 << 20,
              let object = try? JSONSerialization.jsonObject(with: data), let fields = object as? [String: Any],
              !fields.keys.contains(where: { $0.lowercased() == "error" || $0.lowercased().hasPrefix("error_") }) else { return nil }
        func number(_ key: String) -> Double? {
            guard let value = fields[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite, value.doubleValue >= 0 else { return nil }
            return value.doubleValue
        }
        guard let download = number("dl_throughput"), let upload = number("ul_throughput") else { return nil }
        for key in ["base_rtt", "responsiveness"] where fields[key] != nil && !(fields[key] is NSNull) {
            guard number(key) != nil else { return nil }
        }
        return .init(capturedAt: capturedAt, downloadMbps: download / 1_000_000, uploadMbps: upload / 1_000_000,
                     latencyMS: number("base_rtt"), responsivenessRPM: number("responsiveness"))
    }
}

import Foundation

public enum DiskSpeedPolicy {
    public static let payload = 512 * 1024 * 1024
    public static let reserve: UInt64 = 5 * 1024 * 1024 * 1024
    public static let chunk = 1024 * 1024
    public static let budget: TimeInterval = 60
    public static func rate(bytes: Int, seconds: TimeInterval) -> Double? {
        guard bytes >= 0, seconds.isFinite, seconds > 0 else { return nil }
        let value = Double(bytes) / seconds / 1_000_000
        return value.isFinite ? value : nil
    }
    public static func hasCapacity(_ available: UInt64, remaining: Int) -> Bool {
        guard remaining >= 0, remaining <= payload, available >= reserve else { return false }
        return available - reserve >= UInt64(remaining)
    }
}
public enum DiskSpeedStage: String { case idle, preparing, writing, flushing, reading, stopping, cleanup, completed, failed, cancelled }
public struct DiskSpeedResult: Equatable {
    public let capturedAt: Date
    public let bytes: Int
    public let writeMBps: Double
    public let readMBps: Double
    public init(capturedAt: Date, bytes: Int, writeMBps: Double, readMBps: Double) {
        self.capturedAt = capturedAt; self.bytes = bytes; self.writeMBps = writeMBps; self.readMBps = readMBps
    }
}

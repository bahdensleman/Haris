import Foundation

/// The drive's own reported state, not a prediction of future reliability.
public enum DiskHealthState: String, CaseIterable, Equatable {
    case verified, failing, notSupported, notAvailable, readError, incomplete
}
public struct DiskHealthStore: Equatable {
    public let identifier: String
    public let state: DiskHealthState
    public let solidState: Bool?
    public let internalDrive: Bool?
    public init(identifier: String, state: DiskHealthState, solidState: Bool? = nil, internalDrive: Bool? = nil) {
        self.identifier = identifier; self.state = state
        self.solidState = solidState; self.internalDrive = internalDrive
    }
}
/// The startup drive's physical device, as `diskutil info` reports its whole disk (1.2 disk popover).
public struct DiskHealthDevice: Equatable {
    public let model: String?
    public let size: UInt64?
    public let internalDrive: Bool?
    public let busProtocol: String?
    public let solidState: Bool?
    public init(model: String?, size: UInt64?, internalDrive: Bool?, busProtocol: String?, solidState: Bool?) {
        self.model = model; self.size = size; self.internalDrive = internalDrive
        self.busProtocol = busProtocol; self.solidState = solidState
    }
}
public struct DiskHealthResult: Equatable {
    public let state: DiskHealthState
    public let stores: [DiskHealthStore]
    public let device: DiskHealthDevice?
    public init(state: DiskHealthState, stores: [DiskHealthStore] = [], device: DiskHealthDevice? = nil) {
        self.state = state; self.stores = stores; self.device = device
    }
}
public struct DiskHealthSnapshot: Equatable {
    public let result: DiskHealthResult
    public let capturedAt: Double
    public let checkedAt: Date
    public init(result: DiskHealthResult, capturedAt: Double, checkedAt: Date) {
        self.result = result; self.capturedAt = capturedAt; self.checkedAt = checkedAt
    }
}

extension DiskHealthSnapshot {
    public static let cacheLifetime: Double = 6 * 60 * 60
    public func isFresh(at time: Double) -> Bool {
        time.isFinite && capturedAt.isFinite && time >= capturedAt && time - capturedAt <= Self.cacheLifetime
    }
}

import Foundation
import BatteryBarCore

/// Caller-injected acquisition metadata. The caller owns generations and subscription demand.
public struct AcquisitionRequest: Equatable {
    public let sampling: SamplingRequest
    public let acquisitionID: UInt64
    public let generation: UInt64
    public init(sampling: SamplingRequest, acquisitionID: UInt64, generation: UInt64) {
        self.sampling = sampling; self.acquisitionID = acquisitionID; self.generation = generation
    }
}
public enum SourceRefusal: Equatable { case wrongSource, unsupportedMetrics, unsupportedDetails, invalidRequest, busy }
public enum SourceFailure: Equatable { case readFailed, oversized, invalidOutput }
public enum SourceOutcome: Equatable {
    case result(MonitoringResult)
    case samples([MetricSample])
    case failed(SourceFailure)
    case cancelled
}
/// Returned only to the acquisition owner; never a consumer's cancellation token.
public final class SourceReadHandle {
    private let cancel: () -> Void
    init(cancel: @escaping () -> Void) { self.cancel = cancel }
    /// A request, not proof of terminal cleanup or permission to reuse the source.
    public func requestCancellation() { cancel() }
}
public enum SourceStart {
    case started(SourceReadHandle)
    case refused(SourceRefusal)
}
public protocol PlatformMetricSource: AnyObject {
    var source: SourceID { get }
    var supportedMetrics: Set<MetricID> { get }
    func begin(_ request: AcquisitionRequest, completion: @escaping (SourceOutcome) -> Void) -> SourceStart
}
/// Rich acquisition receipt; Bool acknowledges publication, not physical release.
public protocol DetailedPlatformMetricSource: PlatformMetricSource {
    var supportedDetails: Set<DetailKind> { get }
    func beginResult(_ request: RichAcquisitionRequest, completion: @escaping (SourceOutcome) -> Bool) -> SourceStart
}

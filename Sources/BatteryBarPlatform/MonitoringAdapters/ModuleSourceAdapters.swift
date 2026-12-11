import Foundation
import BatteryBarCore

/// Proposed family state, committed only after a valid accepted terminal.
public enum ModuleProposedState: Equatable {
    case nativeCPU(ticks: [UInt32], capturedAt: Double, topology: [CPULevel], topologyVerified: Bool, cachedCPUCount: UInt32)
    case nativeDisk(devices: [ModuleDiskCounters], capturedAt: Double)
    case nativeNetwork(interfaces: [ModuleInterfaceCounters], capturedAt: Double, totalIn: UInt64?, totalOut: UInt64?)
    case unchanged
    case cpu(ticks: [UInt32], capturedAt: Double, topology: [CPULevel])
    case disk(read: UInt64, written: UInt64, capturedAt: Double)
    case network(interfaces: [ModuleInterfaceCounters], capturedAt: Double, totalIn: UInt64, totalOut: UInt64)
    case battery(acceptedAbsentCount: Int)
}
public struct ModuleInterfaceCounters: Equatable {
    public let name: String
    public let index: UInt32
    public let received: UInt64
    public let sent: UInt64
    public init(name: String, index: UInt32, received: UInt64, sent: UInt64) {
        self.name = name; self.index = index; self.received = received; self.sent = sent
    }
}
public struct ModuleAcquisitionCandidate {
    public let outcome: SourceOutcome
    public let proposedState: ModuleProposedState
    public init(outcome: SourceOutcome, proposedState: ModuleProposedState = .unchanged) {
        self.outcome = outcome; self.proposedState = proposedState
    }
}
public final class ModuleSourceSet {
    public typealias Acquire = (RichAcquisitionRequest, ModuleProposedState, Double, Date, () -> Bool) -> ModuleAcquisitionCandidate
    public let sources: [DetailedPlatformMetricSource]
    fileprivate let bridgeSources: [EntryOnlyModuleSource]
    fileprivate let families: [SourceID: ModuleWorkerFamily]
    private let bridgeClock: () -> Double
    private let bridgeWallClock: () -> Date
    private let invalidationLock = NSLock()
    private var lastWakeEpoch: UInt64?
    public init(clock: @escaping () -> Double, wallClock: @escaping () -> Date,
                acquire: @escaping Acquire,
                afterAcceptedBeforeRelease: @escaping (SourceID) -> Void = { _ in },
                beforeReadAfterInvalidation: @escaping (SourceID) -> Void = { _ in },
                onWorkerTeardown: @escaping (SourceID) -> Void = { _ in }) {
        self.bridgeClock = clock
        self.bridgeWallClock = wallClock
        var families: [SourceID: ModuleWorkerFamily] = [:]
        let entries = SourceID.allCases.map { source in
            let key: SourceID
            switch source {
            case .processDetail: key = .cpuFast
            case .diskCapacity: key = .diskFast
            case .networkDetail: key = .networkFast
            case .batteryHealth: key = .batteryCharge
            default: key = source
            }
            let family = families[key] ?? ModuleWorkerFamily(
                clock: clock, wallClock: wallClock, acquire: acquire,
                afterAcceptedBeforeRelease: afterAcceptedBeforeRelease,
                beforeReadAfterInvalidation: beforeReadAfterInvalidation,
                teardown: { onWorkerTeardown(key) })
            families[key] = family
            return EntryOnlyModuleSource(source: source, family: family)
        }
        self.sources = entries
        self.bridgeSources = entries
        self.families = families
    }
    /// Wait until `source`'s family worker has committed its state and released.
    func waitUntilReleased(_ source: SourceID) { bridgeSources.first { $0.source == source }?.waitUntilReleased() }
    public func invalidate(source: SourceID) {
        invalidationLock.lock()
        defer { invalidationLock.unlock() }
        let key: SourceID
        switch source {
        case .processDetail: key = .cpuFast
        case .diskCapacity: key = .diskFast
        case .networkDetail: key = .networkFast
        case .batteryHealth: key = .batteryCharge
        default: key = source
        }
        if source == .processDetail {
            families[key]?.invalidateProcessDetail()
        } else {
            families[key]?.invalidate()
        }
    }
    public func invalidateAll(epoch: UInt64) {
        invalidationLock.lock()
        defer { invalidationLock.unlock() }
        guard lastWakeEpoch != epoch else { return }
        lastWakeEpoch = epoch
        for family in families.values { family.invalidate() }
    }
}
/// Serial physical acquisition with identity-scoped cancellation and accepted state.
private final class ModuleWorkerFamily {
    private final class Epoch {}
    private final class Pending {
        let epoch: Epoch
        let source: SourceID
        var cancelled = false
        init(epoch: Epoch, source: SourceID) { self.epoch = epoch; self.source = source }
    }
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "Haris.module-family", qos: .utility)
    private var active: Pending?
    private var state: ModuleProposedState = .unchanged
    private var epoch = Epoch()
    private let clock: () -> Double
    private let wallClock: () -> Date
    private let acquire: ModuleSourceSet.Acquire
    private let afterAcceptedBeforeRelease: (SourceID) -> Void
    private let beforeReadAfterInvalidation: (SourceID) -> Void
    private var needsReload = false
    private let teardown: () -> Void

    init(clock: @escaping () -> Double, wallClock: @escaping () -> Date,
         acquire: @escaping ModuleSourceSet.Acquire,
         afterAcceptedBeforeRelease: @escaping (SourceID) -> Void,
         beforeReadAfterInvalidation: @escaping (SourceID) -> Void, teardown: @escaping () -> Void) {
        self.clock = clock
        self.wallClock = wallClock
        self.acquire = acquire
        self.afterAcceptedBeforeRelease = afterAcceptedBeforeRelease
        self.beforeReadAfterInvalidation = beforeReadAfterInvalidation
        self.teardown = teardown
    }

    deinit {
        // Active work retains this family until terminal/physical release. Cleanup is
        // queued on its worker even when its final external owner goes away elsewhere.
        let cleanup = teardown
        worker.async { cleanup() }
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        invalidateLocked()
    }

    func invalidateProcessDetail() {
        lock.lock()
        defer { lock.unlock() }
        // Process reads are stateless. Revoke only their pending work, preserving
        // CPU ticks and any CPU acquisition's epoch in this shared worker.
        if active?.source == .processDetail { active?.cancelled = true }
        // The worker still owns the lease until its terminal callback returns.
    }

    // Caller holds the short state lock; physical ownership is unchanged.
    private func invalidateLocked() {
        epoch = Epoch()
        needsReload = true
        if case .network(_, let capturedAt, let totalIn, let totalOut) = state {
            state = .network(interfaces: [], capturedAt: capturedAt, totalIn: totalIn, totalOut: totalOut)
        } else if case .nativeNetwork(_, let capturedAt, let totalIn, let totalOut) = state {
            state = .nativeNetwork(interfaces: [], capturedAt: capturedAt, totalIn: totalIn, totalOut: totalOut)
        } else {
            state = .unchanged
        }
        // The worker alone releases its physical lease after terminal return.
    }

    func start(_ request: RichAcquisitionRequest, invalidateFailures: Bool = false,
               completion: @escaping (SourceOutcome) -> Bool) -> SourceStart {
        lock.lock()
        guard active == nil else {
            lock.unlock()
            return .refused(.busy)
        }
        let pending = Pending(epoch: epoch, source: request.source)
        active = pending
        let snapshot = state
        let reload = needsReload
        needsReload = false
        lock.unlock()
        worker.async { [self] in
            if reload { beforeReadAfterInvalidation(request.source) }
            let candidate = acquire(request, snapshot, clock(), wallClock(), {
                self.lock.lock()
                defer { self.lock.unlock() }
                return pending.cancelled
            })
            let terminal = validated(candidate.outcome, request: request)
            if invalidateFailures, case .failed = terminal {
                lock.lock()
                // A late failure can invalidate only uncancelled work in its current family epoch.
                if active === pending, pending.epoch === epoch, !pending.cancelled {
                    invalidateLocked()
                }
                lock.unlock()
            }
            let accepted = completion(terminal)
            if accepted, case .result = terminal {
                // Keep the physical lease while owner code observes accepted finish.
                // No callback executes under the state lock.
                afterAcceptedBeforeRelease(request.source)
                lock.lock()
                if active === pending, pending.epoch === epoch, !pending.cancelled {
                    if case .unchanged = candidate.proposedState {} else {
                        state = candidate.proposedState
                    }
                }
                lock.unlock()
            }
            lock.lock()
            if active === pending { active = nil }
            lock.unlock()
        }
        return .started(SourceReadHandle { [weak self, weak pending] in
            guard let self, let pending else { return }
            self.lock.lock()
            if self.active === pending { pending.cancelled = true }
            self.lock.unlock()
        })
    }

    func waitUntilReleased() { worker.sync {} }

    private func validated(_ outcome: SourceOutcome, request: RichAcquisitionRequest) -> SourceOutcome {
        switch outcome {
        case .result(let result):
            guard Set(result.samples.map(\.id)) == request.metrics,
                  Set(result.details.map(\.kind)) == request.details else {
                return .failed(.invalidOutput)
            }
            return outcome
        case .samples:
            return .failed(.invalidOutput)
        case .failed, .cancelled:
            return outcome
        }
    }
}

/// Fixed catalogue entry forwarding rich starts into its shared family worker.
private final class EntryOnlyModuleSource: DetailedPlatformMetricSource {
    let source: SourceID
    let supportedMetrics: Set<MetricID>
    let supportedDetails: Set<DetailKind>

    private let family: ModuleWorkerFamily

    init(source: SourceID, family: ModuleWorkerFamily) {
        self.family = family
        self.source = source
        let metricNames: [String]
        switch source {
        case .cpuFast: metricNames = ["cpu.usage"]; supportedDetails = [.cpu]
        case .gpuFast: metricNames = ["gpu.usage"]; supportedDetails = [.gpu]
        case .memoryFast: metricNames = ["memory.used", "memory.total", "memory.pressure"]; supportedDetails = [.memory]
        case .diskFast: metricNames = ["disk.read-rate", "disk.write-rate"]; supportedDetails = [.diskActivity]
        case .diskCapacity: metricNames = ["disk.used"]; supportedDetails = [.diskCapacity]
        case .networkFast: metricNames = ["network.download-rate", "network.upload-rate"]; supportedDetails = [.networkTraffic]
        case .networkDetail: metricNames = []; supportedDetails = [.networkInterface]
        case .processDetail: metricNames = []; supportedDetails = [.processes]
        case .sensors: metricNames = ["sensors.temperature", "sensors.fan-speed"]; supportedDetails = [.sensors]
        case .batteryCharge: metricNames = ["battery.charge"]; supportedDetails = [.batteryCharge]
        case .batteryHealth: metricNames = ["battery.cycles", "battery.health"]; supportedDetails = [.batteryHealth]
        }
        // Fixed Core catalogue identities describe the request contract, not native availability.
        supportedMetrics = Set(metricNames.map { name in
            guard let metric = MetricCatalog.standard.resolve(name) else {
                preconditionFailure("Missing fixed module metric: \(name)")
            }
            return metric
        })
    }

    func begin(_ request: AcquisitionRequest, completion: @escaping (SourceOutcome) -> Void) -> SourceStart {
        guard request.sampling.source == source else { return .refused(.wrongSource) }
        guard request.sampling.metrics.allSatisfy(supportedMetrics.contains) else { return .refused(.unsupportedMetrics) }
        guard let rich = RichAcquisitionRequest(source: source, acquisitionID: request.acquisitionID,
                                                generation: request.generation,
                                                metrics: Set(request.sampling.metrics), details: []) else {
            return .refused(.invalidRequest)
        }
        return family.start(rich) { outcome in
            if case .result(let result) = outcome { completion(.samples(result.samples)) }
            else { completion(outcome) }
            return true
        }
    }

    func beginResult(_ request: RichAcquisitionRequest, completion: @escaping (SourceOutcome) -> Bool) -> SourceStart {
        beginResult(request, invalidateFailures: false, completion: completion)
    }

    func waitUntilReleased() { family.waitUntilReleased() }

    func beginResult(_ request: RichAcquisitionRequest, invalidateFailures: Bool,
                     completion: @escaping (SourceOutcome) -> Bool) -> SourceStart {
        guard request.source == source else { return .refused(.wrongSource) }
        guard request.metrics.isSubset(of: supportedMetrics) else { return .refused(.unsupportedMetrics) }
        guard request.details.isSubset(of: supportedDetails) else { return .refused(.unsupportedDetails) }
        return family.start(request, invalidateFailures: invalidateFailures, completion: completion)
    }
}

// Core entry bridge; failure projection remains a separately gated checkpoint.
extension ModuleSourceSet {
    public var monitoringSources: [DetailedMonitoringSource] {
        bridgeSources.map { ModuleMonitoringBridge(platform: $0, clock: bridgeClock, wallClock: bridgeWallClock) }
    }
}
private final class ModuleMonitoringBridge: DetailedMonitoringSource {
    let platform: EntryOnlyModuleSource
    private let clock: () -> Double
    private let wallClock: () -> Date
    init(platform: EntryOnlyModuleSource, clock: @escaping () -> Double,
         wallClock: @escaping () -> Date) {
        self.platform = platform
        self.clock = clock
        self.wallClock = wallClock
    }
    var source: SourceID { platform.source }
    var supportedMetrics: Set<MetricID> { platform.supportedMetrics }
    var supportedDetails: Set<DetailKind> { platform.supportedDetails }
    var family: String {
        switch source {
        case .cpuFast, .processDetail: return "cpu"
        case .diskFast, .diskCapacity: return "disk"
        case .networkFast, .networkDetail: return "network"
        case .batteryCharge, .batteryHealth: return "battery"
        default: return source.rawValue
        }
    }
    func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
        guard let request = RichAcquisitionRequest(source: invocation.source,
                                                   acquisitionID: invocation.id,
                                                   generation: invocation.generation,
                                                   metrics: invocation.metrics, details: []) else { return nil }
        switch startResult(request, terminal: { result in
            terminal(result.samples)
            return true
        }) {
        case .started(let cancel): return cancel
        case .refused: return nil
        }
    }
    func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
        let receipt = platform.beginResult(request, invalidateFailures: true) { [self] outcome in
            switch outcome {
            case .result(let result):
                return terminal(result)
            case .failed, .cancelled, .samples:
                guard let result = ModuleFailureProjection.make(request: request, outcome: outcome,
                                                                 capturedAt: clock(), displayTime: wallClock()) else {
                    return false
                }
                return terminal(result)
            }
        }
        switch receipt {
        case .started(let handle):
            return .started(cancel: { handle.requestCancellation() })
        case .refused(let reason):
            switch reason {
            case .wrongSource: return .refused(.wrongSource)
            case .unsupportedMetrics: return .refused(.unsupportedMetrics)
            case .unsupportedDetails: return .refused(.unsupportedDetails)
            case .invalidRequest: return .refused(.invalidRequest)
            case .busy: return .refused(.busy)
            }
        }
    }
}

// Project only the requested fields, with the same capture metadata for the batch.
enum ModuleFailureProjection {
    static func make(request: RichAcquisitionRequest, outcome: SourceOutcome,
                     capturedAt: Double, displayTime: Date) -> MonitoringResult? {
        let reason: UnavailableReason
        switch outcome {
        case .failed(.readFailed), .failed(.invalidOutput), .samples: reason = .failed
        case .failed(.oversized): reason = .oversized
        case .cancelled: reason = .cancelled
        case .result: return nil
        }
        let fields: [(String, MetricUnit)]
        switch request.source {
        case .cpuFast: fields = [("cpu.usage", .percent)]
        case .gpuFast: fields = [("gpu.usage", .percent)]
        case .memoryFast: fields = [("memory.used", .bytes), ("memory.total", .bytes), ("memory.pressure", .percent)]
        case .diskFast: fields = [("disk.read-rate", .bytesPerSecond), ("disk.write-rate", .bytesPerSecond)]
        case .diskCapacity: fields = [("disk.used", .bytes)]
        case .networkFast: fields = [("network.download-rate", .bytesPerSecond), ("network.upload-rate", .bytesPerSecond)]
        case .networkDetail, .processDetail: fields = []
        case .sensors: fields = [("sensors.temperature", .celsius), ("sensors.fan-speed", .count)]
        case .batteryCharge: fields = [("battery.charge", .percent)]
        case .batteryHealth: fields = [("battery.cycles", .count), ("battery.health", .percent)]
        }
        var samples: [MetricSample] = []
        for (name, unit) in fields {
            guard let id = MetricCatalog.standard.resolve(name) else { return nil }
            guard request.metrics.contains(id) else { continue }
            guard let sample = MetricSample(id: id, unit: unit, state: .unavailable(reason),
                                            capturedAt: capturedAt, displayTime: displayTime) else { return nil }
            samples.append(sample)
        }
        guard Set(samples.map(\.id)) == request.metrics else { return nil }
        var details: [DetailSample] = []
        for kind in DetailKind.allCases where request.details.contains(kind) {
            guard let detail = DetailSample(kind: kind, state: .unavailable(reason),
                                            capturedAt: capturedAt, displayTime: displayTime,
                                            completeness: .complete) else { return nil }
            details.append(detail)
        }
        return MonitoringResult(samples: samples, details: details)
    }
}

/// Stable IORegistry identity, distinct from a transient iterator/service handle.
public struct ModuleDiskCounters: Equatable {
    public let identity: UInt64
    public let read: UInt64
    public let written: UInt64
    /// Cumulative operations (1.2 disk popover); nil when the driver leaves them out.
    public let readOps: UInt64?
    public let writeOps: UInt64?
    public init(identity: UInt64, read: UInt64, written: UInt64, readOps: UInt64? = nil, writeOps: UInt64? = nil) {
        self.identity = identity; self.read = read; self.written = written
        self.readOps = readOps; self.writeOps = writeOps
    }
}


// MARK: - Timer-free compatibility with the existing module background queues
public enum ModuleCategory: String, CaseIterable {
    case cpu, gpu, ram, disk, network, sensors, battery
}
public protocol ModuleDriving: AnyObject {
    func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery]
    func menuOpen(category: ModuleCategory) -> [MonitoringDelivery]
}

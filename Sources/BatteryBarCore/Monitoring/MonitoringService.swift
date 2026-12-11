import Foundation
public struct MonitoringInvocation: Equatable {
    public let id: UInt64
    public let generation: UInt64
    public let source: SourceID
    public let metrics: Set<MetricID>
}
/// Configuration identities/capabilities remain stable for the source lifetime.
public protocol MonitoringSource: AnyObject {
    var source: SourceID { get }
    var family: String { get }
    var supportedMetrics: Set<MetricID> { get }
    func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)?
}
public enum MonitoringReadRequest: Equatable { case queued, joined, deferred(until: Double), failed }
public enum MonitoringStatus: Equatable { case idle, reading, timedOut }
public struct MonitoringDiagnostics {
    public let pending: Int
    public let requests: Int
    public let mailbox: Int
    public let forceQueued: Bool
    public let status: MonitoringStatus
    public let nextDeadline: Double?
}
/// Caller drives drain from an injected timer. Each operation and terminal callback
/// enters one serial executor; UI consumers pull a bounded latest snapshot on main.
/// Stuck policy: ten monotonic seconds without terminal marks timedOut, retains the
/// physical slot, and refuses late publication. Only terminal releases ownership.
/// How soon a finished read wants the pulse back.
public enum MonitoringSettle: Equatable, Sendable {
    /// A first or forced read finished, a read ran past its own deadline, or a
    /// first or forced read of its family now waits.
    case prompt
    /// A periodic read of the same family is due and waited for this one.
    case familyDue
    /// Nothing waits on it; show its result in time.
    case ordinary
}

public final class MonitoringService {
    private final class Pending {
        let invocation: MonitoringInvocation
        var audience: Set<SubscriptionIdentity>
        var requestedDetails: Set<DetailKind>?
        let started: Double
        private var owner: MonitoringSource?
        private let leaseLock = NSLock()
        var cancel: (() -> Void)?
        var cancelled = false
        var timedOut = false
        /// A first or forced read: its result is wanted promptly.
        var prompt = false
        func releaseLease() {
            leaseLock.lock()
            let retained = (owner, cancel)
            owner = nil; cancel = nil
            leaseLock.unlock()
            withExtendedLifetime(retained) {}
        }
        init(_ invocation: MonitoringInvocation, audience: Set<SubscriptionIdentity>, started: Double, owner: MonitoringSource) {
            self.invocation = invocation; self.audience = audience; self.started = started; self.owner = owner
        }
    }
    /// Internal normalization preserves legacy requests validated by custom catalogs.
    private struct Demand {
        let identity: SubscriptionIdentity
        let source: SourceID
        let metrics: [MetricID]
        let details: Set<DetailKind>
        let effectiveInterval: Double
        init(_ request: SamplingRequest) {
            identity = request.identity; source = request.source; metrics = request.metrics
            details = []; effectiveInterval = request.effectiveInterval
        }
        init(_ demand: MonitoringDemand) {
            identity = demand.identity; source = demand.source; metrics = demand.metrics
            details = demand.details; effectiveInterval = demand.effectiveInterval
        }
    }
    private final class State {
        let source: MonitoringSource
        var demands: [SubscriptionIdentity: Demand] = [:]
        var generation: UInt64 = 0
        var lastStart: Double?
        var pending: Pending?
        var force = false
        var forceRevision: UInt64 = 0
        var frames: [SubscriptionIdentity: MonitoringDelivery] = [:]
        var latest: [MetricID: MetricSample] = [:]
        init(_ source: MonitoringSource) { self.source = source }
        var interval: Double? { demands.values.map(\.effectiveInterval).min() }
        var deadline: Double? {
            guard let lastStart, let interval else { return nil }
            let sum = lastStart + interval
            return sum.isFinite ? sum : Double.greatestFiniteMagnitude
        }
    }
    private let executor = DispatchQueue(label: "BatteryBarCore.Monitoring")
    private let key = DispatchSpecificKey<Bool>()
    private let clock: () -> Double
    private let invalidateBaseline: (SourceID) -> Void
    private let recordGap: (SourceID) -> Void
    private let settled: (MonitoringSettle) -> Void
    private var states: [SourceID: State] = [:]
    private var order: [SourceID] = []
    private var lastGranted: [String: SourceID] = [:]
    private var nextID: UInt64 = 0
    private var lastWake: UInt64?
    private var deliveries: [SubscriptionIdentity: [SourceID: MonitoringDelivery]] = [:]
    private var mailbox: [SubscriptionIdentity: [MetricID: MetricSample]] = [:]
    /// `settled` runs on the monitoring queue each time a read finishes.
    public init(sources: [MonitoringSource], clock: @escaping () -> Double, invalidateBaseline: @escaping (SourceID) -> Void = { _ in }, recordGap: @escaping (SourceID) -> Void = { _ in },
                settled: @escaping (MonitoringSettle) -> Void = { _ in }) {
        self.clock = clock; self.invalidateBaseline = invalidateBaseline; self.recordGap = recordGap; self.settled = settled
        executor.setSpecific(key: key, value: true)
        for source in sources.prefix(32) where states[source.source] == nil {
            states[source.source] = State(source); order.append(source.source)
        }
    }
    private func serial<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: key) == true { return body() }
        return executor.sync(execute: body)
    }
    @discardableResult public func register(_ request: SamplingRequest) -> Bool { serial {
        registerDemand(Demand(request))
    } }
    @discardableResult public func register(_ demand: MonitoringDemand) -> Bool { serial {
        guard let source = states[demand.source]?.source as? DetailedMonitoringSource,
              demand.details.isSubset(of: source.supportedDetails) else { return false }
        return registerDemand(Demand(demand))
    } }
    private func registerDemand(_ request: Demand) -> Bool {
        guard let state = states[request.source], request.metrics.allSatisfy(state.source.supportedMetrics.contains) else { return false }
        let requests = states.values.reduce(0) { $0 + $1.demands.count }
        guard state.demands[request.identity] != nil || requests < 256 else { return false }
        var active = Set<MetricID>()
        for other in states.values {
            for demand in other.demands.values where !(other === state && demand.identity == request.identity) { active.formUnion(demand.metrics) }
        }
        active.formUnion(request.metrics); guard active.count <= 128 else { return false }
        // A consumer name may have only one active incarnation for each source.
        guard !state.demands.keys.contains(where: { $0.consumer == request.identity.consumer && $0 != request.identity }) else { return false }
        state.demands[request.identity] = request
        pruneCaches()
        return true
    }
    public func requestRead(_ identity: SubscriptionIdentity, source: SourceID) -> MonitoringReadRequest { serial {
        let now = clock()
        guard now.isFinite, now >= 0, let state = states[source],
              let demand = state.demands[identity] else { return .failed }
        if let pending = state.pending {
            transitionTimeout(state, pending, now: now)
            guard state.demands[identity] != nil else { return .failed }
            if pending.invocation.generation == state.generation, !pending.cancelled {
                if pending.timedOut { return .failed }
                if Set(demand.metrics).isSubset(of: pending.invocation.metrics),
                   demand.details.isSubset(of: pending.requestedDetails ?? []) {
                    pending.audience.insert(identity)
                    return .joined
                }
            }
            return .queued
        }
        if !state.force, let deadline = state.deadline, now < deadline {
            return .deferred(until: deadline)
        }
        return .queued
    } }
    public func cancel(_ identity: SubscriptionIdentity, source: SourceID, preserveCadence: Bool = false) { serial {
        guard let state = states[source], let removed = state.demands.removeValue(forKey: identity) else { return }
        deliveries[identity]?.removeValue(forKey: source)
        if deliveries[identity]?.isEmpty == true { deliveries.removeValue(forKey: identity) }
        for metric in removed.metrics { mailbox[identity]?.removeValue(forKey: metric) }
        if mailbox[identity]?.isEmpty == true { mailbox.removeValue(forKey: identity) }
        pruneCaches()
        if state.demands.isEmpty {
            state.generation &+= 1; state.force = false; state.latest.removeAll(); state.frames.removeAll(); if !preserveCadence { state.lastStart = nil }
            invalidateBaseline(source)
            if let pending = state.pending, !pending.cancelled {
                pending.cancelled = true; pending.cancel?()
            }
        }
    } }
    private func pruneCaches() {
        var allowed: [SubscriptionIdentity: Set<MetricID>] = [:]
        for state in states.values {
            let ids = Set(state.demands.values.flatMap(\.metrics))
            state.latest = state.latest.filter { ids.contains($0.key) }
            for demand in state.demands.values { allowed[demand.identity, default: []].formUnion(demand.metrics) }
        }
        for state in states.values {
            for identity in Array(state.frames.keys) {
                guard let old = state.frames[identity] else { continue }
                let demand = state.demands[identity]
                let frame = MonitoringDelivery(source: old.source, acquisitionID: old.acquisitionID,
                    generation: old.generation, samples: old.samples.filter { demand?.metrics.contains($0.id) == true },
                    details: old.details.filter { demand?.details.contains($0.kind) == true })
                state.frames[identity] = frame
                if deliveries[identity]?[old.source] != nil {
                    deliveries[identity]?[old.source] = frame
                    if deliveries[identity]?.isEmpty == true { deliveries.removeValue(forKey: identity) }
                }
            }
        }
        for identity in Array(mailbox.keys) {
            mailbox[identity] = mailbox[identity]?.filter { allowed[identity]?.contains($0.key) == true }
            if mailbox[identity]?.isEmpty == true { mailbox.removeValue(forKey: identity) }
        }
    }
    public func refresh(_ source: SourceID) { serial {
        guard let state = states[source] else { return }
        guard !state.demands.isEmpty else { state.lastStart = nil; return }
        if !state.force { state.generation &+= 1; invalidateBaseline(source) }
        state.forceRevision &+= 1
        state.force = true
    } }
    /// Start a read at the next drain unless one is already running. Unlike
    /// `refresh`, it never discards a running read or its timeout.
    public func readSoon(_ source: SourceID) { serial {
        guard let state = states[source], !state.demands.isEmpty, state.pending == nil else { return }
        state.forceRevision &+= 1
        state.force = true
    } }
    public func wake(epoch: UInt64) { serial {
        guard lastWake == nil || epoch > lastWake! else { return }
        lastWake = epoch
        for id in order {
            guard let state = states[id] else { continue }
            state.lastStart = nil
            guard !state.demands.isEmpty else { continue }
            state.generation &+= 1; state.forceRevision &+= 1; state.force = true; state.latest.removeAll(); state.frames.removeAll()
            for demand in state.demands.values {
                deliveries[demand.identity]?.removeValue(forKey: id)
                if deliveries[demand.identity]?.isEmpty == true { deliveries.removeValue(forKey: demand.identity) }
                for metric in demand.metrics { mailbox[demand.identity]?.removeValue(forKey: metric) }
                if mailbox[demand.identity]?.isEmpty == true { mailbox.removeValue(forKey: demand.identity) }
            }
            invalidateBaseline(id); recordGap(id)
        }
    } }
    /// The earliest clock time at which `drain()` has work: a due read, a read's
    /// deadline or timeout, or a shown reading turning stale. Reads due within 0.25 s
    /// of the earliest are gathered into one wake, so reads due together start
    /// together. A member due now but waiting on its family's running read is left
    /// to `settled`.
    public func nextWake() -> Double? { serial {
        let now = clock(); guard now.isFinite, now >= 0 else { return nil }
        let busy = Set(states.values.filter { $0.pending != nil }.map(\.source.family))
        var reads: [Double] = [], others: [Double] = []
        for state in states.values {
            guard let interval = state.interval else { continue }
            if let pending = state.pending {
                if !pending.timedOut {
                    others.append(pending.started + 10)
                    if let deadline = state.deadline, deadline > now { reads.append(deadline) }
                }
            } else if state.lastStart == nil || state.force || (state.deadline ?? now) <= now {
                if !busy.contains(state.source.family) { reads.append(now) }
            } else if let deadline = state.deadline {
                reads.append(deadline)
            }
            // Drain marks a reading stale once it is more than twice the interval old.
            var captured = state.frames.values.filter { frame in
                frame.samples.contains { if case .available = $0.state { return true }; return false }
                    || frame.details.contains { if case .available = $0.state { return true }; return false }
            }.compactMap { $0.samples.first?.capturedAt ?? $0.details.first?.capturedAt }
            if !(state.source is DetailedMonitoringSource) {
                captured += state.latest.values.filter { if case .available = $0.state { return true }; return false }.map(\.capturedAt)
            }
            others += captured.filter(\.isFinite).map { ($0 + 2 * interval).nextUp }
        }
        guard let first = (reads + others).min() else { return nil }
        return max(first, reads.filter { $0 <= first + 0.25 }.max() ?? first)
    } }
    public func drain() { serial {
        let now = clock(); guard now.isFinite, now >= 0 else { return }
        for state in states.values {
            if let pending = state.pending { transitionTimeout(state, pending, now: now) }
            guard let interval = state.interval else { continue }
            // Legacy sources may emit metrics with independent capture times; keep
            // their numeric cache behavior even when no atomic frame can be formed.
            if !(state.source is DetailedMonitoringSource) {
                for (id, sample) in state.latest where now > sample.capturedAt && (now - sample.capturedAt) / 2 > interval {
                    let stale = sample.markingStale()
                    if stale != sample {
                        state.latest[id] = stale
                        for demand in state.demands.values where demand.metrics.contains(id) {
                            mailbox[demand.identity, default: [:]][id] = stale
                        }
                    }
                }
            }
            for (identity, frame) in state.frames {
                guard let captured = frame.samples.first?.capturedAt ?? frame.details.first?.capturedAt,
                      now > captured, (now - captured) / 2 > interval else { continue }
                let details = frame.details.map { detail -> DetailSample in
                    guard case .available(let value) = detail.state else { return detail }
                    return DetailSample(kind: detail.kind, state: .stale(value), capturedAt: detail.capturedAt,
                        displayTime: detail.displayTime, completeness: detail.completeness)!
                }
                guard let stale = MonitoringDelivery(source: frame.source, acquisitionID: frame.acquisitionID,
                    generation: frame.generation, samples: frame.samples.map { $0.markingStale() }, details: details),
                    stale != frame else { continue }
                state.frames[identity] = stale
                deliveries[identity, default: [:]][frame.source] = stale
                for sample in stale.samples { state.latest[sample.id] = sample }
            }
        }
        guard !order.isEmpty else { return }
        var scan: [Int] = []
        var families: Set<String> = []
        for id in order {
            guard let family = states[id]?.source.family, families.insert(family).inserted else { continue }
            let members = order.indices.filter { states[order[$0]]?.source.family == family }
            let previous = members.firstIndex { order[$0] == lastGranted[family] }
            let split = previous.map { $0 + 1 } ?? 0
            scan.append(contentsOf: members.dropFirst(split))
            scan.append(contentsOf: members.prefix(split))
        }
        // Each family rotates independently after a grant. Activity in an unrelated
        // family cannot reset its cursor or starve another due member.
        var attemptedFamilies: Set<String> = []
        for index in scan {
            guard let state = states[order[index]], !state.demands.isEmpty, state.pending == nil else { continue }
            guard !states.values.contains(where: { $0.source.family == state.source.family && $0.pending != nil }) else { continue }
            let due = state.lastStart == nil || state.force || (now > state.lastStart! && now >= (state.deadline ?? Double.greatestFiniteMagnitude))
            guard due else { continue }
            if state.source is DetailedMonitoringSource {
                guard attemptedFamilies.insert(state.source.family).inserted else { continue }
            }
            let forceRevision = state.forceRevision
            nextID &+= 1
            let metrics = Set(state.demands.values.flatMap(\.metrics))
            let invocation = MonitoringInvocation(id: nextID, generation: state.generation, source: state.source.source, metrics: metrics)
            let pending = Pending(invocation, audience: Set(state.demands.keys), started: now, owner: state.source)
            pending.prompt = state.lastStart == nil || state.force
            state.pending = pending
            // The callback holds a lease to this invocation's source until terminal,
            // even if the service is torn down. Weak State avoids retaining its registry.
            let cancel: (() -> Void)?
            if let source = state.source as? DetailedMonitoringSource {
                let details = Set(state.demands.values.flatMap(\.details))
                guard let request = RichAcquisitionRequest(source: invocation.source, acquisitionID: invocation.id,
                    generation: invocation.generation, metrics: metrics, details: details) else { continue }
                pending.requestedDetails = details
                switch source.startResult(request, terminal: { [weak self, weak state, pending] result in
                    guard let self, let state else { pending.releaseLease(); return false }
                    return self.serial { self.finishRich(state, pending, result) }
                }) {
                case .started(let cancellation):
                    cancel = cancellation
                    state.lastStart = now
                    if state.forceRevision == forceRevision { state.force = false }
                    lastGranted[state.source.family] = state.source.source
                case .refused:
                    if state.pending === pending { state.pending = nil }
                    pending.releaseLease()
                    continue
                }
            } else {
                state.force = false; state.lastStart = now
                lastGranted[state.source.family] = state.source.source
                cancel = state.source.start(invocation) { [weak self, weak state, pending] samples in
                    guard let self, let state else {
                        pending.releaseLease()
                        return
                    }
                    self.serial { self.finish(state, pending, samples) }
                }
            }
            if state.pending === pending {
                pending.cancel = cancel
                if pending.cancelled { cancel?() }
            }
        }
    } }
    private func finish(_ state: State, _ pending: Pending, _ samples: [MetricSample]) {
        // Identity is checked before any pending, deadline, generation or mailbox mutation.
        guard state.pending === pending else { return }
        transitionTimeout(state, pending, now: clock())
        // Failure observers can reenter and consume terminal ownership.
        guard state.pending === pending else { return }
        state.pending = nil; pending.releaseLease()
        defer { settle(state, pending) }
        guard pending.invocation.generation == state.generation, !pending.cancelled, !pending.timedOut, !state.demands.isEmpty else { return }
        guard samples.count <= 128,
              Set(samples.map(\.id)) == pending.invocation.metrics,
              Set(samples.map(\.id)).count == samples.count,
              samples.allSatisfy({ state.source.supportedMetrics.contains($0.id) }) else {
            publishFailure(state, pending, reason: samples.count > 128 ? .oversized : .failed, now: clock())
            return
        }
        for sample in samples {
            state.latest[sample.id] = sample
            for identity in pending.audience {
                guard let demand = state.demands[identity], demand.metrics.contains(sample.id) else { continue }
                mailbox[identity, default: [:]][sample.id] = sample
            }
        }
        publishRich(state, pending, samples: samples, details: [])
        // Retain only currently demanded metric caches after replacement/cancellation.
        let demanded = Set(state.demands.values.flatMap(\.metrics))
        state.latest = state.latest.filter { demanded.contains($0.key) }
    }
    private func finishRich(_ state: State, _ pending: Pending, _ result: MonitoringResult) -> Bool {
        guard state.pending === pending else { return false }
        transitionTimeout(state, pending, now: clock())
        guard state.pending === pending else { return false }
        state.pending = nil; pending.releaseLease()
        defer { settle(state, pending) }
        guard pending.invocation.generation == state.generation, !pending.cancelled,
              !pending.timedOut, pending.audience.contains(where: {
                  guard let demand = state.demands[$0] else { return false }
                  return !pending.invocation.metrics.isDisjoint(with: demand.metrics)
                      || !(pending.requestedDetails ?? []).isDisjoint(with: demand.details)
              }) else { return false }
        guard Set(result.samples.map(\.id)) == pending.invocation.metrics,
              Set(result.details.map(\.kind)) == pending.requestedDetails else {
            publishFailure(state, pending, reason: .failed, now: clock())
            return false
        }
        for sample in result.samples { state.latest[sample.id] = sample }
        publishRich(state, pending, samples: result.samples, details: result.details)
        return true
    }
    /// Tell the pulse a read finished, and how soon it is wanted back.
    private func settle(_ state: State, _ pending: Pending) {
        let now = clock()
        let overran = !state.demands.isEmpty && state.deadline.map { now >= $0 } == true
        let family = states.values.filter { $0 !== state && $0.source.family == state.source.family && $0.pending == nil && !$0.demands.isEmpty }
        if pending.prompt || overran || state.force || family.contains(where: { $0.lastStart == nil || $0.force }) {
            settled(.prompt)
        } else if family.contains(where: { $0.deadline.map { now >= $0 } == true }) {
            settled(.familyDue)
        } else {
            settled(.ordinary)
        }
    }
    private func publishRich(_ state: State, _ pending: Pending, samples: [MetricSample], details: [DetailSample]) {
        for identity in pending.audience {
            guard let demand = state.demands[identity],
                  let frame = MonitoringDelivery(source: pending.invocation.source,
                    acquisitionID: pending.invocation.id, generation: pending.invocation.generation,
                    samples: samples.filter { demand.metrics.contains($0.id) },
                    details: details.filter { demand.details.contains($0.kind) }) else { continue }
            state.frames[identity] = frame
            deliveries[identity, default: [:]][state.source.source] = frame
            for sample in frame.samples { mailbox[identity]?.removeValue(forKey: sample.id) }
            if mailbox[identity]?.isEmpty == true { mailbox.removeValue(forKey: identity) }
        }
    }
    private func transitionTimeout(_ state: State, _ pending: Pending, now: Double) {
        guard !pending.timedOut, now.isFinite, now >= pending.started,
              now - pending.started >= 10 else { return }
        pending.timedOut = true
        guard pending.invocation.generation == state.generation, !pending.cancelled, !state.demands.isEmpty else { return }
        publishFailure(state, pending, reason: .failed, now: now)
    }
    private func publishFailure(_ state: State, _ pending: Pending, reason: UnavailableReason, now: Double) {
        let capturedAt = now.isFinite && now >= 0 ? now : pending.started
        let displayTime = Date()
        var failureSamples: [MetricSample] = []
        for id in pending.invocation.metrics {
            // Keep canonical units on first-read failure as well as after success.
            let unit: MetricUnit
            switch id.rawValue {
            case "cpu.usage", "gpu.usage", "memory.pressure", "battery.charge", "battery.health": unit = .percent
            case "memory.used", "memory.total", "disk.used": unit = .bytes
            case "disk.read-rate", "disk.write-rate", "network.download-rate", "network.upload-rate": unit = .bytesPerSecond
            case "sensors.temperature", "battery.temperature": unit = .celsius
            case "battery.rated-power", "battery.live-power": unit = .watts
            case "battery.remaining-time": unit = .seconds
            default: unit = state.latest[id]?.unit ?? .count
            }
            guard let sample = MetricSample(id: id, unit: unit, state: .unavailable(reason), capturedAt: capturedAt, displayTime: displayTime) else { continue }
            failureSamples.append(sample)
            if state.demands.values.contains(where: { $0.metrics.contains(id) }) { state.latest[id] = sample }
            for identity in pending.audience {
                guard let demand = state.demands[identity], demand.metrics.contains(id) else { continue }
                if pending.requestedDetails == nil { mailbox[identity, default: [:]][id] = sample }
            }
        }
        if let requested = pending.requestedDetails {
            let details = requested.compactMap { DetailSample(kind: $0, state: .unavailable(reason),
                capturedAt: capturedAt, displayTime: displayTime, completeness: .complete) }
            publishRich(state, pending, samples: failureSamples, details: details)
        }
        invalidateBaseline(state.source.source); recordGap(state.source.source)
    }
    public func takeLatest(for identity: SubscriptionIdentity) -> [MetricSample]? { serial {
        let frames = deliveries.removeValue(forKey: identity)
        let legacy = mailbox.removeValue(forKey: identity)
        guard frames != nil || legacy != nil else { return nil }
        var samples = legacy ?? [:]
        for frame in frames?.values ?? Dictionary<SourceID, MonitoringDelivery>().values {
            for sample in frame.samples { samples[sample.id] = sample }
        }
        return samples.values.sorted { $0.id.rawValue < $1.id.rawValue }
    } }
    public func diagnostics(_ source: SourceID) -> MonitoringDiagnostics { serial {
        guard let state = states[source] else { return MonitoringDiagnostics(pending: 0, requests: 0, mailbox: Set(mailbox.keys).union(deliveries.keys).count, forceQueued: false, status: .idle, nextDeadline: nil) }
        return MonitoringDiagnostics(pending: state.pending == nil ? 0 : 1, requests: state.demands.count, mailbox: Set(mailbox.keys).union(deliveries.keys).count, forceQueued: state.force, status: state.pending.map { $0.timedOut ? .timedOut : .reading } ?? .idle, nextDeadline: state.deadline)
    } }
}

// Typed demand and acquisition request values.
public struct MonitoringDemand: Equatable {
    public let identity: SubscriptionIdentity
    public let source: SourceID
    public let metrics: [MetricID]
    public let details: Set<DetailKind>
    public let requestedInterval: Double
    public let effectiveInterval: Double
    public init?(identity: SubscriptionIdentity, source: SourceID, metrics: [MetricID], details: Set<DetailKind>, requestedInterval: Double) {
        guard metrics.count <= 128, !metrics.isEmpty || !details.isEmpty,
              let effective = SourceCapability.forSource(source).effectiveInterval(requested: requestedInterval),
              metrics.allSatisfy({ Self.metricNames(for: source).contains($0.rawValue) && MetricCatalog.standard.resolve($0.rawValue) == $0 }),
              details.isSubset(of: Self.detailKinds(for: source)) else { return nil }
        var seen: Set<MetricID> = []
        self.identity = identity; self.source = source
        self.metrics = metrics.filter { seen.insert($0).inserted }
        self.details = details; self.requestedInterval = requestedInterval
        self.effectiveInterval = effective
    }
}
public struct RichAcquisitionRequest: Equatable {
    public let source: SourceID
    public let acquisitionID: UInt64
    public let generation: UInt64
    public let metrics: Set<MetricID>
    public let details: Set<DetailKind>
    public init?(source: SourceID, acquisitionID: UInt64, generation: UInt64, metrics: Set<MetricID>, details: Set<DetailKind>) {
        guard metrics.count <= 128, details.count <= 10, !metrics.isEmpty || !details.isEmpty else { return nil }
        self.source = source; self.acquisitionID = acquisitionID; self.generation = generation
        self.metrics = metrics; self.details = details
    }
}
public enum MonitoringRefusal: Equatable { case wrongSource, unsupportedMetrics, unsupportedDetails, invalidRequest, busy }
public enum MonitoringStart { case started(cancel: (() -> Void)?), refused(MonitoringRefusal) }
public protocol DetailedMonitoringSource: MonitoringSource {
    var supportedDetails: Set<DetailKind> { get }
    func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart
}

private extension MonitoringDemand {
    static func metricNames(for source: SourceID) -> Set<String> {
        switch source {
        case .cpuFast: return ["cpu.usage"]
        case .gpuFast: return ["gpu.usage"]
        case .memoryFast: return ["memory.used", "memory.total", "memory.pressure"]
        case .diskFast: return ["disk.read-rate", "disk.write-rate"]
        case .diskCapacity: return ["disk.used"]
        case .networkFast: return ["network.download-rate", "network.upload-rate"]
        case .networkDetail: return []
        case .processDetail: return []
        case .sensors: return ["sensors.temperature", "sensors.fan-speed"]
        case .batteryCharge: return ["battery.charge"]
        case .batteryHealth: return ["battery.cycles", "battery.health"]
        }
    }
    static func detailKinds(for source: SourceID) -> Set<DetailKind> {
        switch source {
        case .cpuFast: return [.cpu]
        case .gpuFast: return [.gpu]
        case .memoryFast: return [.memory]
        case .diskFast: return [.diskActivity]
        case .diskCapacity: return [.diskCapacity]
        case .networkFast: return [.networkTraffic]
        case .networkDetail: return [.networkInterface]
        case .processDetail: return [.processes]
        case .sensors: return [.sensors]
        case .batteryCharge: return [.batteryCharge]
        case .batteryHealth: return [.batteryHealth]
        }
    }
}


// Rich and numeric pulls consume the same source frames.
extension MonitoringService {
    public func takeLatestDelivery(for identity: SubscriptionIdentity) -> [MonitoringDelivery]? { serial {
        let frames = deliveries.removeValue(forKey: identity)
        mailbox.removeValue(forKey: identity)
        return frames?.values.sorted { $0.source.rawValue < $1.source.rawValue }
    } }
}

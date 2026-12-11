/// Logical source identity; these definitions start no acquisition or platform services.
public enum SourceID: String, CaseIterable {
    case cpuFast = "cpu.fast", gpuFast = "gpu.fast", memoryFast = "memory.fast", diskFast = "disk.fast"
    case networkFast = "network.fast", sensors = "sensors", batteryCharge = "battery.charge"
    case batteryHealth = "battery.health", diskCapacity = "disk.capacity", networkDetail = "network.detail", processDetail = "process.detail"
}

/// Initial conservative cadence policy from the reviewed foundation design.
/// A definition does not assert device support or a measured acquisition duration.
public struct SourceCapability: Equatable {
    public let source: SourceID
    public let minimumInterval: Double
    public let onDemandOnly: Bool

    private init(source: SourceID, minimumInterval: Double, onDemandOnly: Bool) {
        self.source = source
        self.minimumInterval = minimumInterval
        self.onDemandOnly = onDemandOnly
    }

    public static func forSource(_ source: SourceID) -> SourceCapability {
        let minimum: Double
        switch source {
        case .cpuFast, .gpuFast, .memoryFast, .diskFast: minimum = 2
        case .networkFast: minimum = 1
        case .sensors: minimum = 5
        // Issue #429: the list runs /bin/ps, the costliest read (about 1 % of a core at 5 s), so every 10 s.
        case .processDetail: minimum = 10
        case .batteryCharge, .diskCapacity: minimum = 30
        // Once a day, as the UI says: each read launches system_profiler. Launch, wake
        // and a manual refresh still read at once.
        case .batteryHealth: minimum = 86_400
        case .networkDetail: minimum = 10
        }
        return SourceCapability(source: source, minimumInterval: minimum, onDemandOnly: source == .processDetail)
    }

    public func effectiveInterval(requested: Double) -> Double? {
        guard requested.isFinite, requested > 0 else { return nil }
        return max(requested, minimumInterval)
    }
}

/// Caller-injected logical cancellation identity; no clock, randomness or cancel effect.
public struct SubscriptionIdentity: Hashable {
    public let consumer: String
    public let incarnation: UInt64

    public init?(consumer: String, incarnation: UInt64) {
        let bytes = consumer.utf8
        guard !bytes.isEmpty, bytes.count <= 64,
              bytes.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) ||
                  (48...57).contains(byte) || byte == 45 || byte == 46 || byte == 95
              }) else { return nil }
        self.consumer = consumer
        self.incarnation = incarnation
    }
}

public struct SamplingRequest: Equatable {
    public let identity: SubscriptionIdentity
    public let source: SourceID
    public let metrics: [MetricID]
    public let requestedInterval: Double
    public let effectiveInterval: Double

    public init?(identity: SubscriptionIdentity, source: SourceID, metrics: [MetricID], requestedInterval: Double, catalog: MetricCatalog = .standard) {
        // Bound input work before deduplication. No subscription state is mutated here.
        guard !metrics.isEmpty, metrics.count <= 128,
              metrics.allSatisfy({ catalog.resolve($0.rawValue) == $0 }),
              let effective = SourceCapability.forSource(source).effectiveInterval(requested: requestedInterval) else { return nil }
        var seen: Set<MetricID> = []
        var unique: [MetricID] = []
        for metric in metrics where seen.insert(metric).inserted { unique.append(metric) }
        self.identity = identity
        self.source = source
        self.metrics = unique
        self.requestedInterval = requestedInterval
        self.effectiveInterval = effective
    }
}

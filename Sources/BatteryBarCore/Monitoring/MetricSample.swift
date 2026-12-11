import Foundation

enum CoreTargetAnchor {}

/// Stable catalogue identity, independent of display labels and source availability.
public struct MetricID: Hashable {
    public let rawValue: String
    fileprivate init(rawValue: String) { self.rawValue = rawValue }
}

/// Immutable definitions owned by Core. Construction is internal so display consumers
/// can resolve known identities but cannot manufacture them from external names.
public struct MetricCatalog {
    public let allIDs: [MetricID]
    private let lookup: [String: MetricID]

    init?(rawValues: [String]) {
        guard !rawValues.isEmpty, rawValues.count <= 256,
              rawValues.allSatisfy(Self.isCanonicalName),
              Set(rawValues).count == rawValues.count else { return nil }
        allIDs = rawValues.map { MetricID(rawValue: $0) }
        lookup = Dictionary(uniqueKeysWithValues: allIDs.map { ($0.rawValue, $0) })
    }

    private static func isCanonicalName(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count <= 64 else { return false }
        return bytes.allSatisfy { byte in
            (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 46
        }
    }

    // Definitions are not evidence that a device supports these readings.
    public static let standard: MetricCatalog = {
        let names = [
            "cpu.usage", "gpu.usage", "memory.used", "memory.total", "memory.pressure",
            "disk.used", "disk.read-rate", "disk.write-rate",
            "network.download-rate", "network.upload-rate",
            "sensors.temperature", "sensors.fan-speed",
            "battery.charge", "battery.health", "battery.cycles", "battery.temperature",
            "battery.rated-power", "battery.live-power", "battery.remaining-time",
        ]
        // This assertion concerns fixed developer-authored definitions, never input data.
        guard let catalog = MetricCatalog(rawValues: names) else {
            preconditionFailure("Invalid Core metric catalogue")
        }
        return catalog
    }()

    public func resolve(_ rawValue: String) -> MetricID? {
        guard Self.isCanonicalName(rawValue) else { return nil }
        return lookup[rawValue]
    }
}

/// A bounded value collection, not a scheduler or subscription registry.
public struct ActiveMetricIDs {
    public let catalog: MetricCatalog
    public private(set) var ids: Set<MetricID> = []

    public init(catalog: MetricCatalog = .standard) { self.catalog = catalog }

    @discardableResult public mutating func admit(_ id: MetricID) -> Bool {
        guard catalog.resolve(id.rawValue) == id else { return false }
        if ids.contains(id) { return true }
        guard ids.count < 128 else { return false }
        ids.insert(id)
        return true
    }

    public mutating func remove(_ id: MetricID) { ids.remove(id) }
}

/// Numeric payloads cannot represent NaN or infinity; both signed zeros are valid.
public struct FiniteNumber: Equatable {
    public let value: Double
    public init?(_ value: Double) {
        guard value.isFinite else { return nil }
        self.value = value
    }
}

public enum MetricUnit: Equatable {
    case percent, bytes, bytesPerSecond, celsius, count, watts, seconds
}

public enum UnavailableReason: Equatable {
    case unsupported, noBattery, baselineRequired, nonFinite, missingSource, failed, cancelled, oversized
}

/// Value presence follows the state, so unavailable and measuring cannot fabricate zero.
public enum SampleState: Equatable {
    case measuring
    case available(FiniteNumber)
    case unavailable(UnavailableReason)
    case stale(FiniteNumber)
}

public struct MetricSample: Equatable {
    public let id: MetricID
    public let unit: MetricUnit
    public let state: SampleState
    public let capturedAt: Double
    public let displayTime: Date

    public init?(id: MetricID, unit: MetricUnit, state: SampleState, capturedAt: Double, displayTime: Date) {
        guard capturedAt.isFinite, capturedAt >= 0,
              displayTime.timeIntervalSince1970.isFinite else { return nil }
        self.id = id
        self.unit = unit
        self.state = state
        self.capturedAt = capturedAt
        self.displayTime = displayTime
    }

    public func markingStale() -> MetricSample {
        guard case .available(let value) = state else { return self }
        return MetricSample(staleOf: self, value: value)
    }

    private init(staleOf original: MetricSample, value: FiniteNumber) {
        id = original.id
        unit = original.unit
        state = .stale(value)
        capturedAt = original.capturedAt
        displayTime = original.displayTime
    }
}

// Typed detail validation is independent of native parsing and rich scheduling.
private enum DetailValidation {
    static func label(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.unicodeScalars.count <= 256 && value.utf8.count <= 1024
    }
    static func percent(_ value: FiniteNumber?) -> Bool {
        value.map { (0...100).contains($0.value) } ?? true
    }
}
public enum DetailKind: String, CaseIterable { case cpu, gpu, memory, diskCapacity, networkTraffic, networkInterface, sensors, batteryCharge, batteryHealth, processes, diskActivity }
public enum DetailState<Value: Equatable>: Equatable { case measuring, available(Value), unavailable(UnavailableReason), stale(Value) }
public enum DetailCompleteness: Equatable { case complete, partial }
public enum BatteryPresence: Equatable { case present, absent, unknown }
public enum HIDCapability: Equatable { case available, unavailable }
public enum CounterCoverage: Equatable { case complete, unavailable }
public struct CPULevel: Equatable {
    public let name: String
    public let cpuIndices: [UInt32]
    public let busyPercent: FiniteNumber?
    /// Each core's busy %, in `cpuIndices` order; empty when not measured (1.2 CPU popover).
    public let coreBusyPercents: [FiniteNumber?]
    public init?(name: String, cpuIndices: [UInt32], busyPercent: FiniteNumber?, coreBusyPercents: [FiniteNumber?] = []) {
        guard DetailValidation.label(name), cpuIndices.count <= 1024, DetailValidation.percent(busyPercent),
              coreBusyPercents.isEmpty || coreBusyPercents.count == cpuIndices.count,
              coreBusyPercents.allSatisfy({ DetailValidation.percent($0) }) else { return nil }
        self.name = name
        self.cpuIndices = cpuIndices
        self.busyPercent = busyPercent
        self.coreBusyPercents = coreBusyPercents
    }
}
public struct CPUDetail: Equatable {
    public let userPercent: FiniteNumber
    public let systemPercent: FiniteNumber
    public let idlePercent: FiniteNumber
    public let loadAverages: [FiniteNumber?]
    public let topologyVerified: Bool
    public let levels: [CPULevel]
    public init?(userPercent: FiniteNumber, systemPercent: FiniteNumber, idlePercent: FiniteNumber, loadAverages: [FiniteNumber?], topologyVerified: Bool, levels: [CPULevel]) {
        guard [userPercent, systemPercent, idlePercent].allSatisfy({ DetailValidation.percent($0) }), loadAverages.count == 3, loadAverages.allSatisfy({ $0.map { $0.value >= 0 } ?? true }), levels.count <= 8, levels.reduce(0, { $0 + $1.cpuIndices.count }) <= 1024 else { return nil }
        self.userPercent = userPercent
        self.systemPercent = systemPercent
        self.idlePercent = idlePercent
        self.loadAverages = loadAverages
        self.topologyVerified = topologyVerified
        self.levels = levels
    }
}
public struct GPUDetail: Equatable {
    public let model: String?
    public let cores: UInt32?
    public let devicePercent: FiniteNumber?
    public let rendererPercent: FiniteNumber?
    public let tilerPercent: FiniteNumber?
    public let memoryBytes: UInt64?
    public init?(model: String?, cores: UInt32?, devicePercent: FiniteNumber?, rendererPercent: FiniteNumber?, tilerPercent: FiniteNumber?, memoryBytes: UInt64?) {
        guard DetailValidation.label(model), cores.map({ $0 > 0 }) ?? true, [devicePercent, rendererPercent, tilerPercent].allSatisfy(DetailValidation.percent) else { return nil }
        self.model = model
        self.cores = cores
        self.devicePercent = devicePercent
        self.rendererPercent = rendererPercent
        self.tilerPercent = tilerPercent
        self.memoryBytes = memoryBytes
    }
}
public struct MemorySwap: Equatable {
    public let used: UInt64
    public let total: UInt64
    public init?(used: UInt64, total: UInt64) {
        guard used <= total else { return nil }
        self.used = used
        self.total = total
    }
}
public struct MemoryDetail: Equatable {
    public let total: UInt64
    public let app: UInt64
    public let wired: UInt64
    public let compressed: UInt64
    public let cached: UInt64
    public let used: UInt64
    public let swap: MemorySwap?
    public let pressureLevel: Int32?
    public let freePercent: FiniteNumber?
    public init?(total: UInt64, app: UInt64, wired: UInt64, compressed: UInt64, cached: UInt64, used: UInt64, swap: MemorySwap?, pressureLevel: Int32?, freePercent: FiniteNumber?) {
        let (appAndWired, firstOverflow) = app.addingReportingOverflow(wired)
        let (sum, secondOverflow) = appAndWired.addingReportingOverflow(compressed)
        guard total > 0, !firstOverflow, !secondOverflow, sum == used, DetailValidation.percent(freePercent) else { return nil }
        self.total = total
        self.app = app
        self.wired = wired
        self.compressed = compressed
        self.cached = cached
        self.used = used
        self.swap = swap
        self.pressureLevel = pressureLevel
        self.freePercent = freePercent
    }
}
public struct DiskCapacityDetail: Equatable {
    public let used: UInt64
    public let total: UInt64
    public let free: UInt64
    /// The startup volume's name as Finder shows it (1.2 disk popover); nil when macOS gives none.
    public let volumeName: String?
    public init?(used: UInt64, total: UInt64, free: UInt64, volumeName: String? = nil) {
        let (sum, overflow) = used.addingReportingOverflow(free)
        guard total > 0, !overflow, sum == total, DetailValidation.label(volumeName) else { return nil }
        self.used = used
        self.total = total
        self.free = free
        self.volumeName = volumeName
    }
}
/// Disk operations per second and the drives' cumulative error and retry counters (1.2 disk popover).
/// Operations need two reads, so they are nil on the first read and after a counter reset.
/// A counter is nil when any drive leaves it out: unknown, never zero.
public struct DiskActivityDetail: Equatable {
    public let readOps: FiniteNumber?
    public let writeOps: FiniteNumber?
    public let readErrors: UInt64?
    public let writeErrors: UInt64?
    public let readRetries: UInt64?
    public let writeRetries: UInt64?
    public init?(readOps: FiniteNumber?, writeOps: FiniteNumber?, readErrors: UInt64?, writeErrors: UInt64?,
                 readRetries: UInt64?, writeRetries: UInt64?) {
        guard [readOps, writeOps].allSatisfy({ $0.map { $0.value >= 0 } ?? true }) else { return nil }
        self.readOps = readOps
        self.writeOps = writeOps
        self.readErrors = readErrors
        self.writeErrors = writeErrors
        self.readRetries = readRetries
        self.writeRetries = writeRetries
    }
}
public struct NetworkTrafficDetail: Equatable {
    public let downRate: FiniteNumber?
    public let upRate: FiniteNumber?
    public let totalIn: UInt64?
    public let totalOut: UInt64?
    public let coverage: CounterCoverage
    public init?(downRate: FiniteNumber?, upRate: FiniteNumber?, totalIn: UInt64?, totalOut: UInt64?, coverage: CounterCoverage) {
        guard [downRate, upRate].allSatisfy({ $0.map { $0.value >= 0 } ?? true }) else { return nil }
        self.downRate = downRate
        self.upRate = upRate
        self.totalIn = totalIn
        self.totalOut = totalOut
        self.coverage = coverage
    }
}
/// What kind of link the primary interface is, as SystemConfiguration names its type.
public enum NetworkConnectionKind: String, Equatable { case wifi, ethernet, other }
public struct NetworkInterfaceDetail: Equatable {
    public let bsdName: String?
    public let displayName: String?
    public let ipv4: String?
    /// The default gateway's address (1.2 network popover); nil when macOS reports none.
    public let router: String?
    /// The primary interface's kind (Issue #439); nil when no interface matches it.
    public let kind: NetworkConnectionKind?
    public init?(bsdName: String?, displayName: String?, ipv4: String?, router: String? = nil,
                 kind: NetworkConnectionKind? = nil) {
        guard [bsdName, displayName, ipv4, router].allSatisfy(DetailValidation.label) else { return nil }
        self.bsdName = bsdName
        self.displayName = displayName
        self.ipv4 = ipv4
        self.router = router
        self.kind = kind
    }
}
public struct FanRecord: Equatable {
    public let rpm: FiniteNumber
    public let maximum: FiniteNumber?
    public init?(rpm: FiniteNumber, maximum: FiniteNumber?) {
        guard (0...100000).contains(rpm.value), maximum.map({ (0...100000).contains($0.value) }) ?? true else { return nil }
        self.rpm = rpm
        self.maximum = maximum
    }
}
public struct SensorsDetail: Equatable {
    public let hidCapability: HIDCapability
    public let cpuMaximum: FiniteNumber?
    public let cpuAverage: FiniteNumber?
    public let ssd: FiniteNumber?
    public let battery: FiniteNumber?
    public let fans: [FanRecord]
    public init?(hidCapability: HIDCapability, cpuMaximum: FiniteNumber?, cpuAverage: FiniteNumber?, ssd: FiniteNumber?, battery: FiniteNumber?, fans: [FanRecord]) {
        guard fans.count <= 9, [cpuMaximum, cpuAverage, ssd, battery].allSatisfy({ $0.map { $0.value > -40 && $0.value < 150 } ?? true }) else { return nil }
        self.hidCapability = hidCapability
        self.cpuMaximum = cpuMaximum
        self.cpuAverage = cpuAverage
        self.ssd = ssd
        self.battery = battery
        self.fans = fans
    }
}
/// Where the Mac draws power from, as macOS reports it.
public enum PowerSourceState: Equatable { case adapter, battery }
/// macOS's own remaining-time estimate; `minutes == nil` means macOS is still calculating.
public struct BatteryTimeEstimate: Equatable {
    public enum Direction: Equatable { case untilEmpty, untilFull }
    public let direction: Direction
    public let minutes: UInt32?
    /// An estimate is 1 minute to 100 hours; anything else is not believable.
    public init?(direction: Direction, minutes: UInt32?) {
        guard minutes.map({ (1...6_000).contains($0) }) ?? true else { return nil }
        self.direction = direction
        self.minutes = minutes
    }
}
public struct BatteryChargeDetail: Equatable {
    public let presence: BatteryPresence
    public let chargePercent: FiniteNumber?
    public let charging: Bool?
    public let powerSource: PowerSourceState?
    public let timeRemaining: BatteryTimeEstimate?
    /// The connected charger's rated power.
    public let adapterWatts: UInt32?
    /// Measured power now: positive into the battery, negative out of it.
    public let livePowerWatts: FiniteNumber?
    /// The charge left and the charge a full battery holds now, in mAh.
    public let remainingCapacityMilliampHours: UInt32?
    public let fullChargeCapacityMilliampHours: UInt32?
    public let voltageMillivolts: UInt32?
    /// Battery current: positive into the battery, negative out of it, as live power.
    public let currentMilliamps: Int32?
    /// What the whole Mac draws, as macOS reports it.
    public let systemPowerMilliwatts: UInt32?
    /// The connected charger's voltage and current, read only while it powers the Mac.
    public let adapterVoltageMillivolts: UInt32?
    public let adapterCurrentMilliamps: UInt32?
    /// Charger ratings are 1–1000 W and live power within ±1000 W; a Mac without a
    /// battery has no battery estimate, battery power or other battery and charger detail,
    /// though it may report its charger's rating.
    public init?(presence: BatteryPresence, chargePercent: FiniteNumber?, charging: Bool?,
                 powerSource: PowerSourceState? = nil, timeRemaining: BatteryTimeEstimate? = nil,
                 adapterWatts: UInt32? = nil, livePowerWatts: FiniteNumber? = nil,
                 remainingCapacityMilliampHours: UInt32? = nil, fullChargeCapacityMilliampHours: UInt32? = nil,
                 voltageMillivolts: UInt32? = nil, currentMilliamps: Int32? = nil, systemPowerMilliwatts: UInt32? = nil,
                 adapterVoltageMillivolts: UInt32? = nil, adapterCurrentMilliamps: UInt32? = nil) {
        guard DetailValidation.percent(chargePercent), chargePercent.map({ $0.value.rounded() == $0.value }) ?? true,
              adapterWatts.map({ (1...1_000).contains($0) }) ?? true,
              livePowerWatts.map({ abs($0.value) <= 1_000 }) ?? true,
              remainingCapacityMilliampHours.map({ $0 <= 1_000_000 }) ?? true,
              fullChargeCapacityMilliampHours.map({ (1...1_000_000).contains($0) }) ?? true,
              voltageMillivolts.map({ (1...100_000).contains($0) }) ?? true,
              currentMilliamps.map({ (-100_000...100_000).contains($0) }) ?? true,
              systemPowerMilliwatts.map({ $0 <= 1_000_000 }) ?? true,
              adapterVoltageMillivolts.map({ (1...100_000).contains($0) }) ?? true,
              adapterCurrentMilliamps.map({ (1...100_000).contains($0) }) ?? true,
              presence != .absent || (timeRemaining == nil && livePowerWatts == nil && remainingCapacityMilliampHours == nil
                && fullChargeCapacityMilliampHours == nil && voltageMillivolts == nil && currentMilliamps == nil
                && systemPowerMilliwatts == nil && adapterVoltageMillivolts == nil && adapterCurrentMilliamps == nil) else { return nil }
        self.presence = presence
        self.chargePercent = chargePercent
        self.charging = charging
        self.powerSource = powerSource
        self.timeRemaining = timeRemaining
        self.adapterWatts = adapterWatts
        self.livePowerWatts = livePowerWatts
        self.remainingCapacityMilliampHours = remainingCapacityMilliampHours
        self.fullChargeCapacityMilliampHours = fullChargeCapacityMilliampHours
        self.voltageMillivolts = voltageMillivolts
        self.currentMilliamps = currentMilliamps
        self.systemPowerMilliwatts = systemPowerMilliwatts
        self.adapterVoltageMillivolts = adapterVoltageMillivolts
        self.adapterCurrentMilliamps = adapterCurrentMilliamps
    }
}
/// Validation shared by native acquisition and capacity presentation. This is not Apple's health figure.
public enum BatteryCapacityEstimate {
    private static let belowDisplayPrecision = "<0.01%"

    /// Accepts a finite raw percentage in (0, 200], without clamping.
    public static func percent(_ value: Double) -> FiniteNumber? {
        guard value > 0, value <= 200 else { return nil }
        return FiniteNumber(value)
    }

    /// Accepts ASCII decimal text with an optional percent sign, without sanitizing malformed input.
    public static func percent(from text: String) -> FiniteNumber? {
        guard !text.isEmpty, text.utf8.count <= 256 else { return nil }
        let digits = text.hasSuffix("%") ? text.dropLast() : text[...]
        let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }), let value = Double(digits) else { return nil }
        return percent(value)
    }

    /// Formats a valid estimate with at most two decimals, without rounding its sampled value.
    public static func displayText(for value: Double) -> String? {
        guard percent(value) != nil else { return nil }
        guard value >= 0.01 else { return belowDisplayPrecision }
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "%"
    }

    /// Preserves valid primary text and accepts the generated display-only threshold.
    /// The threshold is never accepted by the numeric acquisition parser.
    public static func validatedDisplayText(_ text: String) -> String? {
        if text == belowDisplayPrecision { return text }
        guard percent(from: text) != nil else { return nil }
        return text.hasSuffix("%") ? text : text + "%"
    }
}

/// Where the capacity figure came from: Apple's own figure, or ours worked out from the battery's capacities.
public enum CapacitySource: Equatable { case macOS, estimate }
public struct BatteryHealthDetail: Equatable {
    public let presence: BatteryPresence
    public let cycles: UInt32?
    public let rawCondition: String?
    public let rawMaximumCapacity: String?
    /// Set exactly when there is a figure; a figure without a source, or a source without one, is rejected.
    public let capacitySource: CapacitySource?
    public let designCapacityMilliampHours: UInt32?
    /// Validated capacity text, shared by the menu and Battery/Overview pages.
    public var capacityEstimateText: String? {
        guard presence == .present, let rawMaximumCapacity else { return nil }
        return BatteryCapacityEstimate.validatedDisplayText(rawMaximumCapacity)
    }
    public init?(presence: BatteryPresence, cycles: UInt32?, rawCondition: String?, rawMaximumCapacity: String?,
                 capacitySource: CapacitySource? = nil, designCapacityMilliampHours: UInt32? = nil) {
        guard cycles.map({ $0 <= 100000 }) ?? true, DetailValidation.label(rawCondition), DetailValidation.label(rawMaximumCapacity),
              (capacitySource == nil) == (rawMaximumCapacity == nil),
              designCapacityMilliampHours.map({ (1...1_000_000).contains($0) }) ?? true else { return nil }
        self.presence = presence
        self.cycles = cycles
        self.rawCondition = rawCondition
        self.rawMaximumCapacity = rawMaximumCapacity
        self.capacitySource = capacitySource
        self.designCapacityMilliampHours = designCapacityMilliampHours
    }
}
public struct ProcessRecord: Equatable {
    public let rawExecutableName: String
    public let cpuPercent: FiniteNumber
    /// Resident bytes, or nil for a CPU-only receipt. Zero is a valid reading.
    public let rssBytes: UInt64?
    /// The process id ps reported, so a popover trail follows one process (1.2); nil without one.
    public let pid: Int32?
    /// The row this record stands for (B7): an app's bundle path, "system:<id>" or "process:…"; nil from older callers.
    public let groupKey: String?
    public let kind: ProcessKind?
    /// How many processes the record sums; at least one.
    public let processCount: Int
    public init?(rawExecutableName: String, cpuPercent: FiniteNumber, rssBytes: UInt64? = nil, pid: Int32? = nil,
                 groupKey: String? = nil, kind: ProcessKind? = nil, processCount: Int = 1) {
        guard DetailValidation.label(rawExecutableName), cpuPercent.value >= 0, processCount >= 1,
              groupKey.map({ !$0.isEmpty && $0.utf8.count <= ProcessGrouping.keyBytes }) ?? true else { return nil }
        self.pid = pid
        self.groupKey = groupKey
        self.kind = kind
        self.processCount = processCount
        self.rawExecutableName = rawExecutableName
        self.cpuPercent = cpuPercent
        self.rssBytes = rssBytes
    }
}
public struct ProcessDetail: Equatable {
    /// CPU ranking, independent of the resident-memory ranking.
    public let records: [ProcessRecord]
    /// At most five records with known RSS, ordered by descending resident bytes.
    public let memoryRecords: [ProcessRecord]
    public init?(records: [ProcessRecord], memoryRecords: [ProcessRecord] = []) {
        guard records.count <= 5, memoryRecords.count <= 5,
              memoryRecords.allSatisfy({ $0.rssBytes != nil }) else { return nil }
        self.records = records
        // Input order breaks ties, preserving separate processes with equal names.
        self.memoryRecords = memoryRecords.enumerated().sorted {
            let left = $0.element.rssBytes!, right = $1.element.rssBytes!
            return left == right ? $0.offset < $1.offset : left > right
        }.map(\.element)
    }
}
public struct DetailSample: Equatable {
    public let kind: DetailKind
    public let state: DetailState<ModuleDetail>
    public let capturedAt: Double
    public let displayTime: Date
    public let completeness: DetailCompleteness
    public init?(kind: DetailKind, state: DetailState<ModuleDetail>, capturedAt: Double, displayTime: Date, completeness: DetailCompleteness) {
        guard capturedAt.isFinite, capturedAt >= 0, displayTime.timeIntervalSince1970.isFinite else { return nil }
        switch state {
        case .available(let payload), .stale(let payload):
            guard payload.kind == kind else { return nil }
        case .measuring, .unavailable: break
        }
        self.kind = kind
        self.state = state
        self.capturedAt = capturedAt
        self.displayTime = displayTime
        self.completeness = completeness
    }
}
public struct MonitoringResult: Equatable {
    public let samples: [MetricSample]
    public let details: [DetailSample]
    public init?(samples: [MetricSample], details: [DetailSample]) {
        guard !samples.isEmpty || !details.isEmpty, samples.count <= 128, details.count <= 10,
              Set(samples.map(\.id)).count == samples.count, Set(details.map(\.kind)).count == details.count else { return nil }
        let capturedAt = samples.first?.capturedAt ?? details[0].capturedAt
        let displayTime = samples.first?.displayTime ?? details[0].displayTime
        guard samples.allSatisfy({ $0.capturedAt == capturedAt && $0.displayTime == displayTime }),
              details.allSatisfy({ $0.capturedAt == capturedAt && $0.displayTime == displayTime }),
              let bytes = MonitoringBatchCodec.encode(samples: samples, details: details),
              bytes.count <= 64 * 1024 else { return nil }
        self.samples = samples
        self.details = details
    }
}
public struct MonitoringDelivery: Equatable {
    public let source: SourceID
    public let acquisitionID: UInt64
    public let generation: UInt64
    public let samples: [MetricSample]
    public let details: [DetailSample]
    public init?(source: SourceID, acquisitionID: UInt64, generation: UInt64, samples: [MetricSample], details: [DetailSample]) {
        guard MonitoringResult(samples: samples, details: details) != nil else { return nil }
        self.source = source
        self.acquisitionID = acquisitionID
        self.generation = generation
        self.samples = samples
        self.details = details
    }
}
public enum ModuleDetail: Equatable {
    case cpu(CPUDetail), gpu(GPUDetail), memory(MemoryDetail), diskCapacity(DiskCapacityDetail)
    case networkTraffic(NetworkTrafficDetail), networkInterface(NetworkInterfaceDetail), sensors(SensorsDetail)
    case batteryCharge(BatteryChargeDetail), batteryHealth(BatteryHealthDetail), processes(ProcessDetail)
    case diskActivity(DiskActivityDetail)
}

private extension ModuleDetail {
    var kind: DetailKind {
        switch self {
        case .cpu: return .cpu
        case .gpu: return .gpu
        case .memory: return .memory
        case .diskCapacity: return .diskCapacity
        case .networkTraffic: return .networkTraffic
        case .networkInterface: return .networkInterface
        case .sensors: return .sensors
        case .batteryCharge: return .batteryCharge
        case .batteryHealth: return .batteryHealth
        case .processes: return .processes
        case .diskActivity: return .diskActivity
        }
    }
}

/// Deterministic wire representation shared by Core validation and Platform.
/// Encoding itself returns oversized bytes so callers can distinguish size failures.
public enum MonitoringBatchCodec {
    public static func encode(samples: [MetricSample], details: [DetailSample]) -> Data? {
        // Check outer allocation bounds before sorting or constructing JSON objects.
        // Nested collections/labels are bounded by their closed typed constructors.
        // Their conservative scalar/record/header row count is at most 100 (<128);
        // CPU indices are topology metadata, not display rows.
        guard samples.count <= 128, details.count <= 10 else { return nil }
        let rows = samples.sorted { $0.id.rawValue < $1.id.rawValue }.map(sampleRow)
        if details.isEmpty {
            return try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        }
        let detailRows = details.sorted { $0.kind.rawValue < $1.kind.rawValue }.map(detailRow)
        return try? JSONSerialization.data(withJSONObject: ["samples": rows, "details": detailRows], options: [.sortedKeys])
    }

    private static func optional<T>(_ value: T?) -> Any {
        if let value { return value }
        return NSNull()
    }
    private static func number(_ value: FiniteNumber?) -> Any { optional(value?.value) }

    private static func sampleRow(_ sample: MetricSample) -> [String: Any] {
        var row: [String: Any] = ["id": sample.id.rawValue, "unit": String(describing: sample.unit),
                                  "capturedAt": sample.capturedAt, "displayTime": sample.displayTime.timeIntervalSince1970]
        switch sample.state {
        case .measuring: row["state"] = "measuring"
        case .available(let value): row["state"] = "available"; row["value"] = value.value
        case .stale(let value): row["state"] = "stale"; row["value"] = value.value
        case .unavailable(let reason): row["state"] = "unavailable"; row["reason"] = String(describing: reason)
        }
        return row
    }

    private static func detailRow(_ detail: DetailSample) -> [String: Any] {
        var row: [String: Any] = ["kind": detail.kind.rawValue, "capturedAt": detail.capturedAt,
                                  "displayTime": detail.displayTime.timeIntervalSince1970,
                                  "completeness": String(describing: detail.completeness)]
        switch detail.state {
        case .measuring: row["state"] = "measuring"
        case .available(let value): row["state"] = "available"; row["payload"] = payload(value)
        case .stale(let value): row["state"] = "stale"; row["payload"] = payload(value)
        case .unavailable(let reason): row["state"] = "unavailable"; row["reason"] = String(describing: reason)
        }
        return row
    }

    private static func payload(_ value: ModuleDetail) -> [String: Any] {
        // Preserve native integer types (especially UInt64) rather than converting
        // through Double. Only outer identities are sorted; nested order is data.
        switch value {
        case .cpu(let v):
            return ["userPercent": v.userPercent.value, "systemPercent": v.systemPercent.value,
                    "idlePercent": v.idlePercent.value, "loadAverages": v.loadAverages.map(number),
                    "topologyVerified": v.topologyVerified, "levels": v.levels.map {
                        ["name": $0.name, "cpuIndices": $0.cpuIndices, "busyPercent": number($0.busyPercent),
                         "coreBusyPercents": $0.coreBusyPercents.map(number)] as [String: Any]
                    }]
        case .gpu(let v):
            return ["model": optional(v.model), "cores": optional(v.cores), "devicePercent": number(v.devicePercent),
                    "rendererPercent": number(v.rendererPercent), "tilerPercent": number(v.tilerPercent), "memoryBytes": optional(v.memoryBytes)]
        case .memory(let v):
            let swap: [String: Any]? = v.swap.map { ["used": $0.used, "total": $0.total] }
            return ["total": v.total, "app": v.app, "wired": v.wired, "compressed": v.compressed,
                    "cached": v.cached, "used": v.used, "swap": optional(swap),
                    "pressureLevel": optional(v.pressureLevel), "freePercent": number(v.freePercent)]
        case .diskCapacity(let v):
            return ["used": v.used, "total": v.total, "free": v.free, "volumeName": optional(v.volumeName)]
        case .networkTraffic(let v):
            return ["downRate": number(v.downRate), "upRate": number(v.upRate), "totalIn": optional(v.totalIn),
                    "totalOut": optional(v.totalOut), "coverage": String(describing: v.coverage)]
        case .networkInterface(let v):
            return ["bsdName": optional(v.bsdName), "displayName": optional(v.displayName), "ipv4": optional(v.ipv4),
                    "router": optional(v.router)]
        case .sensors(let v):
            return ["hidCapability": String(describing: v.hidCapability), "cpuMaximum": number(v.cpuMaximum),
                    "cpuAverage": number(v.cpuAverage), "ssd": number(v.ssd), "battery": number(v.battery),
                    "fans": v.fans.map { ["rpm": $0.rpm.value, "maximum": number($0.maximum)] as [String: Any] }]
        case .batteryCharge(let v):
            // A missing estimate is null; a calculating one keeps its direction with null minutes.
            let estimate: [String: Any]? = v.timeRemaining.map { ["direction": String(describing: $0.direction), "minutes": optional($0.minutes)] }
            return ["presence": String(describing: v.presence), "chargePercent": number(v.chargePercent), "charging": optional(v.charging),
                    "powerSource": optional(v.powerSource.map { String(describing: $0) }), "timeRemaining": optional(estimate),
                    "adapterWatts": optional(v.adapterWatts), "livePowerWatts": number(v.livePowerWatts),
                    "remainingCapacityMilliampHours": optional(v.remainingCapacityMilliampHours),
                    "fullChargeCapacityMilliampHours": optional(v.fullChargeCapacityMilliampHours),
                    "voltageMillivolts": optional(v.voltageMillivolts), "currentMilliamps": optional(v.currentMilliamps),
                    "systemPowerMilliwatts": optional(v.systemPowerMilliwatts),
                    "adapterVoltageMillivolts": optional(v.adapterVoltageMillivolts),
                    "adapterCurrentMilliamps": optional(v.adapterCurrentMilliamps)]
        case .batteryHealth(let v):
            return ["presence": String(describing: v.presence), "cycles": optional(v.cycles),
                    "rawCondition": optional(v.rawCondition), "rawMaximumCapacity": optional(v.rawMaximumCapacity),
                    "capacitySource": optional(v.capacitySource.map { String(describing: $0) }),
                    "designCapacityMilliampHours": optional(v.designCapacityMilliampHours)]
        case .processes(let v):
            func record(_ value: ProcessRecord) -> [String: Any] {
                ["rawExecutableName": value.rawExecutableName, "cpuPercent": value.cpuPercent.value,
                 "rssBytes": optional(value.rssBytes), "pid": optional(value.pid)]
            }
            return ["records": v.records.map(record), "memoryRecords": v.memoryRecords.map(record)]
        case .diskActivity(let v):
            return ["readOps": number(v.readOps), "writeOps": number(v.writeOps),
                    "readErrors": optional(v.readErrors), "writeErrors": optional(v.writeErrors),
                    "readRetries": optional(v.readRetries), "writeRetries": optional(v.writeRetries)]
        }
    }
}

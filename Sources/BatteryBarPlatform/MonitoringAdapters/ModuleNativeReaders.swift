import Foundation
import CoreFoundation
import Darwin
import IOKit
import IOKit.ps
import SystemConfiguration
import BatteryBarCore

/// Native representations stay inside Platform. NSNumber is deliberately retained without
/// Double coercion, so integer-backed UInt64.max and CFBoolean are distinguishable.
public indirect enum NativeValue {
    case number(NSNumber), string(String), bytes(Data), dictionary([String: NativeValue]), array([NativeValue])
}
/// Only requested, known native keys may be copied into NativeValue; live bindings must
/// never recursively materialize arbitrary CF dictionaries/arrays.
public struct NativeOwnedValue {
    public let token: UInt64
    public let value: NativeValue
    public init(_ token: UInt64, _ value: NativeValue) { self.token = token; self.value = value }
}
/// SCNetworkInterfaceCopyAll owner; inspect count before any borrowed item traversal.
public struct NativeSCInterface {
    public let bsdName: String?
    public let displayName: String?
    /// SCNetworkInterfaceGetInterfaceType, such as "IEEE80211" or "Ethernet".
    public let interfaceType: String?
    public init(bsdName: String?, displayName: String?, interfaceType: String? = nil) {
        self.bsdName = bsdName; self.displayName = displayName; self.interfaceType = interfaceType
    }
}
public struct NativeCPUBuffer {
    public let token: UInt64
    public let cpuCount: UInt32
    public let cellCount: UInt32
    public init(token: UInt64, cpuCount: UInt32, cellCount: UInt32) {
        self.token = token; self.cpuCount = cpuCount; self.cellCount = cellCount
    }
}
public struct NativeVMStatistics {
    public var pageSize, total, internalPages, purgeable, wired, compressed, externalPages: UInt64
    public var returnedBytes: Int
    public init(pageSize: UInt64, total: UInt64, internalPages: UInt64, purgeable: UInt64,
                wired: UInt64, compressed: UInt64, externalPages: UInt64, returnedBytes: Int) {
        self.pageSize = pageSize; self.total = total; self.internalPages = internalPages
        self.purgeable = purgeable; self.wired = wired; self.compressed = compressed
        self.externalPages = externalPages; self.returnedBytes = returnedBytes
    }
}
public enum NativeBufferRead { case success(Data, returnedLength: Int), noMemory, failure }
public struct NativeVolumeValues {
    public let total, importantAvailable, available: Int64?
    /// The volume's localized name (1.2 disk popover); nil when macOS gives none.
    public let name: String?
    public init(total: Int64?, importantAvailable: Int64?, available: Int64?, name: String? = nil) {
        self.total = total; self.importantAvailable = importantAvailable; self.available = available; self.name = name
    }
}
public struct NativeStatFS {
    public let blocks, availableBlocks, blockSize: UInt64
    public init(blocks: UInt64, availableBlocks: UInt64, blockSize: UInt64) {
        self.blocks = blocks; self.availableBlocks = availableBlocks; self.blockSize = blockSize
    }
}
public struct NativeInterfaceAddress {
    public let name: String
    public let family: UInt8
    public let address: Data
    public init(name: String, family: UInt8, address: Data) { self.name = name; self.family = family; self.address = address }
}
/// Every primitive is required. Tests supply a trap for any unexpected operation; there
/// is no live/default initializer or fixture-to-live fallback. Copy tokens are owned and
/// released exactly once; IOPS descriptions and HID services are borrowed from owners.
public struct NativeOperations {
    public let host: () -> UInt32
    public let releaseHost: (UInt32) -> Void
    public let cpuInfo: (UInt32) -> NativeCPUBuffer?
    public let copyCPU: (UInt64, UInt32) -> [UInt32]?
    public let releaseCPU: (UInt64, UInt32) -> Void
    public let vmInfo: (UInt32) -> NativeVMStatistics?
    public let loadAverage: () -> [Double]
    public let sysctlSize: (String) -> Int?
    public let sysctlRead: (String, Int) -> NativeBufferRead
    public let ioEntry: (String) -> UInt64?
    public let ioChildren: (UInt64, String) -> UInt64?
    public let ioIterator: (String) -> UInt64?
    public let ioNext: (UInt64) -> UInt64?
    public let ioIdentity: (UInt64) -> UInt64?
    public let ioProperty: (UInt64, String) -> NativeOwnedValue?
    public let release: (UInt64) -> Void
    public let powerSnapshot: () -> UInt64?
    public let powerList: (UInt64) -> (owner: UInt64, count: Int)?
    public let powerItem: (UInt64, Int) -> UInt64?
    public let powerDescription: (UInt64, UInt64) -> NativeValue?
    /// The connected charger's details (only its "Watts" key is copied); nil when none.
    public let powerAdapter: () -> NativeValue?
    /// `important` also asks for the important-usage figure, which calls the CacheDelete service.
    public let volume: (_ important: Bool) -> NativeVolumeValues?
    public let statFS: () -> NativeStatFS?
    public let interfaceList: () -> (owner: UInt64, first: UInt64?)?
    public let interfaceRead: (UInt64) -> NativeInterfaceAddress?
    public let interfaceNext: (UInt64) -> UInt64?
    public let freeInterfaces: (UInt64) -> Void
    public let numericAddress: (Data) -> String?
    public let scGlobal: () -> NativeOwnedValue?
    public let scInterfaces: () -> (owner: UInt64, count: Int)?
    public let scInterface: (UInt64, Int) -> NativeSCInterface?
    public let hidOpen: () -> UInt64?
    public let hidCreateClient: (UInt64) -> UInt64?
    public let hidServices: (UInt64) -> (owner: UInt64, count: Int)?
    public let hidItem: (UInt64, Int) -> UInt64?
    public let hidName: (UInt64) -> NativeOwnedValue?
    public let hidEvent: (UInt64) -> UInt64?
    public let hidTemperature: (UInt64) -> Double
    public let hidCloseLibrary: (UInt64) -> Void
    public let smcService: () -> UInt64?
    public let smcOpen: (UInt64) -> UInt64?
    public let smcCall: (UInt64, Data) -> NativeBufferRead
    public let smcClose: (UInt64) -> Void
    public let shell: (String, [String], Double, Int) -> Data?
    public init(host: @escaping () -> UInt32, releaseHost: @escaping (UInt32) -> Void,
                cpuInfo: @escaping (UInt32) -> NativeCPUBuffer?, copyCPU: @escaping (UInt64, UInt32) -> [UInt32]?, releaseCPU: @escaping (UInt64, UInt32) -> Void,
                vmInfo: @escaping (UInt32) -> NativeVMStatistics?, loadAverage: @escaping () -> [Double],
                sysctlSize: @escaping (String) -> Int?, sysctlRead: @escaping (String, Int) -> NativeBufferRead,
                ioEntry: @escaping (String) -> UInt64?, ioChildren: @escaping (UInt64, String) -> UInt64?,
                ioIterator: @escaping (String) -> UInt64?, ioNext: @escaping (UInt64) -> UInt64?,
                ioIdentity: @escaping (UInt64) -> UInt64?,
                ioProperty: @escaping (UInt64, String) -> NativeOwnedValue?, release: @escaping (UInt64) -> Void,
                powerSnapshot: @escaping () -> UInt64?, powerList: @escaping (UInt64) -> (owner: UInt64, count: Int)?, powerItem: @escaping (UInt64, Int) -> UInt64?,
                powerDescription: @escaping (UInt64, UInt64) -> NativeValue?, powerAdapter: @escaping () -> NativeValue?,
                volume: @escaping (_ important: Bool) -> NativeVolumeValues?,
                statFS: @escaping () -> NativeStatFS?, interfaceList: @escaping () -> (owner: UInt64, first: UInt64?)?,
                interfaceRead: @escaping (UInt64) -> NativeInterfaceAddress?, interfaceNext: @escaping (UInt64) -> UInt64?,
                freeInterfaces: @escaping (UInt64) -> Void, numericAddress: @escaping (Data) -> String?,
                scGlobal: @escaping () -> NativeOwnedValue?, scInterfaces: @escaping () -> (owner: UInt64, count: Int)?,
                scInterface: @escaping (UInt64, Int) -> NativeSCInterface?,
                hidOpen: @escaping () -> UInt64?, hidCreateClient: @escaping (UInt64) -> UInt64?,
                hidServices: @escaping (UInt64) -> (owner: UInt64, count: Int)?, hidItem: @escaping (UInt64, Int) -> UInt64?,
                hidName: @escaping (UInt64) -> NativeOwnedValue?, hidEvent: @escaping (UInt64) -> UInt64?,
                hidTemperature: @escaping (UInt64) -> Double, hidCloseLibrary: @escaping (UInt64) -> Void,
                smcService: @escaping () -> UInt64?, smcOpen: @escaping (UInt64) -> UInt64?,
                smcCall: @escaping (UInt64, Data) -> NativeBufferRead, smcClose: @escaping (UInt64) -> Void,
                shell: @escaping (String, [String], Double, Int) -> Data?) {
        self.host = host; self.releaseHost = releaseHost; self.cpuInfo = cpuInfo; self.copyCPU = copyCPU; self.releaseCPU = releaseCPU
        self.vmInfo = vmInfo; self.loadAverage = loadAverage; self.sysctlSize = sysctlSize; self.sysctlRead = sysctlRead
        self.ioEntry = ioEntry; self.ioChildren = ioChildren; self.ioIterator = ioIterator; self.ioNext = ioNext; self.ioIdentity = ioIdentity; self.ioProperty = ioProperty; self.release = release
        self.powerSnapshot = powerSnapshot; self.powerList = powerList; self.powerItem = powerItem; self.powerDescription = powerDescription; self.powerAdapter = powerAdapter
        self.volume = volume; self.statFS = statFS; self.interfaceList = interfaceList; self.interfaceRead = interfaceRead; self.interfaceNext = interfaceNext; self.freeInterfaces = freeInterfaces
        self.numericAddress = numericAddress; self.scGlobal = scGlobal; self.scInterfaces = scInterfaces; self.scInterface = scInterface
        self.hidOpen = hidOpen; self.hidCreateClient = hidCreateClient; self.hidServices = hidServices; self.hidItem = hidItem; self.hidName = hidName; self.hidEvent = hidEvent
        self.hidTemperature = hidTemperature; self.hidCloseLibrary = hidCloseLibrary
        self.smcService = smcService; self.smcOpen = smcOpen; self.smcCall = smcCall; self.smcClose = smcClose; self.shell = shell
    }
}
/// Shared native acquisition bodies for injected fixtures and lazy live bindings.
/// Confined to one family serial worker, including reload/close. A live composition must
/// construct one reader per family rather than sharing mutable sensor ownership.
public final class ModuleNativeReaders {
    private let operations: NativeOperations
    private var hidLibrary: UInt64?
    private var hidClient: UInt64?
    private var hidServicesOwner: UInt64?
    private var hidServices: [(UInt64, String)] = []
    private var sensorsInitialized = false
    private var hidAvailable = false
    private var hidPartial = false
    private var closed = false
    private var smcConnection: UInt64?
    /// 1.1.1 T4a: the important-usage figure asks macOS's CacheDelete service each time
    /// (about 14,000 log lines in 50 minutes at 30 s). It is asked for every 5 minutes;
    /// between, free space is the cheap available figure plus the purgeable space measured then.
    static let importantUsageInterval: Double = 300
    private var purgeable: (bytes: UInt64, at: Double)?
    /// Live CPU % between two process reads (1.1.1 T4b); the Overview reads every 10 s.
    private var cpuRates = ProcessCPURates(maximumGap: 30)
    /// The user's home folder, so a tool in its own bin folder is marked as one (B7); a string only, never read.
    private let home: String?
    public init(operations: NativeOperations, home: String? = NSHomeDirectory()) { self.operations = operations; self.home = home }
    /// One ps call per reading: pid, CPU %, CPU time, resident KiB and the command, CPU-ordered.
    /// Without `-c`, COMM is the executable's full path, so helpers group under their app (B7).
    static let processArguments = ["-Aeo", "pid,pcpu,time,rss,comm", "-r"]
    private enum ReadError: Error { case failed, oversized }
    private typealias Field = (String, MetricUnit, SampleState)

    public func read(_ request: RichAcquisitionRequest, state: ModuleProposedState,
                     capture: Double, wall: Date, cancelled: () -> Bool) -> ModuleAcquisitionCandidate {
        if cancelled() { return .init(outcome: .cancelled) }
        guard capture.isFinite, capture >= 0, wall.timeIntervalSince1970.isFinite else {
            return .init(outcome: .failed(.invalidOutput))
        }
        guard !closed else { return .init(outcome: .failed(.readFailed)) }
        let candidate: ModuleAcquisitionCandidate
        do {
            switch request.source {
            case .cpuFast: candidate = try cpu(request, state, capture, wall)
            case .gpuFast: candidate = try gpu(request, capture, wall)
            case .memoryFast: candidate = try memory(request, capture, wall)
            case .diskFast: candidate = try disk(request, state, capture, wall)
            case .diskCapacity: candidate = try capacity(request, capture, wall)
            case .networkFast: candidate = try traffic(request, state, capture, wall)
            case .networkDetail: candidate = try networkInterface(request, capture, wall)
            case .processDetail: candidate = try processes(request, capture, wall)
            case .sensors: candidate = try sensors(request, capture, wall)
            case .batteryCharge: candidate = try charge(request, state, capture, wall)
            case .batteryHealth: candidate = try health(request, capture, wall)
            }
        } catch ReadError.oversized { candidate = .init(outcome: .failed(.oversized)) }
        catch { candidate = .init(outcome: .failed(.readFailed)) }
        // Body-local defers have run before cancellation is observed or a terminal escapes.
        return cancelled() ? .init(outcome: .cancelled) : candidate
    }
    public func reloadSensors() {
        guard !closed, sensorsInitialized else { return }
        do {
            if let client = hidClient { try loadHIDServices(client) }
            else { try initializeHID() }
        } catch { closeHID() }
        initializeSMC()
    }
    public func close() {
        guard !closed else { return }
        closed = true
        closeHID()
        if let connection = smcConnection {
            smcConnection = nil
            operations.smcClose(connection)
        }
    }
    deinit { close() }

    private func closeHID() {
        hidServices.removeAll()
        if let owner = hidServicesOwner {
            hidServicesOwner = nil
            operations.release(owner)
        }
        if let client = hidClient {
            hidClient = nil
            operations.release(client)
        }
        if let library = hidLibrary {
            hidLibrary = nil
            operations.hidCloseLibrary(library)
        }
    }
    private func loadHIDServices(_ client: UInt64) throws {
        hidServices.removeAll()
        hidPartial = false
        if let old = hidServicesOwner {
            hidServicesOwner = nil
            operations.release(old)
        }
        guard let services = operations.hidServices(client) else { closeHID(); return }
        var retained = false
        defer { if !retained { operations.release(services.owner) } }
        guard services.count >= 0 else { throw ReadError.failed }
        guard services.count <= 1024 else { throw ReadError.oversized }
        var items: [(UInt64, String)] = []
        for i in 0..<services.count {
            guard let item = operations.hidItem(services.owner, i), let raw = operations.hidName(item) else { continue }
            defer { operations.release(raw.token) }
            guard let name = label(string(raw.value)) else { hidPartial = true; continue }
            items.append((item, name))
        }
        hidServices = items
        hidServicesOwner = services.owner
        retained = true
    }

    private func result(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date,
                        fields: [Field] = [], detail: ModuleDetail? = nil,
                        detailState: DetailState<ModuleDetail>? = nil, partial: Bool = false,
                        state: ModuleProposedState = .unchanged) throws -> ModuleAcquisitionCandidate {
        var samples: [MetricSample] = []
        for (name, unit, value) in fields {
            guard let id = MetricCatalog.standard.resolve(name) else { throw ReadError.failed }
            if request.metrics.contains(id) {
                guard let sample = MetricSample(id: id, unit: unit, state: value, capturedAt: capture, displayTime: wall) else { throw ReadError.failed }
                samples.append(sample)
            }
        }
        guard Set(samples.map(\.id)) == request.metrics else { throw ReadError.failed }
        var details: [DetailSample] = []
        for kind in DetailKind.allCases where request.details.contains(kind) {
            guard let value = detailState ?? detail.map({ .available($0) }),
                  let sample = DetailSample(kind: kind, state: value, capturedAt: capture,
                                            displayTime: wall, completeness: partial ? .partial : .complete) else { throw ReadError.failed }
            details.append(sample)
        }
        guard let batch = MonitoringResult(samples: samples, details: details) else { throw ReadError.failed }
        return .init(outcome: .result(batch), proposedState: state)
    }
    private func finite(_ value: Double?, in domain: ClosedRange<Double>? = nil) -> FiniteNumber? {
        guard let value, value.isFinite, domain.map({ $0.contains(value) }) ?? true else { return nil }
        return FiniteNumber(value)
    }
    private func sample(_ number: FiniteNumber?) -> SampleState { number.map(SampleState.available) ?? .unavailable(.failed) }
    private func label(_ value: String?) -> String? {
        guard let value, value.unicodeScalars.count <= 256, value.utf8.count <= 1024 else { return nil }
        return value
    }
    private func number(_ value: NativeValue?) -> NSNumber? {
        guard case .number(let n) = value, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n
    }
    private func unsigned(_ value: NativeValue?) -> UInt64? {
        guard let n = number(value) else { return nil }
        switch String(cString: n.objCType) {
        case "C", "S", "I", "L", "Q": return UInt64(n.stringValue)
        case "c", "s", "i", "l", "q": return Int64(n.stringValue).flatMap { UInt64(exactly: $0) }
        default: return UInt64(exactly: n.doubleValue)
        }
    }
    private func signed(_ value: NativeValue?) -> Int64? {
        guard let n = number(value) else { return nil }
        switch String(cString: n.objCType) {
        case "c", "s", "i", "l", "q", "C", "S", "I", "L", "Q": return Int64(n.stringValue)
        default: return Int64(exactly: n.doubleValue)
        }
    }
    private func dictionary(_ value: NativeValue?) -> [String: NativeValue]? {
        guard case .dictionary(let d) = value else { return nil }; return d
    }
    private func string(_ value: NativeValue?) -> String? {
        switch value {
        case .string(let s): return s
        case .bytes(let d): return String(data: d, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        default: return nil
        }
    }
    private func property(_ entry: UInt64, _ key: String) -> NativeValue? {
        guard let value = operations.ioProperty(entry, key) else { return nil }
        defer { operations.release(value.token) }
        return value.value
    }
    private func add(_ a: UInt64, _ b: UInt64) -> UInt64? { let r = a.addingReportingOverflow(b); return r.overflow ? nil : r.partialValue }
    private func multiply(_ a: UInt64, _ b: UInt64) -> UInt64? { let r = a.multipliedReportingOverflow(by: b); return r.overflow ? nil : r.partialValue }
    private func scalar<T>(_ key: String, as: T.Type) -> T? {
        guard let size = operations.sysctlSize(key), size == MemoryLayout<T>.size,
              case .success(let data, let returned) = operations.sysctlRead(key, size), returned == size, data.count >= size else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
    }
    private func sysctlString(_ key: String) throws -> String? {
        guard let size = operations.sysctlSize(key), size > 0 else { return nil }
        guard size <= 1024 else { throw ReadError.oversized }
        guard case .success(let data, let returned) = operations.sysctlRead(key, size), returned > 0, returned <= size, returned <= data.count else { return nil }
        return label(String(data: data.prefix(returned), encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0")))
    }
    private func topology(_ count: UInt32) throws -> ([CPULevel], Bool) {
        guard let levels: Int32 = scalar("hw.nperflevels", as: Int32.self), levels > 0 else { return ([], false) }
        guard levels <= 8 else { throw ReadError.oversized }
        var counts: [Int] = [], names: [String] = []
        var total = 0
        for i in 0..<Int(levels) {
            let n: Int32 = scalar("hw.perflevel\(i).logicalcpu", as: Int32.self) ?? 0
            guard n <= 1024 else { throw ReadError.oversized }
            let c = max(0, Int(n)); total += c
            guard total <= 1024 else { throw ReadError.oversized }
            counts.append(c); names.append(try sysctlString("hw.perflevel\(i).name") ?? "Level \(i)")
        }
        var groups: [String: [UInt32]] = [:], seen = Set<UInt32>(), valid = true
        if let parent = operations.ioEntry("IODeviceTree:/cpus") {
            defer { operations.release(parent) }
            if let iterator = operations.ioChildren(parent, "IODeviceTree") {
                defer { operations.release(iterator) }
                var entries = 0
                while let entry = operations.ioNext(iterator) {
                    defer { operations.release(entry) }
                    entries += 1
                    guard entries <= 1024 else { throw ReadError.oversized }
                    let idValue = property(entry, "logical-cpu-id")
                    let cluster = string(property(entry, "cluster-type"))
                    let rawID: UInt64?
                    if case .bytes(let data) = idValue, data.count == 4 {
                        rawID = UInt64(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                    } else { rawID = unsigned(idValue) }
                    guard let rawID, rawID < UInt64(count), let id = UInt32(exactly: rawID),
                          let cluster = label(cluster), !cluster.isEmpty, seen.insert(id).inserted else { valid = false; continue }
                    groups[cluster, default: []].append(id)
                }
            }
        }
        let rank = ["P": 0, "M": 1, "E": 2]
        var remaining = groups.keys.sorted { (rank[$0] ?? 9, $0) < (rank[$1] ?? 9, $1) }
        var mapped: [CPULevel] = []
        valid = valid && !groups.isEmpty && seen.count == total && total == Int(count)
        for i in counts.indices where valid {
            guard let index = remaining.firstIndex(where: { groups[$0]?.count == counts[i] }) else { valid = false; break }
            let key = remaining.remove(at: index)
            guard let level = CPULevel(name: names[i], cpuIndices: groups[key]!.sorted(), busyPercent: nil) else { throw ReadError.failed }
            mapped.append(level)
        }
        if valid && remaining.isEmpty { return (mapped, true) }
        var start = 0; mapped = []
        for i in counts.indices {
            let end = min(start + counts[i], Int(count))
            guard let level = CPULevel(name: names[i], cpuIndices: (start..<end).map(UInt32.init), busyPercent: nil) else { throw ReadError.failed }
            mapped.append(level); start = end
        }
        return (mapped, false)
    }
    private func cpu(_ request: RichAcquisitionRequest, _ state: ModuleProposedState, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        let host = operations.host()
        defer { operations.releaseHost(host) }
        guard let buffer = operations.cpuInfo(host) else { throw ReadError.failed }
        defer { operations.releaseCPU(buffer.token, buffer.cellCount) }
        guard buffer.cpuCount <= 1024 else { throw ReadError.oversized }
        guard buffer.cpuCount > 0, buffer.cellCount == buffer.cpuCount * 4,
              let ticks = operations.copyCPU(buffer.token, buffer.cellCount), ticks.count == Int(buffer.cellCount) else { throw ReadError.failed }
        let previous: [UInt32], levels: [CPULevel], verified: Bool
        switch state {
        case .nativeCPU(let old, _, let cached, let ok, let count) where count == buffer.cpuCount:
            previous = old; levels = cached; verified = ok
        case .cpu(let old, _, _):
            previous = old; (levels, verified) = try topology(buffer.cpuCount)
        default:
            previous = []; (levels, verified) = try topology(buffer.cpuCount)
        }
        let candidate = ModuleProposedState.nativeCPU(ticks: ticks, capturedAt: capture, topology: levels, topologyVerified: verified, cachedCPUCount: buffer.cpuCount)
        guard previous.count == ticks.count else {
            return try result(request, capture, wall, fields: [("cpu.usage", .percent, .measuring)], detailState: .measuring, state: candidate)
        }
        let deltas = zip(ticks, previous).map { Double($0 &- $1) }
        var sums = [Double](repeating: 0, count: 4)
        for i in deltas.indices { sums[i % 4] += deltas[i] }
        let total = sums.reduce(0, +)
        guard total > 0, total.isFinite else {
            return try result(request, capture, wall, fields: [("cpu.usage", .percent, .measuring)], detailState: .measuring, state: candidate)
        }
        guard let user = finite(100 * (sums[0] + sums[3]) / total, in: 0...100),
              let system = finite(100 * sums[1] / total, in: 0...100), let idle = finite(100 * sums[2] / total, in: 0...100),
              let busy = finite(user.value + system.value, in: 0...100) else { throw ReadError.failed }
        let rawLoads = operations.loadAverage()
        let loads = rawLoads.count == 3 ? rawLoads.map { finite($0, in: 0...Double.greatestFiniteMagnitude) } : [nil, nil, nil]
        // Without macOS's cluster list every core still shows, as one unverified group (1.2 CPU popover).
        guard let all = CPULevel(name: "Cores", cpuIndices: Array(0..<buffer.cpuCount), busyPercent: nil) else { throw ReadError.failed }
        let currentLevels = try (levels.isEmpty ? [all] : levels).map { level -> CPULevel in
            var all = 0.0, active = 0.0, cores: [FiniteNumber?] = []
            for index in level.cpuIndices {
                guard index < buffer.cpuCount else { throw ReadError.failed }
                let i = Int(index) * 4
                let coreAll = deltas[i] + deltas[i+1] + deltas[i+2] + deltas[i+3]
                let coreActive = deltas[i] + deltas[i+1] + deltas[i+3]
                all += coreAll; active += coreActive
                // Each core from the same deltas as its cluster (1.2 CPU popover).
                cores.append(coreAll > 0 ? finite(100 * coreActive / coreAll, in: 0...100) : nil)
            }
            guard let current = CPULevel(name: level.name, cpuIndices: level.cpuIndices, busyPercent: all > 0 ? finite(100 * active / all, in: 0...100) : nil,
                                         coreBusyPercents: cores) else { throw ReadError.failed }
            return current
        }
        guard let detail = CPUDetail(userPercent: user, systemPercent: system, idlePercent: idle, loadAverages: loads, topologyVerified: verified, levels: currentLevels) else { throw ReadError.failed }
        return try result(request, capture, wall, fields: [("cpu.usage", .percent, .available(busy))], detail: .cpu(detail), state: candidate)
    }
    private func gpu(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        guard let iterator = operations.ioIterator("IOAccelerator") else { throw ReadError.failed }
        defer { operations.release(iterator) }
        var count = 0
        while let entry = operations.ioNext(iterator) {
            defer { operations.release(entry) }
            count += 1; guard count <= 1024 else { throw ReadError.oversized }
            guard let perf = dictionary(property(entry, "PerformanceStatistics")) else { continue }
            let rawModel = string(property(entry, "model")), model = label(rawModel)
            let cores = unsigned(property(entry, "gpu-core-count")).flatMap(UInt32.init(exactly:)).flatMap { $0 > 0 ? $0 : nil }
            let device = finite(number(perf["Device Utilization %"])?.doubleValue, in: 0...100)
            guard let detail = GPUDetail(model: model, cores: cores, devicePercent: device,
                rendererPercent: finite(number(perf["Renderer Utilization %"])?.doubleValue, in: 0...100),
                tilerPercent: finite(number(perf["Tiler Utilization %"])?.doubleValue, in: 0...100),
                memoryBytes: unsigned(perf["In use system memory"])) else { throw ReadError.failed }
            return try result(request, capture, wall, fields: [("gpu.usage", .percent, sample(device))], detail: .gpu(detail), partial: rawModel != nil && model == nil)
        }
        throw ReadError.failed
    }
    private func memory(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        let host = operations.host()
        defer { operations.releaseHost(host) }
        guard let v = operations.vmInfo(host), v.returnedBytes == MemoryLayout<vm_statistics64>.size,
              v.total > 0, v.pageSize > 0,
              let app = multiply(v.internalPages >= v.purgeable ? v.internalPages - v.purgeable : 0, v.pageSize),
              let wired = multiply(v.wired, v.pageSize), let compressed = multiply(v.compressed, v.pageSize),
              let cachePages = add(v.externalPages, v.purgeable), let cached = multiply(cachePages, v.pageSize),
              let first = add(app, wired), let used = add(first, compressed) else { throw ReadError.failed }
        let swap: xsw_usage? = scalar("vm.swapusage", as: xsw_usage.self)
        let pressure: Int32? = scalar("kern.memorystatus_vm_pressure_level", as: Int32.self)
        let free: Int32? = scalar("kern.memorystatus_level", as: Int32.self)
        guard let detail = MemoryDetail(total: v.total, app: app, wired: wired, compressed: compressed, cached: cached, used: used,
            swap: swap.flatMap { MemorySwap(used: $0.xsu_used, total: $0.xsu_total) }, pressureLevel: pressure,
            freePercent: finite(free.map(Double.init), in: 0...100)) else { throw ReadError.failed }
        // Pressure % is 100 minus the free level macOS reports; without a valid free level it is unavailable, never guessed.
        let pressurePercent = finite(free.map { 100 - Double($0) }, in: 0...100)
        return try result(request, capture, wall, fields: [("memory.used", .bytes, sample(finite(Double(used)))), ("memory.total", .bytes, sample(finite(Double(v.total)))),
                                                           ("memory.pressure", .percent, sample(pressurePercent))], detail: .memory(detail))
    }
    private func capacity(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        let important = purgeable.map { capture < $0.at || capture - $0.at >= Self.importantUsageInterval } ?? true
        let values = operations.volume(important)
        var total = values?.total.flatMap { $0 > 0 ? UInt64(exactly: $0) : nil }
        let available = values?.available.flatMap { $0 > 0 ? UInt64(exactly: $0) : nil }
        var free: UInt64?
        if important {
            let importantFree = values?.importantAvailable.flatMap { $0 > 0 ? UInt64(exactly: $0) : nil }
            free = importantFree ?? available
            // Without both figures there is nothing to carry; the next read asks again.
            purgeable = importantFree.flatMap { whole in available.map { (whole >= $0 ? whole - $0 : 0, capture) } }
        } else {
            // A full disk has 0 available, and the purgeable space still counts.
            free = values?.available.flatMap { $0 >= 0 ? UInt64(exactly: $0) : nil }.flatMap { add($0, purgeable?.bytes ?? 0) }
        }
        if total == nil || free == nil, let fs = operations.statFS() {
            if total == nil { total = multiply(fs.blocks, fs.blockSize) }
            if free == nil { free = multiply(fs.availableBlocks, fs.blockSize) }
        }
        guard let total, total > 0, let available = free,
              let detail = DiskCapacityDetail(used: total - min(available, total), total: total, free: min(available, total),
                                              volumeName: label(values?.name)) else { throw ReadError.failed }
        return try result(request, capture, wall, fields: [("disk.used", .bytes, sample(finite(Double(detail.used))))], detail: .diskCapacity(detail))
    }
    private func rate(_ current: UInt64, _ previous: UInt64, _ elapsed: Double) -> FiniteNumber? {
        guard current >= previous, elapsed.isFinite, elapsed > 0 else { return nil }
        return finite(Double(current - previous) / elapsed, in: 0...Double.greatestFiniteMagnitude)
    }
    private func disk(_ request: RichAcquisitionRequest, _ state: ModuleProposedState, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        guard let iterator = operations.ioIterator("IOBlockStorageDriver") else { throw ReadError.failed }
        defer { operations.release(iterator) }
        var devices: [ModuleDiskCounters] = [], read: UInt64 = 0, written: UInt64 = 0
        // 1.2 disk popover: errors and retries, in the order read errors, write errors, read retries,
        // write retries. A sum stays known only while every device reports its counter.
        let markKeys = ["Errors (Read)", "Errors (Write)", "Retries (Read)", "Retries (Write)"]
        var marks: [UInt64?] = markKeys.map { _ in 0 }
        while let entry = operations.ioNext(iterator) {
            defer { operations.release(entry) }
            guard devices.count < 1024 else { throw ReadError.oversized }
            guard let stats = dictionary(property(entry, "Statistics")), let r = unsigned(stats["Bytes (Read)"]),
                  let w = unsigned(stats["Bytes (Write)"]), let identity = operations.ioIdentity(entry),
                  let sumR = add(read, r), let sumW = add(written, w) else { throw ReadError.failed }
            read = sumR; written = sumW
            devices.append(.init(identity: identity, read: r, written: w, readOps: unsigned(stats["Operations (Read)"]),
                                 writeOps: unsigned(stats["Operations (Write)"])))
            for (index, key) in markKeys.enumerated() {
                marks[index] = marks[index].flatMap { sum in unsigned(stats[key]).flatMap { add(sum, $0) } }
            }
        }
        guard !devices.isEmpty else { throw ReadError.failed }
        devices.sort { $0.identity < $1.identity }
        let wantsActivity = request.details.contains(.diskActivity)
        func activity(_ readOps: FiniteNumber?, _ writeOps: FiniteNumber?) throws -> ModuleDetail? {
            guard wantsActivity else { return nil }
            guard let detail = DiskActivityDetail(readOps: readOps, writeOps: writeOps, readErrors: marks[0], writeErrors: marks[1],
                                                  readRetries: marks[2], writeRetries: marks[3]) else { throw ReadError.failed }
            return .diskActivity(detail)
        }
        var oldRead: UInt64?, oldWrite: UInt64?, oldTime = capture
        var oldReadOps: UInt64?, oldWriteOps: UInt64?
        switch state {
        case .disk(let r, let w, let at): oldRead = r; oldWrite = w; oldTime = at
        case .nativeDisk(let old, let at) where !old.isEmpty && old.map(\.identity).sorted() == devices.map(\.identity):
            var r: UInt64 = 0, w: UInt64 = 0
            for item in old { guard let nr = add(r, item.read), let nw = add(w, item.written) else { throw ReadError.failed }; r = nr; w = nw }
            oldRead = r; oldWrite = w; oldTime = at
            let sorted = old.sorted { $0.identity < $1.identity }
            // Operations: a sum only when every device had and still has its counter.
            oldReadOps = sum(sorted.map(\.readOps)); oldWriteOps = sum(sorted.map(\.writeOps))
            // Per-device reset is invalid even if another device masks it in the sum.
            for (before, after) in zip(sorted, devices) {
                if after.read < before.read { oldRead = nil }
                if after.written < before.written { oldWrite = nil }
                if let a = after.readOps, let b = before.readOps, a < b { oldReadOps = nil }
                if let a = after.writeOps, let b = before.writeOps, a < b { oldWriteOps = nil }
            }
        default:
            return try result(request, capture, wall, fields: [("disk.read-rate", .bytesPerSecond, .measuring), ("disk.write-rate", .bytesPerSecond, .measuring)],
                              detail: activity(nil, nil), state: .nativeDisk(devices: devices, capturedAt: capture))
        }
        let down = oldRead.flatMap { rate(read, $0, capture - oldTime) }, up = oldWrite.flatMap { rate(written, $0, capture - oldTime) }
        let readOps = oldReadOps.flatMap { old in sum(devices.map(\.readOps)).flatMap { rate($0, old, capture - oldTime) } }
        let writeOps = oldWriteOps.flatMap { old in sum(devices.map(\.writeOps)).flatMap { rate($0, old, capture - oldTime) } }
        return try result(request, capture, wall, fields: [("disk.read-rate", .bytesPerSecond, sample(down)), ("disk.write-rate", .bytesPerSecond, sample(up))],
                          detail: activity(readOps, writeOps), state: .nativeDisk(devices: down == nil || up == nil ? [] : devices, capturedAt: capture))
    }
    /// The sum of counters, or nil when one is missing or the sum overflows.
    private func sum(_ values: [UInt64?]) -> UInt64? {
        values.reduce(UInt64(0) as UInt64?) { total, value in total.flatMap { t in value.flatMap { add(t, $0) } } }
    }
    private func routeData() throws -> Data {
        for _ in 0..<3 {
            guard let size = operations.sysctlSize("route"), size >= 0 else { throw ReadError.failed }
            let (allocation, overflow) = size.addingReportingOverflow(size / 8)
            guard !overflow, allocation <= 1 << 20 else { throw ReadError.oversized }
            guard allocation > 0 else { throw ReadError.failed }
            switch operations.sysctlRead("route", allocation) {
            case .noMemory: continue
            case .failure: throw ReadError.failed
            case .success(let data, let returned):
                guard returned >= 0, returned <= allocation, returned <= data.count else { throw ReadError.failed }
                return Data(data.prefix(returned))
            }
        }
        throw ReadError.failed
    }
    private func routes() throws -> [ModuleInterfaceCounters] {
        let data = try routeData()
        var offset = 0, counters: [ModuleInterfaceCounters] = [], seen = Set<String>()
        while offset < data.count {
            // Routing records share only length, version and type before their native headers diverge.
            guard data.count - offset >= 4 else { throw ReadError.failed }
            let length = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) })
            let type = data[offset + 3]
            guard length >= 4, length <= data.count - offset,
                  data[offset + 2] == UInt8(RTM_VERSION) else { throw ReadError.failed }
            let minimum: Int
            switch type {
            case UInt8(RTM_IFINFO2): minimum = MemoryLayout<if_msghdr2>.size
            case UInt8(RTM_NEWADDR): minimum = MemoryLayout<ifa_msghdr>.size
            default: minimum = 4
            }
            guard length >= minimum else { throw ReadError.failed }
            let end = offset + length
            if type == UInt8(RTM_IFINFO2) {
                let h: if_msghdr2 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self) }
                var cursor = offset + MemoryLayout<if_msghdr2>.size, name: String?
                for bit in 0..<Int(RTAX_MAX) where h.ifm_addrs & (1 << Int32(bit)) != 0 {
                    guard cursor + 2 <= end else { throw ReadError.failed }
                    let size = Int(data[cursor]), aligned = (Int(data[cursor]) + 3) & ~3
                    guard size >= 2, size <= end - cursor, aligned <= end - cursor else { throw ReadError.failed }
                    if bit == Int(RTAX_IFP) {
                        guard size >= 8, data[cursor + 1] == UInt8(AF_LINK) else { throw ReadError.failed }
                        let n = Int(data[cursor + 5]); guard n > 0, n <= size - 8,
                            let rawName = String(data: data[(cursor+8)..<(cursor+8+n)], encoding: .utf8), let bounded = label(rawName) else { throw ReadError.failed }
                        name = bounded
                    }
                    cursor += aligned
                }
                guard cursor == end, let name else { throw ReadError.failed }
                if name.hasPrefix("en") {
                    guard counters.count < 1024 else { throw ReadError.oversized }
                    guard seen.insert(name).inserted else { throw ReadError.failed }
                    counters.append(.init(name: name, index: UInt32(h.ifm_index), received: h.ifm_data.ifi_ibytes, sent: h.ifm_data.ifi_obytes))
                }
            }
            offset = end
        }
        return counters.sorted { $0.name < $1.name }
    }
    private func traffic(_ request: RichAcquisitionRequest, _ state: ModuleProposedState, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        let current = try routes()
        var previous: [ModuleInterfaceCounters] = [], at = capture, totalIn: UInt64? = 0, totalOut: UInt64? = 0, native = false
        switch state {
        case .network(let old, let time, let ti, let to): previous = old; at = time; totalIn = ti; totalOut = to
        case .nativeNetwork(let old, let time, let ti, let to): previous = old; at = time; totalIn = ti; totalOut = to; native = true
        default: break
        }
        let measuring = previous.isEmpty
        var down: FiniteNumber?, up: FiniteNumber?, usable = true
        if !measuring {
            let elapsed = capture - at
            let identity = previous.map { "\($0.index):\($0.name)" }.sorted() == current.map { "\($0.index):\($0.name)" }.sorted()
            func delta(_ received: Bool) -> UInt64? {
                guard identity, elapsed.isFinite, elapsed > 0 else { return nil }
                var sum: UInt64 = 0
                for now in current {
                    guard let before = previous.first(where: { $0.name == now.name && $0.index == now.index }) else { return nil }
                    let a = received ? now.received : now.sent, b = received ? before.received : before.sent
                    guard a >= b, let next = add(sum, a - b) else { return nil }; sum = next
                }
                return sum
            }
            let di = delta(true), dout = delta(false)
            down = di.flatMap { finite(Double($0) / elapsed, in: 0...Double.greatestFiniteMagnitude) }
            up = dout.flatMap { finite(Double($0) / elapsed, in: 0...Double.greatestFiniteMagnitude) }
            if let di, down != nil { totalIn = totalIn.flatMap { add($0, di) } }
            if let dout, up != nil { totalOut = totalOut.flatMap { add($0, dout) } }
            usable = down != nil && up != nil
        }
        let coverage: CounterCoverage = usable && totalIn != nil && totalOut != nil ? .complete : .unavailable
        guard let detail = NetworkTrafficDetail(downRate: down, upRate: up, totalIn: totalIn, totalOut: totalOut, coverage: coverage) else { throw ReadError.failed }
        let candidate: ModuleProposedState
        let baseline = usable ? current : []
        if native || totalIn == nil || totalOut == nil {
            candidate = .nativeNetwork(interfaces: baseline, capturedAt: capture, totalIn: totalIn, totalOut: totalOut)
        } else { candidate = .network(interfaces: baseline, capturedAt: capture, totalIn: totalIn!, totalOut: totalOut!) }
        return try result(request, capture, wall, fields: [("network.download-rate", .bytesPerSecond, measuring ? .measuring : sample(down)), ("network.upload-rate", .bytesPerSecond, measuring ? .measuring : sample(up))], detail: .networkTraffic(detail), state: candidate)
    }
    private func networkInterface(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        var addresses: [String: String] = [:]
        if let list = operations.interfaceList() {
            defer { operations.freeInterfaces(list.owner) }
            var cursor = list.first, count = 0
            while let item = cursor {
                count += 1; guard count <= 1024 else { throw ReadError.oversized }
                guard let address = operations.interfaceRead(item) else { throw ReadError.failed }
                guard let name = label(address.name) else { throw ReadError.failed }
                if address.family == UInt8(AF_INET), let ip = label(operations.numericAddress(address.address)), addresses[name] == nil { addresses[name] = ip }
                cursor = operations.interfaceNext(item)
            }
        }
        var name: String?, router: String?
        if let global = operations.scGlobal() {
            defer { operations.release(global.token) }
            let raw = string(dictionary(global.value)?["PrimaryInterface"])
            name = label(raw); if raw != nil && name == nil { throw ReadError.failed }
            // The default gateway, for the network popover's pings; anything else is no router.
            router = label(string(dictionary(global.value)?["Router"]))
        }
        name = name ?? addresses.keys.filter { $0.hasPrefix("en") }.sorted().first
        var display: String?, partial = false, kind: NetworkConnectionKind?
        if let interfaces = operations.scInterfaces() {
            defer { operations.release(interfaces.owner) }
            guard interfaces.count >= 0 else { throw ReadError.failed }
            guard interfaces.count <= 1024 else { throw ReadError.oversized }
            for i in 0..<interfaces.count {
                guard let item = operations.scInterface(interfaces.owner, i) else { throw ReadError.failed }
                if let raw = item.bsdName, label(raw) == nil { throw ReadError.failed }
                if item.bsdName == name {
                    display = label(item.displayName); partial = item.displayName != nil && display == nil
                    // kSCNetworkInterfaceTypeIEEE80211 and kSCNetworkInterfaceTypeEthernet; any other type is
                    // another kind, and no type leaves the kind unknown.
                    kind = item.interfaceType.map { $0 == "IEEE80211" ? .wifi : $0 == "Ethernet" ? .ethernet : .other }
                    break
                }
            }
        }
        guard let detail = NetworkInterfaceDetail(bsdName: name, displayName: display, ipv4: name.flatMap { addresses[$0] }, router: router, kind: kind) else { throw ReadError.failed }
        return try result(request, capture, wall, detail: .networkInterface(detail), partial: partial)
    }
    private func shell(_ path: String, _ args: [String]) throws -> Data {
        guard let data = operations.shell(path, args, 10, 1 << 20) else { throw ReadError.failed }
        guard data.count <= 1 << 20 else { throw ReadError.oversized }; return data
    }
    private func processes(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        let data = try shell("/bin/ps", Self.processArguments)
        guard let text = String(data: data, encoding: .utf8) else { throw ReadError.failed }
        // Columns come from ps's header line; COMM is last because a name may hold spaces.
        // Without PID and TIME a row still parses, with ps's own %CPU estimate.
        var columns = ["PID", "%CPU", "TIME", "RSS", "COMM"], header = true
        var rows: [(comm: String, name: String, estimate: FiniteNumber, bytes: UInt64, key: String?, seconds: Double?, pid: Int32?)] = []
        var partial = false
        text.enumerateLines { line, _ in
            if header {
                let names = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if names.last == "COMM", names.contains("%CPU"), names.contains("RSS") { columns = names; header = false; return }
            }
            let pieces = line.split(maxSplits: columns.count - 1, whereSeparator: { $0.isWhitespace })
            guard pieces.count == columns.count else { return }
            func field(_ name: String) -> Substring? { columns.firstIndex(of: name).map { pieces[$0] } }
            guard let rawCPU = field("%CPU"), let raw = Double(rawCPU),
                  let value = self.finite(raw, in: 0...Double.greatestFiniteMagnitude),
                  let rss = field("RSS"), rss.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let kib = UInt64(rss) else { return }
            let (bytes, overflow) = kib.multipliedReportingOverflow(by: 1024)
            guard !overflow else { return }
            // COMM is the full path (B7): the name is its last part, and only the name is a label.
            // Paths run longer than a label (321 characters seen), up to the 4 × MAXPATHLEN proc_pidpath allows.
            let comm = String(pieces[columns.count - 1]).trimmingCharacters(in: .whitespaces)
            guard comm.utf8.count <= 4 * Int(MAXPATHLEN) else { partial = true; return }
            let rawName = comm.contains("/") ? (comm as NSString).lastPathComponent : comm
            guard let name = self.label(rawName), !name.isEmpty else { partial = true; return }
            // The pid with the full path, so a reused pid running another program starts over
            // (this closes the limit Codex found in PR #313, when `-c` kept only the file name).
            let pid = field("PID").flatMap { Int32($0) }
            let key = pid.map { "\($0) \(comm)" }
            rows.append((comm, name, value, bytes, key, field("TIME").flatMap { ProcessCPURates.seconds($0) }, pid))
        }
        var times: [String: Double] = [:]
        for row in rows { if let key = row.key, let seconds = row.seconds { times[key] = seconds } }
        let live = cpuRates.update(times, at: capture)
        let members: [ProcessRecord] = rows.compactMap { row in
            let percent = row.key.flatMap { live[$0] }.flatMap { self.finite($0, in: 0...Double.greatestFiniteMagnitude) }
            let group = ProcessGrouping.group(path: row.comm, name: row.name, home: home)
            guard let hint = self.label(group.hint) else { partial = true; return nil }
            guard let record = ProcessRecord(rawExecutableName: hint, cpuPercent: percent ?? row.estimate, rssBytes: row.bytes, pid: row.pid,
                                             groupKey: group.key, kind: group.kind) else { partial = true; return nil }
            return record
        }
        // Group before ranking, so an app's helpers count together; ps's CPU order is kept on ties.
        let records = ProcessGrouping.merge(members)
        if records.count < Set(members.compactMap(\.groupKey)).count { partial = true }
        // Parse the entire bounded stdout before selecting either ranking. The
        // ps CPU order is kept on ties; RSS never starts from the CPU shortlist.
        let indexed = records.enumerated()
        let cpu = indexed.sorted {
            let left = $0.element.cpuPercent.value, right = $1.element.cpuPercent.value
            return left == right ? $0.offset < $1.offset : left > right
        }.prefix(5).map(\.element)
        let memory = indexed.filter { $0.element.rssBytes != nil }.sorted {
            let left = $0.element.rssBytes!, right = $1.element.rssBytes!
            return left == right ? $0.offset < $1.offset : left > right
        }.prefix(5).map(\.element)
        guard let detail = ProcessDetail(records: cpu, memoryRecords: memory) else { throw ReadError.failed }
        return try result(request, capture, wall, detail: .processes(detail), partial: partial)
    }
    private func sensors(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        if !sensorsInitialized {
            sensorsInitialized = true
            try initializeHID()
            initializeSMC()
        }
        var cpu: [Double] = [], ssd: [Double] = [], battery: [Double] = []
        for reading in hidReadings() {
            if reading.name.hasPrefix("PMU tdie") { cpu.append(reading.celsius) }
            if reading.name.hasPrefix("NAND") { ssd.append(reading.celsius) }
            if reading.name.lowercased().contains("battery") { battery.append(reading.celsius) }
        }
        func average(_ values: [Double]) -> FiniteNumber? { values.isEmpty ? nil : finite(values.reduce(0, +) / Double(values.count)) }
        let fans = smcFans()
        let maximum = finite(cpu.max())
        // SSD and battery show their hottest sensor, as the CPU maximum does.
        guard let detail = SensorsDetail(hidCapability: hidAvailable ? .available : .unavailable, cpuMaximum: maximum, cpuAverage: average(cpu), ssd: finite(ssd.max()), battery: finite(battery.max()), fans: fans) else { throw ReadError.failed }
        return try result(request, capture, wall, fields: [("sensors.temperature", .celsius, sample(maximum)), ("sensors.fan-speed", .count, sample(fans.first?.rpm))], detail: .sensors(detail), partial: hidPartial)
    }
    private func smcFans() -> [FanRecord] {
        var fans: [FanRecord] = []
        if let connection = smcConnection, let rawCount = smcNumber(connection, "FNum"), rawCount.isFinite, (1...9).contains(rawCount), let count = Int(exactly: rawCount.rounded()) {
            for i in 0..<count {
                guard let rpm = finite(smcNumber(connection, "F\(i)Ac"), in: 0...100000) else { continue }
                let maximum = finite(smcNumber(connection, "F\(i)Mx"), in: 0...100000)
                if let fan = FanRecord(rpm: rpm, maximum: maximum) { fans.append(fan) }
            }
        }
        return fans
    }
    public func compatibilitySMCFans() -> [FanRecord] {
        guard !closed else { return [] }
        initializeSMC(); return smcFans()
    }
    public func compatibilityHIDReload() {
        guard !closed else { return }
        sensorsInitialized = true
        do {
            if let client = hidClient { try loadHIDServices(client) }
            else { try initializeHID() }
        } catch { closeHID() }
    }
    public func compatibilitySwap() -> MemorySwap? {
        guard !closed, let swap: xsw_usage = scalar("vm.swapusage", as: xsw_usage.self) else { return nil }
        return MemorySwap(used: swap.xsu_used, total: swap.xsu_total)
    }
    private func initializeHID() throws {
        guard hidClient == nil else { return }
        hidAvailable = false
        hidLibrary = operations.hidOpen()
        if let library = hidLibrary {
            hidClient = operations.hidCreateClient(library)
            hidAvailable = hidClient != nil
            if let client = hidClient {
                do { try loadHIDServices(client) }
                catch { closeHID(); throw error }
            } else { closeHID() }
        }
    }
    private func initializeSMC() {
        guard smcConnection == nil else { return }
        if let service = operations.smcService() {
            defer { operations.release(service) }
            smcConnection = operations.smcOpen(service)
        }
    }
    private func hidReadings() -> [(name: String, celsius: Double)] {
        hidServices.compactMap { service, name in
            guard let event = operations.hidEvent(service) else { return nil }
            defer { operations.release(event) }
            let value = operations.hidTemperature(event)
            guard value.isFinite, value > -40, value < 150 else { return nil }
            return (name, value)
        }
    }
    public func compatibilityHIDReadings() -> [(name: String, celsius: Double)] {
        guard !closed else { return [] }
        if !sensorsInitialized { sensorsInitialized = true; try? initializeHID() }
        return hidReadings()
    }
    public func compatibilitySMCRead(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard !closed else { return nil }
        initializeSMC()
        guard let connection = smcConnection, let (type, bytes) = smcRaw(connection, key) else { return nil }
        let name = String(bytes: (0..<4).map { UInt8((type >> (24 - 8 * $0)) & 0xff) }, encoding: .ascii) ?? "?"
        return (name, Array(bytes))
    }
    public func compatibilitySMCNumber(_ key: String) -> Double? {
        guard !closed else { return nil }
        initializeSMC()
        return smcConnection.flatMap { smcNumber($0, key) }
    }
    public func compatibilityTopology() -> (levels: [CPULevel], verified: Bool) {
        guard !closed else { return ([], false) }
        let host = operations.host(); defer { operations.releaseHost(host) }
        guard let buffer = operations.cpuInfo(host) else { return ([], false) }
        defer { operations.releaseCPU(buffer.token, buffer.cellCount) }
        guard buffer.cpuCount > 0, buffer.cpuCount <= 1024 else { return ([], false) }
        return (try? topology(buffer.cpuCount)) ?? ([], false)
    }
    public func compatibilityDetail(_ source: SourceID, kind: DetailKind) -> ModuleDetail? {
        guard let request = RichAcquisitionRequest(source: source, acquisitionID: 1, generation: 0, metrics: [], details: [kind]),
              case .result(let result) = read(request, state: .unchanged, capture: ProcessInfo.processInfo.systemUptime,
                                             wall: Date(), cancelled: { false }).outcome,
              let detail = result.details.first else { return nil }
        switch detail.state { case .available(let value), .stale(let value): return value; default: return nil }
    }
    private func smcRaw(_ connection: UInt64, _ key: String) -> (type: UInt32, bytes: Data)? {
        var input = Data(repeating: 0, count: 80)
        func put(_ value: UInt32, at offset: Int) { var value = value; withUnsafeBytes(of: &value) { input.replaceSubrange(offset..<(offset+4), with: $0) } }
        func call() -> Data? {
            guard case .success(let data, let returned) = operations.smcCall(connection, input), returned == 80, data.count >= 80, data[40] == 0 else { return nil }; return data
        }
        put(key.utf8.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }, at: 0); input[42] = 9
        guard let info = call() else { return nil }
        let size = info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self) }
        let type = info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: UInt32.self) }
        guard size > 0, size <= 32 else { return nil }
        put(size, at: 28); input[42] = 5
        guard let body = call() else { return nil }
        let bytes = Data(body[48..<(48+Int(size))])
        return (type, bytes)
    }
    private func smcNumber(_ connection: UInt64, _ key: String) -> Double? {
        guard let (type, bytes) = smcRaw(connection, key) else { return nil }
        let size = bytes.count
        switch type {
        case 0x666c7420 where size == 4: return Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case 0x66706532 where size == 2: return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4
        case 0x75693820 where size == 1: return Double(bytes[0])
        case 0x75693136 where size == 2: return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
        case 0x75693332 where size == 4: return Double(bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        default: return nil
        }
    }
    private func charge(_ request: RichAcquisitionRequest, _ state: ModuleProposedState, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        var presence: BatteryPresence = .unknown, percent: FiniteNumber?, charging: Bool?
        var powerSource: PowerSourceState?, timeRemaining: BatteryTimeEstimate?
        if let snapshot = operations.powerSnapshot() {
            defer { operations.release(snapshot) }
            if let list = operations.powerList(snapshot) {
                defer { operations.release(list.owner) }
                guard list.count >= 0 else { throw ReadError.failed }
                guard list.count <= 1024 else { throw ReadError.oversized }
                presence = .absent
                for i in 0..<list.count {
                    guard let item = operations.powerItem(list.owner, i), let description = dictionary(operations.powerDescription(snapshot, item)) else { presence = .unknown; continue }
                    guard string(description["Type"]) == "InternalBattery" else { continue }
                    // macOS can list an internal battery that is not physically there.
                    if case .number(let n) = description["Is Present"], CFGetTypeID(n) == CFBooleanGetTypeID(), !n.boolValue { continue }
                    presence = .present
                    if case .number(let n) = description["Is Charging"], CFGetTypeID(n) == CFBooleanGetTypeID() { charging = n.boolValue }
                    if let current = signed(description["Current Capacity"]), let maximum = signed(description["Max Capacity"]), maximum > 0 {
                        let ratio = Double(current) / Double(maximum) * 100
                        if ratio.isFinite, (0...200).contains(ratio), let rounded = Int(exactly: ratio.rounded()) { percent = finite(Double(min(rounded, 100))) }
                    }
                    switch string(description["Power Source State"]) {
                    case "AC Power": powerSource = .adapter
                    case "Battery Power": powerSource = .battery
                    default: powerSource = nil
                    }
                    timeRemaining = estimate(description, source: powerSource, charging: charging)
                    break
                }
            }
        }
        // The charger and the smart battery are only consulted when a battery is present.
        var adapterWatts: UInt32?, adapterMillivolts: UInt32?, adapterMilliamps: UInt32?
        var battery = SmartBatteryCharge()
        if presence == .present {
            if powerSource == .adapter, let adapter = dictionary(operations.powerAdapter()) {
                adapterWatts = unsigned(adapter["Watts"]).flatMap { (1...1_000).contains($0) ? UInt32($0) : nil }
                adapterMillivolts = bounded(adapter["AdapterVoltage"], 1...100_000)
                adapterMilliamps = bounded(adapter["Current"], 1...100_000)
            }
            battery = smartBatteryCharge()
        }
        let prior: Int; if case .battery(let count) = state { prior = count } else { prior = 0 }
        let next = presence == .absent ? min(2, prior + 1) : 0
        guard let detail = BatteryChargeDetail(presence: presence, chargePercent: percent, charging: charging,
                                               powerSource: powerSource, timeRemaining: timeRemaining,
                                               adapterWatts: adapterWatts, livePowerWatts: battery.livePower,
                                               remainingCapacityMilliampHours: battery.remaining, fullChargeCapacityMilliampHours: battery.full,
                                               voltageMillivolts: battery.millivolts, currentMilliamps: battery.milliamps,
                                               systemPowerMilliwatts: battery.systemPower, adapterVoltageMillivolts: adapterMillivolts,
                                               adapterCurrentMilliamps: adapterMilliamps) else { throw ReadError.failed }
        return try result(request, capture, wall, fields: [("battery.charge", .percent, sample(percent))], detail: .batteryCharge(detail), state: .battery(acceptedAbsentCount: next))
    }
    /// macOS's own estimate: time to empty on battery, time to full while charging.
    /// -1 means macOS is still calculating; 0 or a missing key means no estimate.
    private func estimate(_ description: [String: NativeValue], source: PowerSourceState?, charging: Bool?) -> BatteryTimeEstimate? {
        let key: String, direction: BatteryTimeEstimate.Direction
        switch (source, charging) {
        case (.battery?, _): (key, direction) = ("Time to Empty", .untilEmpty)
        case (.adapter?, true?): (key, direction) = ("Time to Full Charge", .untilFull)
        default: return nil
        }
        guard let minutes = signed(description[key]) else { return nil }
        if minutes == -1 { return BatteryTimeEstimate(direction: direction, minutes: nil) }
        return UInt32(exactly: minutes).flatMap { $0 > 0 ? BatteryTimeEstimate(direction: direction, minutes: $0) : nil }
    }
    private struct SmartBatteryCharge {
        var livePower: FiniteNumber?, millivolts: UInt32?, milliamps: Int32?
        var remaining: UInt32?, full: UInt32?, systemPower: UInt32?
    }
    /// One smart-battery walk. Measured battery power is millivolts × signed milliamps; the
    /// instant current follows a plug or unplug at once, the averaged one lags by seconds.
    /// The charge left and a full charge (mAh) and the Mac's power use (mW) come from the
    /// two allow-listed dictionaries. A value outside its bound is dropped, never the reading.
    private func smartBatteryCharge() -> SmartBatteryCharge {
        var reading = SmartBatteryCharge()
        guard let iterator = operations.ioIterator("AppleSmartBattery") else { return reading }
        defer { operations.release(iterator) }
        guard let entry = operations.ioNext(iterator) else { return reading }
        defer { operations.release(entry) }
        let millivolts = unsigned(property(entry, "Voltage"))
        let milliamps = signed(property(entry, "InstantAmperage")) ?? signed(property(entry, "Amperage"))
        if let millivolts, millivolts <= 100_000, let milliamps {
            reading.livePower = finite(Double(millivolts) * Double(milliamps) / 1_000_000, in: -1_000...1_000)
        }
        reading.millivolts = millivolts.flatMap { (1...100_000).contains($0) ? UInt32($0) : nil }
        reading.milliamps = milliamps.flatMap { (-100_000...100_000).contains($0) ? Int32($0) : nil }
        let capacities = dictionary(property(entry, "BatteryData"))
        reading.remaining = bounded(capacities?["RemainingCapacity"], 0...1_000_000)
        reading.full = bounded(capacities?["FullChargeCapacity"], 1...1_000_000)
        reading.systemPower = bounded(dictionary(property(entry, "PowerTelemetryData"))?["SystemPowerIn"], 0...1_000_000)
        return reading
    }
    private func bounded(_ value: NativeValue?, _ range: ClosedRange<UInt64>) -> UInt32? {
        unsigned(value).flatMap { range.contains($0) ? UInt32(exactly: $0) : nil }
    }
    private func health(_ request: RichAcquisitionRequest, _ capture: Double, _ wall: Date) throws -> ModuleAcquisitionCandidate {
        let fields: [String: Any]?
        do { fields = try profilerHealth() }
        catch ReadError.oversized { throw ReadError.oversized }
        catch { fields = nil }
        let cycles = (fields?["sppower_battery_cycle_count"] as? NSNumber)
            .flatMap { unsigned(.number($0)) }.flatMap { $0 <= 100000 ? UInt32(exactly: $0) : nil }
        let rawCondition = fields?["sppower_battery_health"] as? String
        let rawCapacity = fields?["sppower_battery_health_maximum_capacity"]
        var capacity: FiniteNumber?
        var capacityText: String?
        var source: CapacitySource = .macOS
        if let text = rawCapacity as? String, let value = BatteryCapacityEstimate.percent(from: text) {
            capacity = value
            capacityText = text
        } else if let n = rawCapacity as? NSNumber, let value = number(.number(n))
            .flatMap({ BatteryCapacityEstimate.percent($0.doubleValue) }) {
            capacity = value
            capacityText = BatteryCapacityEstimate.displayText(for: value.value)
        }
        // One walk gives the design capacity, and the estimate when macOS has no figure. Without
        // a figure its failure fails the reading as before; with one, only the design capacity is lost.
        let registry: SmartBatteryCapacities?
        do { registry = try smartBatteryCapacities() } catch { if capacity == nil { throw error }; registry = nil }
        if capacity == nil {
            capacity = registry?.estimate
            capacityText = capacity.flatMap { BatteryCapacityEstimate.displayText(for: $0.value) }
            source = .estimate
        }
        let condition = label(rawCondition)
        guard let detail = BatteryHealthDetail(presence: fields != nil || capacity != nil ? .present : .unknown,
                cycles: cycles, rawCondition: condition, rawMaximumCapacity: capacityText,
                capacitySource: capacityText == nil ? nil : source,
                designCapacityMilliampHours: registry?.designMilliampHours) else { throw ReadError.failed }
        return try result(request, capture, wall, fields: [
            ("battery.cycles", .count, sample(cycles.flatMap { finite(Double($0)) })),
            ("battery.health", .percent, sample(capacity))], detail: .batteryHealth(detail),
            partial: rawCondition != nil && condition == nil)
    }

    private struct SmartBatteryCapacities { var estimate: FiniteNumber?, designMilliampHours: UInt32? }
    /// Reads only a present internal battery, with the same injected ownership boundaries as charge:
    /// the capacity estimate (nominal ÷ design) and the design capacity in mAh.
    private func smartBatteryCapacities() throws -> SmartBatteryCapacities? {
        guard let snapshot = operations.powerSnapshot() else { return nil }
        defer { operations.release(snapshot) }
        guard let list = operations.powerList(snapshot) else { return nil }
        defer { operations.release(list.owner) }
        guard list.count >= 0 else { return nil }
        guard list.count <= 1024 else { throw ReadError.oversized }
        var present = false
        for i in 0..<list.count {
            guard let item = operations.powerItem(list.owner, i),
                  let description = dictionary(operations.powerDescription(snapshot, item)),
                  string(description["Type"]) == "InternalBattery" else { continue }
            if case .number(let n) = description["Is Present"],
               CFGetTypeID(n) == CFBooleanGetTypeID(), !n.boolValue { continue }
            present = true
            break
        }
        guard present, let iterator = operations.ioIterator("AppleSmartBattery") else { return nil }
        defer { operations.release(iterator) }
        guard let entry = operations.ioNext(iterator) else { return nil }
        defer { operations.release(entry) }
        // macOS 27 keeps both only under BatteryData; the native boundary bridges just its four capacities.
        var batteryData: [String: NativeValue]?
        func capacity(_ key: String) -> Double? {
            if let value = number(property(entry, key))?.doubleValue { return value }
            if batteryData == nil { batteryData = dictionary(property(entry, "BatteryData")) ?? [:] }
            return number(batteryData?[key])?.doubleValue
        }
        let nominal = capacity("NominalChargeCapacity"), design = capacity("DesignCapacity")
        var result = SmartBatteryCapacities()
        if let nominal, let design, nominal.isFinite, design.isFinite, nominal > 0, design > 0 {
            result.estimate = BatteryCapacityEstimate.percent(nominal / design * 100)
        }
        result.designMilliampHours = design.flatMap { (1...1_000_000).contains($0) ? UInt32(exactly: $0) : nil }
        return result
    }

    /// Bounds the command output, JSON depth and entry count before extracting the health fields.
    private func profilerHealth() throws -> [String: Any] {
        let data = try shell("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"])
        // Bound nesting before Foundation decoding; quoted braces are not structure.
        var depth = 0, quoted = false, escaped = false
        for byte in data {
            if quoted { if escaped { escaped = false } else if byte == 92 { escaped = true } else if byte == 34 { quoted = false }; continue }
            if byte == 34 { quoted = true }
            else if byte == 91 || byte == 123 { depth += 1; guard depth <= 32 else { throw ReadError.oversized } }
            else if byte == 93 || byte == 125 { depth -= 1 }
        }
        let decoded = try JSONSerialization.jsonObject(with: data)
        var entries = 0
        func bounded(_ value: Any) throws {
            if let array = value as? [Any] { entries += array.count; guard entries <= 4096 else { throw ReadError.oversized }; for child in array { try bounded(child) } }
            else if let dictionary = value as? [String: Any] { entries += dictionary.count; guard entries <= 4096 else { throw ReadError.oversized }; for child in dictionary.values { try bounded(child) } }
        }
        try bounded(decoded)
        guard let root = decoded as? [String: Any], let items = root["SPPowerDataType"] as? [[String: Any]],
              let battery = items.first(where: { $0["_name"] as? String == "spbattery_information" }),
              let health = battery["sppower_battery_health_info"] as? [String: Any] else { throw ReadError.failed }
        return health
    }

}

// MARK: - Mechanical bindings to the original native APIs
extension NativeOperations {
    /// Allocates an empty ownership table only. Native calls begin on the family worker.
    public static func live() -> NativeOperations { NativeLiveBindings().operations() }
}
extension ModuleSourceSet {
    public static func live(clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
                            wallClock: @escaping () -> Date = Date.init) -> ModuleSourceSet {
        let readers = Dictionary(uniqueKeysWithValues: ModuleCategory.allCases.map { ($0, ModuleNativeReaders(operations: .live())) })
        func category(_ source: SourceID) -> ModuleCategory {
            switch source {
            case .cpuFast, .processDetail: return .cpu
            case .gpuFast: return .gpu
            case .memoryFast: return .ram
            case .diskFast, .diskCapacity: return .disk
            case .networkFast, .networkDetail: return .network
            case .sensors: return .sensors
            case .batteryCharge, .batteryHealth: return .battery
            }
        }
        return ModuleSourceSet(clock: clock, wallClock: wallClock, acquire: { request, state, capture, wall, cancelled in
            readers[category(request.source)]!.read(request, state: state, capture: capture, wall: wall, cancelled: cancelled)
        }, beforeReadAfterInvalidation: { source in
            if source == .sensors { readers[.sensors]!.reloadSensors() }
        }, onWorkerTeardown: { source in
            readers[category(source)]!.close()
        })
    }
}

/// All state belongs to exactly one reader/family. Owned CF objects, IOKit handles,
/// kernel buffers, borrowed array items and libraries have distinct representations.
/// The only keys a dictionary property may bring out of the registry. Anything
/// else in it, such as a battery's serial number, is never bridged.
enum NativePropertyKeys {
    static func nested(_ key: String) -> [String] {
        switch key {
        case "PerformanceStatistics": return ["Device Utilization %", "Renderer Utilization %", "Tiler Utilization %", "In use system memory"]
        case "Statistics": return ["Bytes (Read)", "Bytes (Write)", "Operations (Read)", "Operations (Write)",
                                   "Errors (Read)", "Errors (Write)", "Retries (Read)", "Retries (Write)"]
        case "BatteryData": return ["DesignCapacity", "NominalChargeCapacity", "FullChargeCapacity", "RemainingCapacity"]
        case "PowerTelemetryData": return ["SystemPowerIn"]
        default: return []
        }
    }
    /// The only charger details bridged from `IOPSCopyExternalPowerAdapterDetails`.
    static let powerAdapter = ["Watts", "AdapterVoltage", "Current"]
    /// Looks up only `keys` in a registry dictionary and bridges just their values.
    static func pick(_ dictionary: CFDictionary, keys: [String], bridge: (AnyObject) -> NativeValue?) -> [String: NativeValue] {
        var result: [String: NativeValue] = [:]
        for name in keys {
            let key = name as CFString
            if let pointer = CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(key).toOpaque()),
               let child = bridge(Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()) { result[name] = child }
        }
        return result
    }
}

private final class NativeLiveBindings {
    private enum Owner {
        case object(AnyObject)
        case io(io_object_t)
        case cpu(processor_info_array_t, UInt32)
        case interfaces(UnsafeMutablePointer<ifaddrs>)
        case library(UnsafeMutableRawPointer)
        case connection(io_connect_t)
    }
    private struct Borrowed { let parent: UInt64; let pointer: UnsafeRawPointer }
    private var owners: [UInt64: Owner] = [:]
    private var borrowed: [UInt64: Borrowed] = [:]
    private var cursor: UInt64 = 1
    private func retain(_ owner: Owner) -> UInt64 { let id = cursor; cursor += 1; owners[id] = owner; return id }
    private func object(_ token: UInt64) -> AnyObject? {
        if case .object(let value)? = owners[token] { return value }
        if let item = borrowed[token], owners[item.parent] != nil {
            return Unmanaged<AnyObject>.fromOpaque(item.pointer).takeUnretainedValue()
        }
        return nil
    }
    private func io(_ token: UInt64) -> io_object_t? { if case .io(let value)? = owners[token] { return value }; return nil }
    private func release(_ token: UInt64) {
        borrowed = borrowed.filter { $0.value.parent != token }
        if case .io(let value)? = owners.removeValue(forKey: token) { IOObjectRelease(value) }
    }
    private func array(_ token: UInt64) -> CFArray? {
        guard let value = object(token), CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        return unsafeBitCast(value, to: CFArray.self)
    }
    private func item(_ token: UInt64, _ index: Int) -> UInt64? {
        guard let array = array(token), index >= 0, index < CFArrayGetCount(array),
              let pointer = CFArrayGetValueAtIndex(array, index) else { return nil }
        let id = cursor; cursor += 1; borrowed[id] = Borrowed(parent: token, pointer: pointer); return id
    }
    /// Bound native scalar storage before bridging it to a Swift String/Data.
    private func value(_ object: AnyObject, keys: [String] = []) -> NativeValue? {
        let type = CFGetTypeID(object)
        if type == CFNumberGetTypeID() || type == CFBooleanGetTypeID(), let number = object as? NSNumber { return .number(number) }
        if type == CFStringGetTypeID() {
            let string = unsafeBitCast(object, to: CFString.self)
            guard CFStringGetLength(string) <= 512 else { return .string(String(repeating: "x", count: 257)) }
            return .string(object as! String)
        }
        if type == CFDataGetTypeID() {
            let data = unsafeBitCast(object, to: CFData.self)
            let count = CFDataGetLength(data)
            guard count <= 1024 else { return .bytes(Data(repeating: 120, count: 1025)) }
            return .bytes(Data(bytes: CFDataGetBytePtr(data), count: count))
        }
        if type == CFDictionaryGetTypeID(), !keys.isEmpty {
            return .dictionary(NativePropertyKeys.pick(unsafeBitCast(object, to: CFDictionary.self), keys: keys) { self.value($0) })
        }
        return nil
    }
    private typealias ClientCreate = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatching = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias CopyProperty = @convention(c) (UnsafeMutableRawPointer, CFString) -> UnsafeMutableRawPointer?
    private typealias CopyEvent = @convention(c) (UnsafeMutableRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloat = @convention(c) (UnsafeMutableRawPointer, Int32) -> Double
    private struct HIDSymbols {
        let create: ClientCreate; let matching: SetMatching; let services: CopyServices
        let property: CopyProperty; let event: CopyEvent; let temperature: GetFloat
    }
    private var hid: HIDSymbols?
    private func hidOpen() -> UInt64? {
        guard let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return nil }
        func symbol<T>(_ name: String, _: T.Type) -> T? { dlsym(library, name).map { unsafeBitCast($0, to: T.self) } }
        guard let create = symbol("IOHIDEventSystemClientCreate", ClientCreate.self),
              let matching = symbol("IOHIDEventSystemClientSetMatching", SetMatching.self),
              let services = symbol("IOHIDEventSystemClientCopyServices", CopyServices.self),
              let property = symbol("IOHIDServiceClientCopyProperty", CopyProperty.self),
              let event = symbol("IOHIDServiceClientCopyEvent", CopyEvent.self),
              let temperature = symbol("IOHIDEventGetFloatValue", GetFloat.self) else { dlclose(library); return nil }
        hid = HIDSymbols(create: create, matching: matching, services: services, property: property, event: event, temperature: temperature)
        return retain(.library(library))
    }
    private func raw(_ token: UInt64) -> UnsafeMutableRawPointer? { object(token).map { Unmanaged.passUnretained($0).toOpaque() } }
    private func owned(_ pointer: UnsafeMutableRawPointer?) -> UInt64? {
        pointer.map { retain(.object(Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue())) }
    }
    private func sysctl(_ key: String, _ pointer: UnsafeMutableRawPointer?, _ length: inout Int) -> Int32 {
        if key == "route" {
            var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
            return Darwin.sysctl(&mib, UInt32(mib.count), pointer, &length, nil, 0)
        }
        return sysctlbyname(key, pointer, &length, nil, 0)
    }
    func operations() -> NativeOperations {
        NativeOperations(host: { mach_host_self() }, releaseHost: { mach_port_deallocate(mach_task_self_, $0) },
            cpuInfo: { host in
                var cpus: natural_t = 0, cells: mach_msg_type_number_t = 0
                var pointer: processor_info_array_t?
                let status = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpus, &pointer, &cells)
                guard let pointer else { return nil }
                guard status == KERN_SUCCESS else {
                    vm_deallocate(mach_task_self_, vm_address_t(bitPattern: pointer), vm_size_t(cells) * vm_size_t(MemoryLayout<integer_t>.stride)); return nil
                }
                return NativeCPUBuffer(token: self.retain(.cpu(pointer, cells)), cpuCount: cpus, cellCount: cells)
            }, copyCPU: { token, count in
                guard case .cpu(let pointer, let actual)? = self.owners[token], count == actual, count <= 4096 else { return nil }
                return (0..<Int(count)).map { UInt32(bitPattern: pointer[$0]) }
            }, releaseCPU: { token, _ in
                guard case .cpu(let pointer, let count)? = self.owners.removeValue(forKey: token) else { return }
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: pointer), vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride))
            }, vmInfo: { host in
                var stats = vm_statistics64()
                var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
                let status = withUnsafeMutablePointer(to: &stats) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) } }
                guard status == KERN_SUCCESS else { return nil }
                return NativeVMStatistics(pageSize: UInt64(vm_kernel_page_size), total: ProcessInfo.processInfo.physicalMemory,
                    internalPages: UInt64(stats.internal_page_count), purgeable: UInt64(stats.purgeable_count), wired: UInt64(stats.wire_count),
                    compressed: UInt64(stats.compressor_page_count), externalPages: UInt64(stats.external_page_count), returnedBytes: Int(count) * MemoryLayout<integer_t>.size)
            }, loadAverage: {
                var values = [Double](repeating: 0, count: 3); return getloadavg(&values, 3) == 3 ? values : []
            }, sysctlSize: { key in
                var length = 0; return self.sysctl(key, nil, &length) == 0 ? length : nil
            }, sysctlRead: { key, capacity in
                guard capacity > 0, capacity <= 1 << 20 else { return .failure }
                var data = Data(count: capacity), returned = capacity
                let status = data.withUnsafeMutableBytes { self.sysctl(key, $0.baseAddress, &returned) }
                guard status == 0 else { return errno == ENOMEM ? .noMemory : .failure }
                return .success(data, returnedLength: returned)
            }, ioEntry: { path in
                let entry = IORegistryEntryFromPath(kIOMainPortDefault, path); return entry == 0 ? nil : self.retain(.io(entry))
            }, ioChildren: { token, plane in
                guard let entry = self.io(token) else { return nil }; var iterator: io_iterator_t = 0
                guard IORegistryEntryGetChildIterator(entry, plane, &iterator) == KERN_SUCCESS else { return nil }; return self.retain(.io(iterator))
            }, ioIterator: { name in
                var iterator: io_iterator_t = 0
                guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS else { return nil }; return self.retain(.io(iterator))
            }, ioNext: { token in
                guard let iterator = self.io(token) else { return nil }; let entry = IOIteratorNext(iterator); return entry == 0 ? nil : self.retain(.io(entry))
            }, ioIdentity: { token in
                guard let entry = self.io(token) else { return nil }; var id: UInt64 = 0
                return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? id : nil
            }, ioProperty: { token, key in
                guard let entry = self.io(token), let object = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
                      let value = self.value(object, keys: NativePropertyKeys.nested(key)) else { return nil }
                return NativeOwnedValue(self.retain(.object(object)), value)
            }, release: { self.release($0) }, powerSnapshot: {
                IOPSCopyPowerSourcesInfo().map { self.retain(.object($0.takeRetainedValue())) }
            }, powerList: { token in
                guard let snapshot = self.object(token), let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() else { return nil }
                return (self.retain(.object(list)), CFArrayGetCount(list))
            }, powerItem: { self.item($0, $1) }, powerDescription: { snapshotToken, sourceToken in
                guard let snapshot = self.object(snapshotToken), let source = self.object(sourceToken),
                      let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() else { return nil }
                return self.value(description, keys: ["Type", "Is Present", "Is Charging", "Current Capacity", "Max Capacity",
                                                      "Power Source State", "Time to Empty", "Time to Full Charge"])
            }, powerAdapter: {
                guard let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() else { return nil }
                return self.value(details, keys: NativePropertyKeys.powerAdapter)
            }, volume: { important in
                let keys: Set<URLResourceKey> = important ? [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeLocalizedNameKey]
                    : [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeLocalizedNameKey]
                guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys) else { return nil }
                return NativeVolumeValues(total: values.volumeTotalCapacity.map(Int64.init), importantAvailable: values.volumeAvailableCapacityForImportantUsage,
                                          available: values.volumeAvailableCapacity.map(Int64.init), name: values.volumeLocalizedName)
            }, statFS: {
                var fs = statfs(); guard statfs("/", &fs) == 0 else { return nil }
                return NativeStatFS(blocks: UInt64(fs.f_blocks), availableBlocks: UInt64(fs.f_bavail), blockSize: UInt64(fs.f_bsize))
            }, interfaceList: {
                var first: UnsafeMutablePointer<ifaddrs>?
                guard getifaddrs(&first) == 0 else { return nil }
                guard let first else { return nil }
                let owner = self.retain(.interfaces(first)); return (owner, UInt64(UInt(bitPattern: first)))
            }, interfaceRead: { token in
                guard let pointer = UnsafePointer<ifaddrs>(bitPattern: UInt(token)), let name = pointer.pointee.ifa_name else { return nil }
                let count = strnlen(name, Int(IF_NAMESIZE)); guard count < Int(IF_NAMESIZE), let text = String(bytes: UnsafeRawBufferPointer(start: name, count: count), encoding: .utf8) else { return nil }
                guard let address = pointer.pointee.ifa_addr else { return NativeInterfaceAddress(name: text, family: 0, address: Data()) }
                let size = Int(address.pointee.sa_len)
                guard size >= 2, size <= MemoryLayout<sockaddr_storage>.size else { return nil }
                return NativeInterfaceAddress(name: text, family: address.pointee.sa_family, address: Data(bytes: address, count: size))
            }, interfaceNext: { token in
                UnsafePointer<ifaddrs>(bitPattern: UInt(token))?.pointee.ifa_next.map { UInt64(UInt(bitPattern: $0)) }
            }, freeInterfaces: { token in
                if case .interfaces(let pointer)? = self.owners.removeValue(forKey: token) { freeifaddrs(pointer) }
            }, numericAddress: { data in
                guard data.count >= MemoryLayout<sockaddr_in>.size, data.count <= MemoryLayout<sockaddr_storage>.size else { return nil }
                var storage = sockaddr_storage(); _ = withUnsafeMutableBytes(of: &storage) { data.copyBytes(to: $0) }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) } }
                return status == 0 ? String(cString: host) : nil
            }, scGlobal: {
                guard let store = SCDynamicStoreCreate(nil, "com.bysamra.Haris" as CFString, nil, nil),
                      let object = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString),
                      let value = self.value(object, keys: ["PrimaryInterface", "Router"]) else { return nil }
                return NativeOwnedValue(self.retain(.object(object)), value)
            }, scInterfaces: {
                let array = SCNetworkInterfaceCopyAll()
                return (self.retain(.object(array)), CFArrayGetCount(array))
            }, scInterface: { owner, index in
                guard let token = self.item(owner, index), let object = self.object(token), CFGetTypeID(object) == SCNetworkInterfaceGetTypeID() else { return nil }
                let interface = unsafeBitCast(object, to: SCNetworkInterface.self)
                func string(_ value: CFString?) -> String? {
                    guard let value, case .string(let text)? = self.value(value) else { return nil }; return text
                }
                return NativeSCInterface(bsdName: string(SCNetworkInterfaceGetBSDName(interface)), displayName: string(SCNetworkInterfaceGetLocalizedDisplayName(interface)),
                                         interfaceType: string(SCNetworkInterfaceGetInterfaceType(interface)))
            }, hidOpen: { self.hidOpen() }, hidCreateClient: { token in
                guard case .library? = self.owners[token], let hid = self.hid, let pointer = hid.create(kCFAllocatorDefault), let client = self.owned(pointer) else { return nil }
                hid.matching(pointer, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary); return client
            }, hidServices: { token in
                guard let pointer = self.raw(token), let id = self.owned(self.hid?.services(pointer)) else { return nil }
                guard let array = self.array(id) else { self.release(id); return nil }
                return (id, CFArrayGetCount(array))
            }, hidItem: { self.item($0, $1) }, hidName: { token in
                guard let pointer = self.raw(token), let id = self.owned(self.hid?.property(pointer, "Product" as CFString)) else { return nil }
                guard let object = self.object(id), let value = self.value(object) else { self.release(id); return nil }
                return NativeOwnedValue(id, value)
            }, hidEvent: { token in
                guard let pointer = self.raw(token) else { return nil }; return self.owned(self.hid?.event(pointer, 15, 0, 0))
            }, hidTemperature: { token in
                guard let pointer = self.raw(token), let hid = self.hid else { return .nan }; return hid.temperature(pointer, 15 << 16)
            }, hidCloseLibrary: { token in
                self.hid = nil
                if case .library(let pointer)? = self.owners.removeValue(forKey: token) { dlclose(pointer) }
            }, smcService: {
                let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC")); return service == 0 ? nil : self.retain(.io(service))
            }, smcOpen: { token in
                guard let service = self.io(token) else { return nil }; var connection: io_connect_t = 0
                guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }; return self.retain(.connection(connection))
            }, smcCall: { token, input in
                guard case .connection(let connection)? = self.owners[token], input.count == 80 else { return .failure }
                var output = Data(count: 80), size = 80
                let status = input.withUnsafeBytes { inp in output.withUnsafeMutableBytes { out in IOConnectCallStructMethod(connection, 2, inp.baseAddress, 80, out.baseAddress, &size) } }
                return status == KERN_SUCCESS ? .success(output, returnedLength: size) : .failure
            }, smcClose: { token in
                if case .connection(let connection)? = self.owners.removeValue(forKey: token) { IOServiceClose(connection) }
            }, shell: { Shell.run($0, $1, timeout: $2, maxBytes: $3) })
    }
}

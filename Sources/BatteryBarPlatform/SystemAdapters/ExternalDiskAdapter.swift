import Foundation
import BatteryBarCore
import DiskArbitration
import IOKit

public enum ExternalEjectStatus: Equatable {
    case validating, unmounting, ejecting, awaitingSystem, ejected, failed, changed, skipped
}
public struct ExternalDiskRefusal {
    public let status: Int32
    public let message: String
    public let mayBeUnmounted: Bool
    public init(status: Int32, message: String?) {
        self.status = status
        // Native text may include paths. Only allowlisted summaries cross into presentation.
        mayBeUnmounted = true
        self.message = status == Int32(kDAReturnBusy) || UInt32(bitPattern:status) == 0xc010 ? "In use by an app." : "macOS declined the request."
    }
    public static let speedTest = ExternalDiskRefusal(status: -1, summary: "A speed test is running on this disk.")
    public static let changed = ExternalDiskRefusal(status: -2, summary: "The disk changed; try again.")
    private init(status: Int32, summary: String) { self.status = status; message = summary; mayBeUnmounted = false }
}
public struct ExternalDiskOperations {
    public var snapshot: (@escaping (ExternalDiskSnapshot) -> Void) -> Void
    public var unmount: (ExternalDisk, @escaping (Bool) -> Void) -> Void
    public var eject: (ExternalDisk, @escaping (Bool) -> Void) -> Void
    public var clock: () -> TimeInterval
    public var refusalReason: () -> ExternalDiskRefusal
    public init(snapshot: @escaping (@escaping (ExternalDiskSnapshot) -> Void) -> Void,
                unmount: @escaping (ExternalDisk, @escaping (Bool) -> Void) -> Void,
                eject: @escaping (ExternalDisk, @escaping (Bool) -> Void) -> Void,
                clock: @escaping () -> TimeInterval, refusalReason: @escaping () -> ExternalDiskRefusal = { .init(status: 0, message: nil) }) {
        self.snapshot = snapshot; self.unmount = unmount; self.eject = eject; self.clock = clock; self.refusalReason = refusalReason
    }
}
/// Main-thread owner. Native callbacks must be delivered on the same thread.
public final class ExternalDiskAdapter {
    public var onChange: () -> Void = {}
    public var onRequest: () -> Void = {}
    public private(set) var statuses: [String: ExternalEjectStatus] = [:]
    public private(set) var isBusy = false
    public private(set) var reasons: [String: String] = [:]
    public private(set) var refusals: [String:ExternalDiskRefusal] = [:]
    private let operations: ExternalDiskOperations
    private var generation = UUID()
    private var pending: [ExternalDisk] = []
    private var active: ExternalDisk?
    private var stage: ExternalEjectStatus?
    private var submittedAt: TimeInterval = 0
    public init(operations: ExternalDiskOperations) { self.operations = operations }
    @discardableResult public func start(_ confirmation: ExternalDiskConfirmation) -> Bool {
        guard !isBusy, !confirmation.disks.isEmpty else { return false }
        generation = UUID(); isBusy = true; statuses = [:]; reasons = [:]; refusals = [:]; pending = confirmation.disks
        advance(); return true
    }
    public func clearResults() { if !isBusy { statuses = [:]; reasons = [:]; refusals = [:] } }
    public func stopRemaining() {
        for disk in pending { statuses[disk.id] = .skipped }
        pending = []
        if stage == .validating, let disk = active { finish(disk, .skipped, generation) }
        else { onChange() }
    }
    public func updateWatchdog() {
        guard let disk = active, stage == .validating || stage == .unmounting || stage == .ejecting,
              operations.clock() - submittedAt >= 30 else { return }
        guard statuses[disk.id] != .awaitingSystem else { return }
        statuses[disk.id] = .awaitingSystem; onChange()
    }
    private func advance() {
        guard !pending.isEmpty else { active = nil; stage = nil; isBusy = false; onChange(); return }
        let disk = pending.removeFirst(), token = generation
        active = disk; submittedAt = operations.clock(); stage = .validating; statuses[disk.id] = .validating; onChange(); onRequest()
        guard matches(disk, token, .validating) else { return }
        operations.snapshot { [self] snapshot in
            guard matches(disk, token, .validating) else { return }
            guard let current = snapshot.confirmation(for: [disk.id])?.disks.first, current == disk else {
                finish(disk, .changed, token); return
            }
            stage = .unmounting; statuses[disk.id] = .unmounting; updateWatchdog(); onChange()
            operations.unmount(disk) { [self] success in
                guard matches(disk, token, .unmounting) else { return }
                guard success else { finish(disk, .failed, token); return }
                stage = .ejecting; statuses[disk.id] = .ejecting; updateWatchdog(); onChange()
                operations.eject(disk) { [self] success in
                    guard matches(disk, token, .ejecting) else { return }
                    finish(disk, success ? .ejected : .failed, token)
                }
            }
        }
    }
    private func matches(_ disk: ExternalDisk, _ token: UUID, _ expected: ExternalEjectStatus) -> Bool {
        generation == token && active == disk && stage == expected && isBusy
    }
    private func finish(_ disk: ExternalDisk, _ outcome: ExternalEjectStatus, _ token: UUID) {
        guard generation == token, active == disk else { return }
        if outcome == .failed { let refusal=operations.refusalReason();refusals[disk.id]=refusal;reasons[disk.id]=refusal.message }
        statuses[disk.id] = outcome; active = nil; stage = nil
        advance()
    }
}

/// Parses bounded public diskutil plist evidence; unknown topology is never eligible.
public enum ExternalDiskDiscovery {
    public static func parse(list: [String: Any]?, apfs: [String: Any]?, root: [String: Any]?,
                             info: [String: [String: Any]], identity: (String) -> UInt64) -> ExternalDiskSnapshot {
        guard let rows = list?["AllDisksAndPartitions"] as? [[String: Any]] else {
            return .init(disks: [], complete: false, available: false)
        }
        let containers = apfs?["Containers"] as? [[String: Any]] ?? []
        var topology: [String: Set<String>] = [:]
        for row in rows {
            guard let id = row["DeviceIdentifier"] as? String else { continue }
            let parts = row["Partitions"] as? [[String: Any]] ?? []
            topology[id] = Set(parts.compactMap { $0["DeviceIdentifier"] as? String } + [id])
        }
        var startup: Set<String>?
        if let reference = root?["APFSContainerReference"] as? String {
            if let container = containers.first(where: { $0["ContainerReference"] as? String == reference }),
               let stores = container["PhysicalStores"] as? [[String: Any]], !stores.isEmpty {
                let resolved = stores.compactMap { store -> String? in
                    guard let id = store["DeviceIdentifier"] as? String else { return nil }
                    let owners = topology.filter { $0.value.contains(id) }.map(\.key)
                    return owners.count == 1 ? owners[0] : nil
                }
                if resolved.count == stores.count { startup = Set(resolved) }
            }
        } else if let parent = root?["ParentWholeDisk"] as? String, topology[parent] != nil {
            startup = [parent]
        } else if let id = root?["DeviceIdentifier"] as? String {
            let owners = topology.filter { $0.value.contains(id) }.map(\.key)
            if owners.count == 1 { startup = Set(owners) }
        }
        var result: [ExternalDisk] = []
        var entireList = rows.count <= 64
        for row in rows.prefix(64) {
            guard let id = row["DeviceIdentifier"] as? String else { entireList = false; continue }
            let details = info[id] ?? [:]
            if details["VirtualOrPhysical"] as? String == "Virtual" || details["BusProtocol"] as? String == "Disk Image" { continue }
            let parts: [[String: Any]]
            var complete = true
            if let children = row["Partitions"] as? [[String: Any]], !children.isEmpty { parts = children }
            else if row["VolumeName"] is String { parts = [row] }
            else { parts = []; complete = false }
            var volumes: [ExternalDiskVolume] = []
            for part in parts.prefix(257) {
                guard let partID = part["DeviceIdentifier"] as? String,
                      let content = part["Content"] as? String else { complete = false; continue }
                // Internal disks also hold ISC and Recovery stores, each the single store of its own APFS container.
                if ["Apple_APFS", "Apple_APFS_ISC", "Apple_APFS_Recovery"].contains(content) {
                    let matches = containers.filter { container in
                        (container["PhysicalStores"] as? [[String: Any]] ?? []).contains { $0["DeviceIdentifier"] as? String == partID }
                    }
                    guard matches.count == 1, let stores = matches[0]["PhysicalStores"] as? [[String: Any]], stores.count == 1,
                          let children = matches[0]["Volumes"] as? [[String: Any]], !children.isEmpty else {
                        complete = false; continue
                    }
                    for child in children.prefix(257) {
                        guard let childID = child["DeviceIdentifier"] as? String,
                              let name = child["Name"] as? String else { complete = false; continue }
                        volumes.append(.init(id: childID, name: name))
                    }
                    if children.count > 256 { complete = false }
                } else {
                    // Reject unknown storage containers rather than assuming their children are listed.
                    let direct = ["Apple_HFS", "Apple_HFSX", "Apple_HFS+", "Apple_HFSJ", "Apple_HFSXJ", "Microsoft Basic Data", "Windows_NTFS", "Windows_FAT_32", "DOS_FAT_32", "DOS_FAT_32_LBA", "ExFAT", "exFAT", "EFI", "Apple_Boot", "Apple_UFS"]
                    guard direct.contains(content) else { complete = false; continue }
                    volumes.append(.init(id: partID, name: part["VolumeName"] as? String ?? "Unnamed volume"))
                }
            }
            if parts.count > 256 { complete = false }
            let whole = details["WholeDisk"] as? Bool
            // macOS reports Apple silicon's internal SSD as "Unknown"; that counts as physical only on an internal disk.
            let physical: Bool? = whole == true ? (details["VirtualOrPhysical"] as? String).map { $0 == "Physical" || ($0 == "Unknown" && details["Internal"] as? Bool == true) } : nil
            result.append(.init(id: id, identity: identity(id), name: details["MediaName"] as? String ?? "External disk",
                                connection: details["BusProtocol"] as? String ?? "External disk", volumes: volumes,
                                external: (details["Internal"] as? Bool).map { !$0 }, physical: physical,
                                ejectable: details["Ejectable"] as? Bool, containsStartup: startup.map { $0.contains(id) },
                                volumesComplete: complete))
        }
        return .init(disks: result, complete: entireList, available: true)
    }
}

public final class ExternalDiskSystem {
    public typealias Command = (String, [String], TimeInterval, Int) -> Data?
    private let command: Command
    private let statusCommand: ((String, [String], TimeInterval, Int) -> (data: Data, status: Int32)?)?
    private let identity: (String) -> UInt64
    private let clock: () -> TimeInterval
    public init(command: @escaping Command, identity: @escaping (String) -> UInt64,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                statusCommand: ((String, [String], TimeInterval, Int) -> (data: Data, status: Int32)?)? = nil) {
        self.command = command; self.identity = identity; self.clock = clock; self.statusCommand = statusCommand
    }
    public func snapshot() -> ExternalDiskSnapshot {
        readSnapshot(deadline: clock() + 10)
    }
    private func readSnapshot(deadline: TimeInterval) -> ExternalDiskSnapshot {
        guard let listing = plist(["list", "-plist", "physical"], deadline),
              let rows = listing["AllDisksAndPartitions"] as? [[String: Any]] else {
            return .init(disks: [], complete: false, available: false)
        }
        let apfs = plist(["apfs", "list", "-plist"], deadline)
        let root = plist(["info", "-plist", "/"], deadline)
        var info: [String: [String: Any]] = [:], tokens: [String: UInt64] = [:]
        for row in rows.prefix(64) {
            guard let id = row["DeviceIdentifier"] as? String, Self.validID(id) else { continue }
            let before = identity(id)
            info[id] = plist(["info", "-plist", id], deadline)
            if before != 0, identity(id) == before { tokens[id] = before }
        }
        return ExternalDiskDiscovery.parse(list: listing, apfs: apfs, root: root, info: info, identity: { tokens[$0] ?? 0 })
    }
    private func plist(_ arguments: [String], _ deadline: TimeInterval) -> [String: Any]? {
        let remaining = min(10, deadline - clock())
        guard remaining > 0, let data = command("/usr/sbin/diskutil", arguments, remaining, 1 << 20), data.count <= 1 << 20,
              let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        return value as? [String: Any]
    }
    public func users(of disk: ExternalDisk, resolveName: (Int32) -> String? = { _ in nil }) -> DiskUsageEvidence {
        guard disk.canEject, Self.validID(disk.id) else { return DiskUsageAdapter.parse(nil) }
        let deadline = clock() + 5
        guard readSnapshot(deadline: deadline).confirmation(for: [disk.id])?.disks.first == disk else { return DiskUsageAdapter.parse(nil) }
        var mounts: [String] = []
        for volume in disk.volumes {
            guard Self.validID(volume.id), let info = plist(["info", "-plist", volume.id], deadline) else { return DiskUsageAdapter.parse(nil) }
            if let path = info["MountPoint"] as? String, !path.isEmpty {
                guard path.hasPrefix("/"), path != "/", !path.contains("\0") else { return DiskUsageAdapter.parse(nil) }
                mounts.append(path)
            }
        }
        guard !mounts.isEmpty, identity(disk.id) == disk.identity, deadline > clock() else { return DiskUsageAdapter.parse(nil) }
        let args = ["-n", "-P", "-Fpc", "+f", "--"] + mounts
        let output: Data?
        if let statusCommand {
            let value = statusCommand("/usr/sbin/lsof", args, deadline - clock(), 256 * 1024)
            output = value.flatMap { Self.acceptedUsageData(data:$0.data,status:$0.status) }
        } else { output = command("/usr/sbin/lsof", args, deadline - clock(), 256 * 1024) }
        guard identity(disk.id) == disk.identity else { return DiskUsageAdapter.parse(nil) }
        return DiskUsageAdapter.parse(output, resolveName: resolveName)
    }
    public static func usageOutput(data: Data, status: Int32) -> DiskUsageEvidence {
        DiskUsageAdapter.parse(acceptedUsageData(data:data,status:status))
    }
    private static func acceptedUsageData(data:Data,status:Int32)->Data? {
        status == 0 || (status == 1 && data.isEmpty) ? data:nil
    }
    private static func validID(_ id: String) -> Bool {
        id.count <= 64 && id.range(of: "^disk[0-9]+(s[0-9]+)*$", options: .regularExpression) != nil
    }
    public static func live() -> ExternalDiskSystem {
        .init(command: { Shell.run($0, $1, timeout: $2, maxBytes: $3) }, identity: registryIdentity, statusCommand: { Shell.runWithStatus($0, $1, timeout: $2, maxBytes: $3) })
    }
    private static func registryIdentity(_ id: String) -> UInt64 {
        guard validID(id), let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, id) else { return 0 }
        return registryIdentity(disk)
    }
    private static func registryIdentity(_ disk: DADisk) -> UInt64 {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return 0 }
        defer { IOObjectRelease(media) }
        var value: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &value) == KERN_SUCCESS ? value : 0
    }
    /// Called only after the adapter revalidates the entire confirmed snapshot.
    public static func submit(_ disk: ExternalDisk, unmount: Bool, refusal: @escaping (ExternalDiskRefusal) -> Void = { _ in }, completion: @escaping (Bool) -> Void) {
        refusal(.init(status:0,message:nil))
        guard disk.canEject, validID(disk.id), let session = DASessionCreate(kCFAllocatorDefault),
              let native = DADiskCreateFromBSDName(kCFAllocatorDefault, session, disk.id),
              registryIdentity(native) == disk.identity else { refusal(.changed); completion(false); return }
        DASessionSetDispatchQueue(session, .main)
        let box = NativeCompletion(session: session, disk: native, completion: completion, refusal: refusal)
        let context = Unmanaged.passRetained(box).toOpaque()
        if unmount {
            DADiskUnmount(native, DADiskUnmountOptions(kDADiskUnmountOptionWhole), { _, dissenter, context in
                guard let context else { return }
                let box = Unmanaged<NativeCompletion>.fromOpaque(context).takeRetainedValue()
                if let dissenter { box.refusal(.init(status: DADissenterGetStatus(dissenter), message: DADissenterGetStatusString(dissenter) as String?)) }
                box.completion(dissenter == nil)
            }, context)
        } else {
            DADiskEject(native, DADiskEjectOptions(kDADiskEjectOptionDefault), { _, dissenter, context in
                guard let context else { return }
                let box = Unmanaged<NativeCompletion>.fromOpaque(context).takeRetainedValue()
                if let dissenter { box.refusal(.init(status: DADissenterGetStatus(dissenter), message: DADissenterGetStatusString(dissenter) as String?)) }
                box.completion(dissenter == nil)
            }, context)
        }
    }
    private final class NativeCompletion {
        let session: DASession
        let disk: DADisk
        let completion: (Bool) -> Void
        let refusal: (ExternalDiskRefusal) -> Void
        init(session: DASession, disk: DADisk, completion: @escaping (Bool) -> Void, refusal: @escaping (ExternalDiskRefusal) -> Void) {
            self.session = session; self.disk = disk; self.completion = completion; self.refusal = refusal
        }
        deinit { DASessionSetDispatchQueue(session, nil) }
    }
}

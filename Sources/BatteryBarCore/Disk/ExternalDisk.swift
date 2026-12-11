import Foundation

public struct ExternalDiskVolume: Equatable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

/// Ephemeral topology evidence; identifiers are never persisted or logged.
public struct ExternalDisk: Equatable {
    public let id: String
    public let identity: UInt64
    public let name: String
    public let connection: String
    public let volumes: [ExternalDiskVolume]
    public let external: Bool?
    public let physical: Bool?
    public let ejectable: Bool?
    public let containsStartup: Bool?
    public let volumesComplete: Bool
    public init(id: String, identity: UInt64, name: String, connection: String = "External disk",
                volumes: [ExternalDiskVolume], external: Bool?, physical: Bool?, ejectable: Bool?,
                containsStartup: Bool?, volumesComplete: Bool) {
        self.id = id; self.identity = identity; self.name = name; self.connection = connection
        self.volumes = volumes; self.external = external; self.physical = physical
        self.ejectable = ejectable; self.containsStartup = containsStartup; self.volumesComplete = volumesComplete
    }
    public var canEject: Bool { unavailableReason == nil }
    public var unavailableReason: String? {
        guard external == true else { return "Not a verified external disk." }
        guard physical == true else { return "Not a verified physical disk." }
        guard ejectable == true else { return "Ejection is unavailable." }
        guard containsStartup == false else { return "Startup disk exclusion is not confirmed." }
        guard identity != 0, !id.isEmpty, volumesComplete,
              Set(volumes.map(\.id)).count == volumes.count, volumes.allSatisfy({ !$0.id.isEmpty })
        else { return "Full disk identity and volume list unavailable." }
        return nil
    }
    func withVolumes(_ volumes: [ExternalDiskVolume], complete: Bool) -> ExternalDisk {
        .init(id: id, identity: identity, name: name, connection: connection, volumes: volumes,
              external: external, physical: physical, ejectable: ejectable, containsStartup: containsStartup,
              volumesComplete: complete)
    }
}

public struct ExternalDiskSnapshot: Equatable {
    public let disks: [ExternalDisk]
    public let complete: Bool
    public let available: Bool
    public init(disks: [ExternalDisk], complete: Bool = true, available: Bool = true) {
        var remaining = 256
        let duplicateIDs = Set(Dictionary(grouping: disks, by: \.id).filter { $0.value.count > 1 }.keys)
        let duplicateTokens = Set(Dictionary(grouping: disks, by: \.identity).filter { $0.value.count > 1 }.keys)
        var bounded: [ExternalDisk] = []
        for disk in disks.prefix(64) {
            let count = min(remaining, disk.volumes.count)
            let valid = disk.volumesComplete && count == disk.volumes.count && !duplicateIDs.contains(disk.id)
                && !duplicateTokens.contains(disk.identity)
            bounded.append(disk.withVolumes(Array(disk.volumes.prefix(count)), complete: valid))
            remaining -= count
        }
        self.disks = bounded
        self.complete = complete && disks.count <= 64 && disks.reduce(0, { min(257, $0 + min(257, $1.volumes.count)) }) <= 256
            && duplicateIDs.isEmpty && duplicateTokens.isEmpty
        self.available = available
    }
    public func confirmation(for ids: [String]? = nil) -> ExternalDiskConfirmation? {
        guard available else { return nil }
        let selected: [ExternalDisk]
        if let ids {
            guard !ids.isEmpty, Set(ids).count == ids.count else { return nil }
            selected = ids.compactMap { id in disks.first { $0.id == id } }
            guard selected.count == ids.count, selected.allSatisfy(\.canEject) else { return nil }
        } else {
            guard complete else { return nil }
            selected = disks.filter(\.canEject)
        }
        guard !selected.isEmpty else { return nil }
        return ExternalDiskConfirmation(disks: selected)
    }
}

/// Captures exactly what the owner approved, not a request to rediscover targets.
public struct ExternalDiskConfirmation: Equatable {
    public let disks: [ExternalDisk]
    init(disks: [ExternalDisk]) { self.disks = disks }
}

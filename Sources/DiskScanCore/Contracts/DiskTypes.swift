import Foundation

/// The file system's own identity for an item: the same file reached by two
/// paths (a hard link) has one identity.
public struct FileIdentity: Hashable {
    public let device: UInt64
    public let inode: UInt64
    public init(device: UInt64, inode: UInt64) { self.device = device; self.inode = inode }
}

public enum DiskEntryKind: UInt8 { case file, directory, symlink, other }

/// One item as the file system describes it, without opening or following it.
public struct DiskEntry: Equatable {
    public let name: String
    public let kind: DiskEntryKind
    public let identity: FileIdentity
    /// Bytes the content claims (st_size).
    public let logical: UInt64
    /// Bytes actually allocated on this disk (st_blocks × 512).
    public let allocated: UInt64
    /// Number of names for this file (st_nlink); 1 for a folder, whose count isn't used.
    public let links: UInt32
    /// Cloud-only: the content is not on this Mac and must not be downloaded.
    public let dataless: Bool
    /// false when the item's details could not be read; its size is then unknown.
    public let readable: Bool
    /// Last content change, in seconds since 1970; nil when unknown.
    public let modified: Double?
    public init(name: String, kind: DiskEntryKind, identity: FileIdentity, logical: UInt64, allocated: UInt64,
                links: UInt32 = 1, dataless: Bool = false, readable: Bool = true, modified: Double? = nil) {
        self.name = name; self.kind = kind; self.identity = identity
        self.logical = logical; self.allocated = allocated; self.links = links
        self.dataless = dataless; self.readable = readable; self.modified = modified
    }
}

public enum DiskListingFailure: Error, Equatable {
    /// No permission to read this folder.
    case denied
    /// It no longer exists (or its disk is gone).
    case missing
    /// Reading it would download cloud content, so it was refused.
    case cloudOnly
    /// Something else is at this path now (replaced, moved or remounted), so it was not read.
    case changed
    case failed(Int32)
}

/// The only way the scanner sees the file system. Called from several worker
/// threads at once; it must never follow a symlink or download cloud data.
public protocol DiskListing: AnyObject {
    /// The path with every symlink resolved, so nothing below it needs one.
    func canonicalPath(_ path: String) throws -> String
    func entry(at path: String) throws -> DiskEntry
    /// Reads the folder only if it is still the one seen before (`identity`);
    /// otherwise throws `changed`, so a swapped path never leads outside the scope.
    func children(of path: String, expecting identity: FileIdentity) throws -> [DiskEntry]
    /// Reads at most `limit` items, stopping early once `shouldStop` returns
    /// true; `complete` is false when anything was left unread.
    func children(of path: String, expecting identity: FileIdentity, limit: Int,
                  shouldStop: () -> Bool) throws -> (entries: [DiskEntry], complete: Bool)
    /// Whether the disk holding `path` treats names that differ only in case as one.
    func ignoresCase(at path: String) -> Bool
}

extension DiskListing {
    public func ignoresCase(at path: String) -> Bool { false }
    public func children(of path: String, expecting identity: FileIdentity, limit: Int,
                         shouldStop: () -> Bool) throws -> (entries: [DiskEntry], complete: Bool) {
        var entries: [DiskEntry] = []
        for entry in try children(of: path, expecting: identity) {
            guard entries.count < limit, !shouldStop() else { return (entries, false) }
            entries.append(entry)
        }
        return (entries, true)
    }
}

/// What one scan may look at.
public struct DiskScope: Equatable {
    public let root: String
    /// Disks the scan may enter; folders on any other disk are shown, never entered.
    public let devices: Set<UInt64>
    /// Folders never entered because their content is reached another way.
    public let skipped: Set<String>
    /// Whether the disk treats names that differ only in case as one, as most Mac disks do.
    public let ignoresCase: Bool
    /// `skipped`, lowercased, for a disk that ignores case.
    private let folded: Set<String>
    public init(root: String, devices: Set<UInt64>, skipped: Set<String> = [], ignoresCase: Bool = false) {
        self.root = root; self.devices = devices; self.skipped = skipped; self.ignoresCase = ignoresCase
        folded = Set(skipped.map { $0.lowercased() })
    }
    /// Whether the folder at `path` is never entered; on a disk that ignores case, whatever the case of its name.
    public func skips(_ path: String) -> Bool { ignoresCase ? folded.contains(path.lowercased()) : skipped.contains(path) }

    /// A folder or a whole external disk: only the disk it lives on.
    /// The scope keeps the folder's real path, so no symlink is needed below it.
    public static func folder(_ path: String, listing: DiskListing) throws -> DiskScope {
        let real = try listing.canonicalPath(path)
        let entry = try listing.entry(at: real)
        guard entry.kind == .directory else { throw DiskListingFailure.failed(ENOTDIR) }
        return DiskScope(root: real, devices: [entry.identity.device], ignoresCase: listing.ignoresCase(at: real))
    }

    /// The startup disk: the system volume and its data volume, entered once
    /// through the firmlinked paths, never again through /System/Volumes/Data.
    /// Some macOS versions report both volumes with one device number, so the
    /// data volume is skipped by its path, not only by its device.
    public static let dataVolume = "/System/Volumes/Data"
    public static func startupDisk(listing: DiskListing) throws -> DiskScope {
        let system = try listing.entry(at: "/")
        guard let data = try? listing.entry(at: dataVolume), data.kind == .directory else {
            return DiskScope(root: "/", devices: [system.identity.device])
        }
        return DiskScope(root: "/", devices: [system.identity.device, data.identity.device], skipped: [dataVolume])
    }
}

/// An item in one scan. An ID from another scan, or from before a folder was
/// rescanned, no longer resolves.
public struct DiskNodeID: Hashable {
    public let index: Int32
    let version: UInt32
    /// The generation of the scan it belongs to.
    let scan: UInt64
    init(index: Int32, version: UInt32 = 0, scan: UInt64 = 0) { self.index = index; self.version = version; self.scan = scan }
}

public enum DiskNodeState: Equatable {
    /// Read completely, with everything inside it.
    case complete
    /// Read, but something inside is unknown or was not read.
    case incomplete
    /// Could not be read; its size is unknown.
    case unreadable
    /// Cloud-only; not downloaded, so its size on this Mac is unknown.
    case cloudOnly
    /// On another disk; not entered.
    case otherVolume
    /// Reached another way and counted there (a hard link or the startup data volume).
    case counted
    /// Not read because the scan stopped first.
    case notScanned
}

public struct DiskNodeSummary: Equatable {
    public let id: DiskNodeID
    public let name: String
    public let kind: DiskEntryKind
    public let state: DiskNodeState
    /// Bytes on disk for this item and everything inside it that was read.
    public let allocated: UInt64
    public let logical: UInt64
    /// Items inside (for a folder), not counting itself.
    public let files: Int
    public let folders: Int
    /// The file system identity seen by the scan, so an action can check the
    /// item at its path is still the same one.
    public internal(set) var identity = FileIdentity(device: 0, inode: 0)
}

public enum DiskScanState: Equatable {
    case scanning
    case finished
    /// Stopped by the owner or by a newer scan; what was read is kept.
    case stopped
    /// The disk went away; the result is no longer trustworthy.
    case disconnected
    /// The scope itself could not be read.
    case failed(DiskListingFailure)
}

public struct DiskScanProgress: Equatable {
    public let state: DiskScanState
    public let files: Int
    public let folders: Int
    public let unreadable: Int
    public let elapsed: Double
}

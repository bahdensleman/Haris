import Foundation
import Darwin

/// Reads folders with lstat-style calls only: never follows a symlink anywhere
/// in a path (scopes use real paths, so none is needed) and never downloads
/// cloud-only content. Paths longer than PATH_MAX are opened one folder at a
/// time, so deep trees are still read.
public final class PosixDiskListing: DiskListing {
    // <sys/stat.h> SF_DATALESS
    private static let datalessFlag: UInt32 = 0x4000_0000

    /// How a folder's entries are read: all at once with getattrlistbulk, or
    /// one fstatat per entry (the fallback for volumes without bulk reads).
    public enum Reader { case bulk, perEntry }

    private let policy: MaterializationPolicy
    private let reader: Reader
    /// The bulk call (getattrlistbulk), replaceable in tests.
    var bulkRead: (Int32, UnsafeMutablePointer<attrlist>, UnsafeMutableRawPointer, Int, UInt64) -> Int32 = {
        getattrlistbulk($0, $1, $2, $3, $4)
    }
    public init(policy: MaterializationPolicy = .system, reader: Reader = .bulk) {
        self.policy = policy
        self.reader = reader
    }

    /// Every look at the file system runs with downloading turned off for this
    /// thread, fails if that can't be guaranteed, and puts the caller's policy back.
    private func withoutDownloading<T>(_ body: () throws -> T) throws -> T {
        let previous = policy.current()
        guard policy.set(MaterializationPolicy.off) == 0 else { throw DiskListingFailure.failed(errno) }
        defer { _ = policy.set(previous) }
        return try body()
    }

    /// Unknown counts as ignoring case, as the Mac's own disks do.
    public func ignoresCase(at path: String) -> Bool {
        pathconf(path, _PC_CASE_SENSITIVE) != 1
    }

    public func canonicalPath(_ path: String) throws -> String {
        try withoutDownloading {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            if let real = realpath(path, &buffer) { return String(cString: real) }
            guard errno == ENAMETOOLONG else { throw Self.failure(errno) }
            return try Self.resolveLong(path)
        }
    }

    /// realpath for paths past PATH_MAX: walks one component at a time with
    /// descriptors, reading each symlink it meets and following at most 32.
    private static func resolveLong(_ path: String) throws -> String {
        let base = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        guard path.hasPrefix("/") else { throw DiskListingFailure.failed(EINVAL) }
        let root = open("/", base)
        guard root >= 0 else { throw failure(errno) }
        var folders: [(fd: Int32, name: String)] = [(root, "")]
        defer { for folder in folders { close(folder.fd) } }
        var remaining = path.split(separator: "/").map(String.init)
        var hops = 0
        while !remaining.isEmpty {
            let name = remaining.removeFirst()
            if name == "." { continue }
            if name == ".." {
                if folders.count > 1 { close(folders.removeLast().fd) }
                continue
            }
            let parent = folders[folders.count - 1].fd
            let next = openat(parent, name, base | O_NOFOLLOW)
            if next >= 0 { folders.append((next, name)); continue }
            let code = errno
            var info = stat()
            guard code == ELOOP || code == ENOTDIR, fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFLNK else { throw failure(code) }
            hops += 1
            guard hops <= 32 else { throw DiskListingFailure.failed(ELOOP) }
            var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlinkat(parent, name, &target, Int(PATH_MAX))
            guard length > 0 else { throw failure(errno) }
            let destination = String(decoding: target.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if destination.hasPrefix("/") {
                for folder in folders.dropFirst() { close(folder.fd) }
                folders.removeSubrange(1...)
            }
            remaining = destination.split(separator: "/").map(String.init) + remaining
        }
        return folders.count == 1 ? "/" : folders.dropFirst().reduce("") { $0 + "/" + $1.name }
    }

    public func entry(at path: String) throws -> DiskEntry {
        try withoutDownloading { try lookUp(path) }
    }

    private func lookUp(_ path: String) throws -> DiskEntry {
        var info = stat()
        if path == "/" {
            guard lstat(path, &info) == 0 else { throw Self.failure(errno) }
        } else {
            let (parent, name) = Self.split(path)
            let fd = try Self.openFolder(parent)
            defer { close(fd) }
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.failure(errno) }
        }
        let name = path == "/" ? "/" : String(path.split(separator: "/").last ?? "")
        return Self.entry(name, info)
    }

    public func children(of path: String, expecting identity: FileIdentity) throws -> [DiskEntry] {
        // Refuse rather than download: reading a cloud-only folder fails with EDEADLK.
        try withoutDownloading { try read(path, expecting: identity, limit: .max, shouldStop: { false }).entries }
    }

    public func children(of path: String, expecting identity: FileIdentity, limit: Int,
                         shouldStop: () -> Bool) throws -> (entries: [DiskEntry], complete: Bool) {
        try withoutDownloading { try read(path, expecting: identity, limit: limit, shouldStop: shouldStop) }
    }

    private func read(_ path: String, expecting identity: FileIdentity, limit: Int,
                      shouldStop: () -> Bool) throws -> (entries: [DiskEntry], complete: Bool) {
        let fd = try Self.openFolder(path)
        // A path swapped for a symlink or another mount opens something else: refuse it.
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { let code = errno; close(fd); throw Self.failure(code) }
        guard Self.identity(opened) == identity else { close(fd); throw DiskListingFailure.changed }
        if reader == .bulk {
            let bulk: (entries: [DiskEntry], complete: Bool)?
            do { bulk = try readBulk(fd, limit: limit, shouldStop: shouldStop) } catch { close(fd); throw error }
            if let bulk { close(fd); return bulk }
        }
        guard let folder = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw Self.failure(code)
        }
        defer { closedir(folder) }
        let folderFD = dirfd(folder)
        var entries: [DiskEntry] = []
        errno = 0
        while let raw = readdir(folder) {
            let name = withUnsafeBytes(of: raw.pointee.d_name) { bytes -> String in
                let length = Int(raw.pointee.d_namlen)
                return String(decoding: bytes.prefix(length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard entries.count < limit, !shouldStop() else { return (entries, false) }
            var info = stat()
            if fstatat(folderFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                entries.append(Self.entry(name, info))
            } else if errno != ENOENT {
                // Present but its details can't be read: its size is unknown, not zero.
                entries.append(DiskEntry(name: name, kind: .other, identity: FileIdentity(device: 0, inode: 0),
                                         logical: 0, allocated: 0, readable: false))
            }
            errno = 0
        }
        if errno != 0 { throw Self.failure(errno) }
        return (entries, true)
    }

    // <sys/attr.h> and <sys/vnode.h>
    private static let commonAttributes: attrgroup_t = 0x8000_0000 /* RETURNED_ATTRS */ | 0x2000_0000 /* ERROR */
        | 0x1 /* NAME */ | 0x2 /* DEVID */ | 0x8 /* OBJTYPE */ | 0x400 /* MODTIME */ | 0x4_0000 /* FLAGS */ | 0x200_0000 /* FILEID */
    /// Every common attribute an entry's values come from (all but RETURNED_ATTRS and ERROR).
    private static let requiredCommon: attrgroup_t = 0x1 | 0x2 | 0x8 | 0x400 | 0x4_0000 | 0x200_0000
    private static let directoryAttributes: attrgroup_t = 0x4 /* MOUNTSTATUS */ | 0x8 /* ALLOCSIZE */ | 0x20 /* DATALENGTH */
    // <sys/stat.h> SF_FIRMLINK; <sys/attr.h> DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER
    private static let firmlinkFlag: UInt32 = 0x0080_0000
    private static let mountStatus: UInt32 = 0x1 | 0x2
    private static let fileAttributes: attrgroup_t = 0x1 /* LINKCOUNT */ | 0x4 /* ALLOCSIZE */ | 0x200 /* DATALENGTH */
    private static let bulkBufferSize = 256 * 1024

    /// Reads a folder's entries many at a time with getattrlistbulk, giving the
    /// same values as fstatat per entry (st_blocks × 512 is the physical size of
    /// all forks). nil when this volume doesn't support bulk reads, so the
    /// caller reads one entry at a time instead.
    private func readBulk(_ fd: Int32, limit: Int, shouldStop: () -> Bool) throws -> (entries: [DiskEntry], complete: Bool)? {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = Self.commonAttributes
        list.dirattr = Self.directoryAttributes
        list.fileattr = Self.fileAttributes
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var entries: [DiskEntry] = []
        var first = true
        while true {
            // A stop is seen before another batch is read, not only between entries.
            if !first, shouldStop() { return (entries, false) }
            let count = bulkRead(fd, &list, buffer, Self.bulkBufferSize, 0)
            if count < 0 {
                let code = errno
                if first && (code == ENOTSUP || code == EINVAL) { return nil }
                throw Self.failure(code)
            }
            first = false
            if count == 0 { return (entries, true) }
            var start = buffer
            for _ in 0..<count {
                let length = Int(start.loadUnaligned(as: UInt32.self))
                defer { start += length }
                // As per entry: checked before anything more is read for this entry.
                guard entries.count < limit, !shouldStop() else { return (entries, false) }
                if let entry = Self.bulkEntry(start, folder: fd) { entries.append(entry) }
            }
        }
    }

    /// One record of a bulk read; nil for one that is gone (ENOENT, skipped as
    /// before) or has no name. A firmlink, a mount point, or an entry the system
    /// left an attribute out of is read with fstatat, which sees what it leads to.
    private static func bulkEntry(_ record: UnsafeMutableRawPointer, folder: Int32) -> DiskEntry? {
        var field = record + 4
        let returned = field.loadUnaligned(as: attribute_set_t.self)
        field += MemoryLayout<attribute_set_t>.size
        var error: UInt32 = 0
        if returned.commonattr & 0x2000_0000 != 0 { error = field.loadUnaligned(as: UInt32.self); field += 4 }
        guard returned.commonattr & 0x1 != 0 else { return nil }
        let reference = field.loadUnaligned(as: attrreference_t.self)
        let nameStart = field + Int(reference.attr_dataoffset)
        let nameLength = max(0, Int(reference.attr_length) - 1)
        let name = String(decoding: UnsafeRawBufferPointer(start: nameStart, count: nameLength), as: UTF8.self)
        field += MemoryLayout<attrreference_t>.size
        if error != 0 {
            if error == UInt32(ENOENT) { return nil }
            // Present but its details can't be read: its size is unknown, not zero.
            return DiskEntry(name: name, kind: .other, identity: FileIdentity(device: 0, inode: 0),
                             logical: 0, allocated: 0, readable: false)
        }
        var device: Int32 = 0, type: UInt32 = 0, flags: UInt32 = 0, inode: UInt64 = 0
        var modified = timespec()
        if returned.commonattr & 0x2 != 0 { device = field.loadUnaligned(as: Int32.self); field += 4 }
        if returned.commonattr & 0x8 != 0 { type = field.loadUnaligned(as: UInt32.self); field += 4 }
        if returned.commonattr & 0x400 != 0 { modified = field.loadUnaligned(as: timespec.self); field += MemoryLayout<timespec>.size }
        if returned.commonattr & 0x4_0000 != 0 { flags = field.loadUnaligned(as: UInt32.self); field += 4 }
        if returned.commonattr & 0x200_0000 != 0 { inode = field.loadUnaligned(as: UInt64.self); field += 8 }
        var links: UInt32 = 1, mount: UInt32 = 0, allocated: Int64 = 0, logical: Int64 = 0
        let sizes = type == 2 ? returned.dirattr : returned.fileattr
        if type != 2, sizes & 0x1 != 0 { links = field.loadUnaligned(as: UInt32.self); field += 4 }
        if type == 2, sizes & 0x4 != 0 { mount = field.loadUnaligned(as: UInt32.self); field += 4 }
        if sizes & (type == 2 ? 0x8 : 0x4) != 0 { allocated = field.loadUnaligned(as: Int64.self); field += 8 }
        if sizes & (type == 2 ? 0x20 : 0x200) != 0 { logical = field.loadUnaligned(as: Int64.self); field += 8 }
        let complete = returned.commonattr & requiredCommon == requiredCommon
            && (type == 2 ? returned.dirattr & directoryAttributes == directoryAttributes
                          : returned.fileattr & fileAttributes == fileAttributes)
        if !complete || flags & firmlinkFlag != 0 || mount & mountStatus != 0 {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                return DiskEntry(name: name, kind: .other, identity: FileIdentity(device: 0, inode: 0),
                                 logical: 0, allocated: 0, readable: false)
            }
            return entry(name, info)
        }
        let kind: DiskEntryKind
        switch type {
        case 1: kind = .file
        case 2: kind = .directory
        case 5: kind = .symlink
        default: kind = .other
        }
        return DiskEntry(name: name, kind: kind, identity: FileIdentity(device: UInt64(UInt32(bitPattern: device)), inode: inode),
                         logical: UInt64(max(0, logical)), allocated: UInt64(max(0, allocated)), links: links,
                         dataless: flags & datalessFlag != 0,
                         modified: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
    }

    private static func entry(_ name: String, _ info: stat) -> DiskEntry {
        let kind: DiskEntryKind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        // A folder's link count isn't used; both readers give 1 (bulk reads don't report it).
        return DiskEntry(name: name, kind: kind, identity: identity(info),
                         logical: UInt64(max(0, info.st_size)), allocated: UInt64(max(0, info.st_blocks)) * 512,
                         links: kind == .directory ? 1 : UInt32(info.st_nlink), dataless: info.st_flags & datalessFlag != 0,
                         modified: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }

    private static func identity(_ info: stat) -> FileIdentity {
        FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino)
    }

    private static func failure(_ code: Int32) -> DiskListingFailure {
        switch code {
        case EACCES, EPERM: return .denied
        case ENOENT, ENOTDIR, ENXIO, ENODEV: return .missing
        case EDEADLK: return .cloudOnly
        // A symlink now sits somewhere in a path that had none.
        case ELOOP: return .changed
        default: return .failed(code)
        }
    }

    private static func split(_ path: String) -> (parent: String, name: String) {
        guard let slash = path.lastIndex(of: "/") else { return (".", path) }
        let parent = String(path[..<slash])
        return (parent.isEmpty ? "/" : parent, String(path[path.index(after: slash)...]))
    }

    /// Opens a folder refusing a symlink in any component (O_NOFOLLOW_ANY). A path
    /// too long for one call is walked from "/" one component at a time, each
    /// opened without following a symlink.
    private static func openFolder(_ path: String) throws -> Int32 {
        let base = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        if path.utf8.count < Int(PATH_MAX) - 1 {
            let fd = open(path, base | noSymlinkAnywhere)
            guard fd >= 0 else { throw failure(errno) }
            return fd
        }
        var fd = open("/", base)
        guard fd >= 0 else { throw failure(errno) }
        for component in path.split(separator: "/").map(String.init) {
            let next = openat(fd, component, base | O_NOFOLLOW)
            let code = errno
            close(fd)
            guard next >= 0 else { throw failure(code == ENOTDIR ? ELOOP : code) }
            fd = next
        }
        return fd
    }
    /// <sys/fcntl.h> O_NOFOLLOW_ANY: no symlinks allowed anywhere in the path.
    private static let noSymlinkAnywhere: Int32 = 0x2000_0000
}

/// The calling thread's dataless-materialization policy, injectable for tests.
public struct MaterializationPolicy {
    public let current: () -> Int32
    /// Returns 0 on success.
    public let set: (Int32) -> Int32
    public init(current: @escaping () -> Int32, set: @escaping (Int32) -> Int32) { self.current = current; self.set = set }
    // IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD
    public static let system = MaterializationPolicy(current: { getiopolicy_np(3, 1) }, set: { setiopolicy_np(3, 1, $0) })
    /// IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    public static let off: Int32 = 1
}

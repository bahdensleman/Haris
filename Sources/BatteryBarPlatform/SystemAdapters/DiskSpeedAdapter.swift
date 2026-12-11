import Foundation
import BatteryBarCore
import Darwin
import DiskArbitration
import IOKit

public enum DiskSpeedFailure: Error, Equatable { case unavailable, capacity, changed, io, timeout, cancelled, readOnly, busy, notLocal }
/// All closures execute on one worker. closeAndRemove must close handles even on cleanup failure.
public struct DiskSpeedIO {
    public var verifyIdentity: () throws -> Void = {}
    public var cleanupLocation: String?
    public var validate: () throws -> UInt64
    public var create: () throws -> Void
    public var write: (Int) throws -> Int
    public var flush: () throws -> Void
    public var rewind: () throws -> Void
    public var read: (Int) throws -> Int
    public var closeAndRemove: () -> Bool
    public init(validate: @escaping () throws -> UInt64, create: @escaping () throws -> Void,
                write: @escaping (Int) throws -> Int, flush: @escaping () throws -> Void,
                rewind: @escaping () throws -> Void, read: @escaping (Int) throws -> Int,
                closeAndRemove: @escaping () -> Bool) {
        self.validate = validate; self.create = create; self.write = write; self.flush = flush
        self.rewind = rewind; self.read = read; self.closeAndRemove = closeAndRemove
    }
}
public struct DiskSpeedOutcome {
    public let result: DiskSpeedResult?
    public let failure: DiskSpeedFailure?
    public let cleanupSucceeded: Bool
    public init(result: DiskSpeedResult?, failure: DiskSpeedFailure?, cleanupSucceeded: Bool) {
        self.result = result; self.failure = failure; self.cleanupSucceeded = cleanupSucceeded
    }
}
public enum DiskSpeedAdapter {
    public static func run(io: DiskSpeedIO, payload: Int = DiskSpeedPolicy.payload,
                           clock: () -> TimeInterval, now: () -> Date = Date.init,
                           cancelled: () -> Bool, progress: (DiskSpeedStage) -> Void) -> DiskSpeedOutcome {
        let started = clock()
        var result: DiskSpeedResult?, failure: DiskSpeedFailure?
        func check(_ remaining: Int) throws {
            if cancelled() { throw DiskSpeedFailure.cancelled }
            let elapsed = clock() - started
            guard elapsed.isFinite, elapsed >= 0, elapsed < DiskSpeedPolicy.budget else { throw DiskSpeedFailure.timeout }
            guard DiskSpeedPolicy.hasCapacity(try io.validate(), remaining: remaining) else { throw DiskSpeedFailure.capacity }
        }
        do {
            guard payload > 0, payload <= DiskSpeedPolicy.payload else { throw DiskSpeedFailure.unavailable }
            try io.verifyIdentity(); try check(payload); try io.create()
            progress(.writing); let writeStart = clock()
            var written = 0
            while written < payload {
                try check(payload - written)
                let request = min(DiskSpeedPolicy.chunk, payload - written), count = try io.write(min(DiskSpeedPolicy.chunk, payload - written))
                guard count > 0, count <= request else { throw DiskSpeedFailure.io }
                written += count
            }
            try check(0); progress(.flushing); try io.flush(); try check(0)
            guard let writeRate = DiskSpeedPolicy.rate(bytes: written, seconds: clock() - writeStart) else { throw DiskSpeedFailure.io }
            try io.rewind(); progress(.reading); let readStart = clock()
            var read = 0
            while read < payload {
                try check(0)
                let request = min(DiskSpeedPolicy.chunk, payload - read), count = try io.read(min(DiskSpeedPolicy.chunk, payload - read))
                guard count > 0, count <= request else { throw DiskSpeedFailure.io }
                read += count
            }
            try check(0)
            guard let readRate = DiskSpeedPolicy.rate(bytes: read, seconds: clock() - readStart) else { throw DiskSpeedFailure.io }
            try io.verifyIdentity()
            result = .init(capturedAt: now(), bytes: read, writeMBps: writeRate, readMBps: readRate)
        } catch { failure = (error as? DiskSpeedFailure) ?? .io }
        progress(.cleanup)
        let cleaned = io.closeAndRemove()
        return .init(result: result, failure: failure, cleanupSucceeded: cleaned)
    }
}

public final class DiskSpeedBuffer {
    private let pointer = UnsafeMutableRawPointer.allocate(byteCount: DiskSpeedPolicy.chunk, alignment: Int(getpagesize()))
    public init() {
        let bytes = pointer.bindMemory(to: UInt8.self, capacity: DiskSpeedPolicy.chunk)
        for index in 0..<DiskSpeedPolicy.chunk { bytes[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index / 251) }
    }
    public func access<T>(count: Int, _ body: (UnsafeMutableRawPointer, Int) throws -> T) throws -> T {
        guard count > 0, count <= DiskSpeedPolicy.chunk, count % Int(getpagesize()) == 0 else { throw DiskSpeedFailure.io }
        return try body(pointer, count)
    }
    deinit { pointer.deallocate() }
}
/// A single worker owns these descriptors. Native qualification on disposable media is still required.
public struct DiskSpeedFileOperations {
    var attributes: (Int32) -> stat?
    var filesystem: (Int32) -> statfs?
    var entry: (Int32, String) -> stat?
    var mkdir: (Int32, String) -> Bool
    var open: (Int32, String, Int32, mode_t) -> Int32
    var noCache: (Int32) -> Bool
    var write: (Int32, UnsafeMutableRawPointer, Int) -> Int
    var read: (Int32, UnsafeMutableRawPointer, Int) -> Int
    var flush: (Int32) -> Bool
    var rewind: (Int32) -> Bool
    var close: (Int32) -> Bool
    var remove: (Int32, String, Int32) -> Bool
    static var live: Self { .init(attributes: { fd in var s = stat(); return fstat(fd,&s) == 0 ? s : nil },
        filesystem: { fd in var s = statfs(); return fstatfs(fd,&s) == 0 ? s : nil },
        entry: { fd,name in var s = stat(); return fstatat(fd,name,&s,AT_SYMLINK_NOFOLLOW) == 0 ? s : nil },
        mkdir: { mkdirat($0,$1,0o700) == 0 }, open: { openat($0,$1,$2,$3) }, noCache: { fcntl($0,F_NOCACHE,1) == 0 },
        write: { Darwin.write($0,$1,$2) }, read: { Darwin.read($0,$1,$2) }, flush: { fsync($0) == 0 }, rewind: { lseek($0,0,SEEK_SET) == 0 },
        close: { Darwin.close($0) == 0 }, remove: { unlinkat($0,$1,$2) == 0 }) }
}

public final class DiskSpeedScratch {
    public let device: UInt64
    private let diskID: String
    private var parent: Int32
    private let parentIdentity: stat
    private var directory: Int32 = -1
    private var file: Int32 = -1
    public static var scratchName: String { "Haris Speed Test-" + String(UUID().uuidString.prefix(8)) }
    private let name = DiskSpeedScratch.scratchName
    private let volumeName: String, folderName: String
    private var directoryCreated = false
    private let buffer = DiskSpeedBuffer()
    private let operations: DiskSpeedFileOperations
    private let identityProvider: () -> UInt64
    private let cleanupDispatch: (@escaping () -> Void) -> Void
    init(parent: Int32, identity: stat, diskID: String, device: UInt64,
         operations: DiskSpeedFileOperations = .live, verifyIdentity: (() -> UInt64)? = nil,
         cleanupDispatch: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) },
         volumeName: String = "Selected volume", folderName: String = "Selected folder") {
        self.volumeName = volumeName; self.folderName = folderName
        self.operations = operations; identityProvider = verifyIdentity ?? { Self.registryIdentity(diskID) }; self.cleanupDispatch = cleanupDispatch
        self.parent = parent; parentIdentity = identity; self.diskID = diskID; self.device = device
        // Deterministic, nonzero payload. No owner file content is read or copied.

    }
    public static func folderLabel(_ folder:URL)->String {
        if folder.path == "/Users" || folder.path == "/Users/Shared" {return "Users folder"}
        if folder.pathComponents.count == 3 && folder.pathComponents[1] == "Users" {return "Home folder"}
        return folder.lastPathComponent
    }
    public static func open(folder: URL) throws -> DiskSpeedScratch {
        guard folder.isFileURL, !folder.path.contains("\0") else { throw DiskSpeedFailure.unavailable }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw DiskSpeedFailure.unavailable }
        do {
            for component in folder.pathComponents where component != "/" {
                guard component != ".", component != ".." else { throw DiskSpeedFailure.unavailable }
                let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw DiskSpeedFailure.unavailable }
                Darwin.close(fd); fd = next
            }
            var info = stat(), fs = statfs()
            guard fstat(fd, &info) == 0, fstatfs(fd, &fs) == 0 else { throw DiskSpeedFailure.unavailable }
            guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw DiskSpeedFailure.notLocal }
            guard fs.f_flags & UInt32(MNT_RDONLY) == 0 else { throw DiskSpeedFailure.readOnly }
            let mounted = withUnsafeBytes(of: fs.f_mntfromname) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard mounted.hasPrefix("/dev/") else { throw DiskSpeedFailure.unavailable }
            let volumeID = String(mounted.dropFirst(5))
            let disks = ExternalDiskSystem.live().snapshot().disks.filter { disk in
                disk.physical == true && disk.volumesComplete && disk.identity != 0 &&
                disk.volumes.contains { $0.id == volumeID }
            }
            guard disks.count == 1, let disk = disks.first, registryIdentity(disk.id) == disk.identity else { throw DiskSpeedFailure.unavailable }
            let folderLabel = Self.folderLabel(folder)
            return DiskSpeedScratch(parent: fd, identity: info, diskID: disk.id, device: disk.identity,
                                    volumeName: disk.volumes.first { $0.id == volumeID }?.name ?? "Selected volume", folderName: folderLabel)
        } catch { Darwin.close(fd); throw error }
    }
    public func makeIO() -> DiskSpeedIO {
        var io = DiskSpeedIO(validate: { [self] in try validate() }, create: { [self] in try create() },
              write: { [self] count in
                  let result = try buffer.access(count: count) { operations.write(file, $0, $1) }
                  guard result >= 0 else { throw DiskSpeedFailure.io }; return result
              }, flush: { [self] in guard operations.flush(file) else { throw DiskSpeedFailure.io } },
              rewind: { [self] in guard operations.rewind(file) else { throw DiskSpeedFailure.io } },
              read: { [self] count in
                  let result = try buffer.access(count: count) { operations.read(file, $0, $1) }
                  guard result >= 0 else { throw DiskSpeedFailure.io }; return result
              }, closeAndRemove: { [self] in closeAndRemove() })
        func safe(_ value: String, fallback: String) -> String {
            guard !value.isEmpty,!value.contains("/"),!value.contains("@") else{return fallback}
            return String(value.filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(128))
        }
        io.cleanupLocation = "Volume “\(safe(volumeName,fallback: "Selected volume"))”, folder “\(safe(folderName,fallback: "Selected folder"))”, “\(name)” → “Haris Speed Test.tmp”"
        io.verifyIdentity = { [self] in guard identityProvider() == device else { throw DiskSpeedFailure.changed } }
        return io
    }
    private func validate() throws -> UInt64 {
        guard parent >= 0, let info = operations.attributes(parent), same(info,parentIdentity), let fs = operations.filesystem(parent),
              fs.f_flags & UInt32(MNT_LOCAL) != 0, fs.f_flags & UInt32(MNT_RDONLY) == 0 else { throw DiskSpeedFailure.changed }
        // msdos derives st_ino from the first cluster, so the held file may be renumbered by a write; cleanup matches its name.
        if file >= 0 { guard let current = operations.attributes(file), current.st_dev == parentIdentity.st_dev, current.st_nlink == 1 else { throw DiskSpeedFailure.changed } }
        let (capacity,overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by:UInt64(fs.f_bsize))
        guard !overflow else { throw DiskSpeedFailure.capacity }; return capacity
    }
    private func create() throws {
        guard directory < 0, file < 0 else { throw DiskSpeedFailure.io }
        _ = try validate()
        guard operations.mkdir(parent,name) else { throw DiskSpeedFailure.io }; directoryCreated = true
        directory = operations.open(parent,name,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,0)
        guard directory >= 0, let identity = operations.attributes(directory), identity.st_dev == parentIdentity.st_dev else { throw DiskSpeedFailure.io }
        file = operations.open(directory,"Haris Speed Test.tmp",O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard file >= 0, let identity = operations.attributes(file), identity.st_dev == parentIdentity.st_dev, identity.st_nlink == 1 else { throw DiskSpeedFailure.io }
        guard operations.noCache(file) else { throw DiskSpeedFailure.io }
    }
    private func same(_ a: stat, _ b: stat) -> Bool { a.st_dev == b.st_dev && a.st_ino == b.st_ino }
    private func takeCleanup() -> () -> Bool {
        let parent = self.parent, directory = self.directory, file = self.file, made = directoryCreated
        let name = self.name, ops = operations, device = parentIdentity.st_dev
        self.parent = -1; self.directory = -1; self.file = -1; directoryCreated = false
        return {
            // Cleanup removes a name only if, at check time, it is the object this scratch still holds open on the parent's device. macOS has
            // no identity-conditioned unlink, so a concurrent process that can change either name (the scratch folder's own name sits in the
            // user-chosen folder) and swaps in another object between the check and unlinkat is out of scope; the 0700 mode is not relied on, since not every supported file system enforces it.
            func same(_ a:stat?,_ held:stat?)->Bool { guard let a, let held else { return false }; return held.st_dev == device && a.st_dev == held.st_dev && a.st_ino == held.st_ino }
            var clean = true
            if file >= 0 {
                if same(ops.entry(directory,"Haris Speed Test.tmp"),ops.attributes(file)) {
                    if !ops.remove(directory,"Haris Speed Test.tmp",0) { clean = false }
                } else { clean = false }
                if !ops.close(file) { clean = false }
            }
            // The folder descriptor stays open through its match and removal, so its inode cannot be reused by a replacement meanwhile.
            if made {
                if same(ops.entry(parent,name),directory >= 0 ? ops.attributes(directory) : nil) {
                    if !ops.remove(parent,name,AT_REMOVEDIR) { clean = false }
                } else { clean = false }
            }
            if directory >= 0, !ops.close(directory) { clean = false }
            if parent >= 0, !ops.close(parent) { clean = false }
            return clean
        }
    }
    private func closeAndRemove() -> Bool { takeCleanup()() }
    deinit { if parent >= 0 { let cleanup = takeCleanup(); cleanupDispatch { _ = cleanup() } } }
    private static func registryIdentity(_ id: String) -> UInt64 {
        guard let session = DASessionCreate(kCFAllocatorDefault), let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, id) else { return 0 }
        let media = DADiskCopyIOMedia(disk); guard media != 0 else { return 0 }; defer { IOObjectRelease(media) }
        var value: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &value) == KERN_SUCCESS ? value : 0
    }
}

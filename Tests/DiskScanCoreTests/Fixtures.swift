import Foundation
import XCTest
@testable import DiskScanCore

/// A synthetic file system. Records every folder the scanner reads and can hold
/// a folder's reading until a test releases it. Never touches real files.
final class FakeListing: DiskListing {
    private let lock = NSLock()
    private var entries: [String: DiskEntry] = [:]
    private var folders: [String: Result<[DiskEntry], DiskListingFailure>] = [:]
    private var gates: [String: DispatchSemaphore] = [:]
    private var waiting: [String: DispatchSemaphore] = [:]
    private var listedPaths: [String] = []
    private var inode: UInt64 = 100

    var listed: [String] { lock.lock(); defer { lock.unlock() }; return listedPaths }
    /// Seconds each folder read takes, like a real disk; 0 by default.
    var readTime: TimeInterval = 0

    static func join(_ parent: String, _ name: String) -> String { parent == "/" ? "/\(name)" : "\(parent)/\(name)" }

    func nextIdentity(device: UInt64) -> FileIdentity {
        lock.lock(); defer { lock.unlock() }
        inode += 1
        return FileIdentity(device: device, inode: inode)
    }
    func file(_ name: String, _ allocated: UInt64, logical: UInt64? = nil, device: UInt64 = 1,
              identity: FileIdentity? = nil, links: UInt32 = 1, dataless: Bool = false) -> DiskEntry {
        DiskEntry(name: name, kind: .file, identity: identity ?? nextIdentity(device: device),
                  logical: logical ?? allocated, allocated: allocated, links: links, dataless: dataless)
    }
    func dir(_ name: String, device: UInt64 = 1, identity: FileIdentity? = nil, dataless: Bool = false) -> DiskEntry {
        DiskEntry(name: name, kind: .directory, identity: identity ?? nextIdentity(device: device),
                  logical: 0, allocated: 0, links: 2, dataless: dataless)
    }
    func symlink(_ name: String) -> DiskEntry {
        DiskEntry(name: name, kind: .symlink, identity: nextIdentity(device: 1), logical: 20, allocated: 0)
    }
    /// The scope root itself.
    func root(_ path: String, device: UInt64 = 1) {
        let name = path == "/" ? "/" : String(path.split(separator: "/").last ?? "")
        let entry = dir(name, device: device)
        lock.lock(); entries[path] = entry; lock.unlock()
    }
    /// What reading `path` returns; each child is also reachable by its path.
    func folder(_ path: String, _ children: [DiskEntry]) {
        lock.lock(); defer { lock.unlock() }
        folders[path] = .success(children)
        for child in children { entries[Self.join(path, child.name)] = child }
    }
    /// Puts a different folder at `path` (same name, new identity).
    func replace(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        guard let old = entries[path] else { return }
        inode += 1
        entries[path] = DiskEntry(name: old.name, kind: old.kind, identity: FileIdentity(device: old.identity.device, inode: inode),
                                  logical: old.logical, allocated: old.allocated, links: old.links)
    }
    func fail(_ path: String, _ failure: DiskListingFailure) {
        lock.lock(); folders[path] = .failure(failure); lock.unlock()
    }
    /// The next read of `path` (only that one) waits until `release(path)`.
    func hold(_ path: String) {
        lock.lock(); gates[path] = DispatchSemaphore(value: 0); lock.unlock()
    }
    func release(_ path: String) {
        lock.lock(); let gate = waiting.removeValue(forKey: path) ?? gates.removeValue(forKey: path); lock.unlock()
        gate?.signal()
    }

    func canonicalPath(_ path: String) throws -> String { path }
    func entry(at path: String) throws -> DiskEntry {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[path] else { throw DiskListingFailure.missing }
        return entry
    }
    /// The identity the scanner expected for each folder it read.
    private(set) var expected: [String: FileIdentity] = [:]
    func children(of path: String, expecting identity: FileIdentity) throws -> [DiskEntry] {
        lock.lock()
        listedPaths.append(path)
        expected[path] = identity
        let gate = gates.removeValue(forKey: path)
        if let gate { waiting[path] = gate }
        lock.unlock()
        gate?.wait()
        if readTime > 0 { Thread.sleep(forTimeInterval: readTime) }
        lock.lock(); defer { lock.unlock() }
        // Like the real listing: something else at this path now is not read.
        if let now = entries[path], now.identity != identity { throw DiskListingFailure.changed }
        switch folders[path] {
        case .success(let children)?: return children
        case .failure(let failure)?: throw failure
        case nil: throw DiskListingFailure.missing
        }
    }
}

final class ManualClock {
    private let lock = NSLock()
    private var value: Double = 0
    var now: Double {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// Polls `condition` for up to `timeout` seconds while workers run.
func eventually(_ timeout: Double = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return condition()
}

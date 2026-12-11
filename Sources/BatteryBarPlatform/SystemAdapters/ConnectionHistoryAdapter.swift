import Foundation
import BatteryBarCore
import Network
import Darwin

struct ConnectionHistoryFileSystem {
    var prepare: (URL) throws -> Void
    var write: (Data, URL, () -> Void) throws -> Void
    var replace: (URL, URL) throws -> Void
    var discard: (URL) -> Void
    func replace(_ data: Data, at destination: URL) throws {
        guard data.count <= ConnectionHistory.byteLimit else { throw ConnectionHistoryAdapter.Failure.unavailable }
        try prepare(destination.deletingLastPathComponent())
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".history-" + UUID().uuidString + ".tmp")
        var created=false
        defer { if created {discard(staging)} }
        try write(data,staging,{created=true})
        try replace(staging,destination)
    }
    static var live: Self { .init(prepare: { try FileManager.default.createDirectory(at:$0,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]) },
        write: { data,url,created in
            let fd=Darwin.open(url.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard fd>=0 else{throw ConnectionHistoryAdapter.Failure.unavailable}
            created();defer{Darwin.close(fd)}
            try data.withUnsafeBytes { buffer in
                var offset=0
                while offset<buffer.count {
                    let count=Darwin.write(fd,buffer.baseAddress!.advanced(by:offset),buffer.count-offset)
                    if count<0 && errno==EINTR {continue}
                    guard count>0 else{throw ConnectionHistoryAdapter.Failure.unavailable};offset += count
                }
            }
        }, replace: { source,destination in
            guard Darwin.rename(source.path,destination.path) == 0 else { throw ConnectionHistoryAdapter.Failure.unavailable }
        }, discard: { _ = Darwin.unlink($0.path) }) }
}
public struct ConnectionHistoryStorage {
    public var read: (Int) throws -> Data?
    public var replace: (Data) throws -> Void
    public init(read: @escaping (Int) throws -> Data?, replace: @escaping (Data) throws -> Void) { self.read = read; self.replace = replace }
}
/// Call on one serial storage queue. Unknown/corrupt data is never replaced by an automatic save.
public final class ConnectionHistoryAdapter {
    public enum Failure: Error { case unavailable }
    private let storage: ConnectionHistoryStorage
    private var blocked = false
    public private(set) var lastWriteFailed = false
    public init(storage: ConnectionHistoryStorage) { self.storage = storage }
    public func load(now: Date) throws -> ConnectionHistory {
        do {
            lastWriteFailed = false
            guard let data = try storage.read(ConnectionHistory.byteLimit + 1) else { blocked = false; return ConnectionHistory() }
            var value = try ConnectionHistory.decode(data, now: now)
            let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            // Load never expires rows (expiry is a view until a trusted clock prunes), so a
            // wrong launch clock cannot erase the file; an over-cap file is corruption and
            // is rewritten trimmed.
            if let count = (raw?["records"] as? [Any])?.count, count > 1000, count != value.records.count {
                do { try storage.replace(value.encoded()) } catch { lastWriteFailed = true }
            }
            value.recoverInterrupted(); blocked = false; return value
        } catch { blocked = true; throw Failure.unavailable }
    }
    public func save(_ value: ConnectionHistory) throws {
        guard !blocked else { throw Failure.unavailable }; try storage.replace(value.encoded()); lastWriteFailed = false
    }
    public func clear() throws -> ConnectionHistory {
        let value = ConnectionHistory(); try storage.replace(value.encoded()); blocked = false; return value
    }
    public static func observe(_ callback: @escaping (ConnectionPathState) -> Void) -> () -> Void {
        let monitor = NWPathMonitor(), queue = DispatchQueue(label: "Haris local path", qos: .utility)
        monitor.pathUpdateHandler = { path in
            let state: ConnectionPathState
            switch path.status {
            case .satisfied: state = .available
            case .unsatisfied: state = .unavailable
            case .requiresConnection: state = .connectionNeeded
            @unknown default: state = .unknown
            }
            DispatchQueue.main.async { callback(state) }
        }
        monitor.start(queue: queue)
        return { monitor.cancel() }
    }
    public static func liveStorage() -> ConnectionHistoryStorage {
        func destination() throws -> URL {
            guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { throw Failure.unavailable }
            return support.appendingPathComponent("Haris/ConnectionHistory", isDirectory: true).appendingPathComponent("history.json")
        }
        return .init(read: { maximum in
            let url = try destination()
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: url) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
            defer { try? handle.close() }
            return try handle.read(upToCount: maximum) ?? Data()
        }, replace: { data in
            guard data.count <= ConnectionHistory.byteLimit else { throw Failure.unavailable }
            let url = try destination()
            try ConnectionHistoryFileSystem.live.replace(data,at:url)
        })
    }
}

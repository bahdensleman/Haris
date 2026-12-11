import AppKit
import Darwin

struct CrashHistoryLimits {
    var candidates = 1000
    var fileBytes = 16 * 1024
    var totalBytes = 32 * 1024 * 1024
    var rows = 200
    var seconds: TimeInterval = 5
}
/// Cancellation flag shared by one main-thread owner and one serial worker.
final class ToolCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
enum CrashHistoryReader {
    /// Fixed production roots only; injection permits synthetic tests without native I/O.
    static func scan(roots: [URL], now: Date, limits: CrashHistoryLimits = .init(), cancelled: () -> Bool = { false }, operations: CrashHistoryFileOperations = .live) -> CrashHistoryScan {
        var result = CrashHistoryScan(), seen = Set<String>(), count = 0, bytes = 0
        let start = operations.clock()
        func stopped() -> Bool { cancelled() || operations.clock() - start >= max(0, min(limits.seconds, 5)) }
        for root in roots.prefix(2) {
            if stopped() { result.limited = true; break }
            guard let directory = operations.openDirectory(root.path) else { result.unavailableLocations += 1; continue }
            defer { operations.close(directory) }
            guard let listing = operations.entries(directory, 4096) else { result.unavailableLocations += 1; continue }
            result.readableLocations += 1; result.limited = result.limited || listing.1
            for name in listing.0 {
                if stopped() { result.limited = true; break }
                let ext = (name as NSString).pathExtension.lowercased()
                guard ["ips","crash","panic"].contains(ext), !name.contains("/"), name != ".", name != "..", !CrashReportParser.ignoredName(name) else { continue }
                count += 1
                guard let fd = operations.openFile(directory,name) else { result.skipped += 1; continue }
                defer { operations.close(fd) }
                guard operations.regularSingleLink(fd) else { result.skipped += 1; continue }
                let cap = max(0,min(limits.fileBytes,16 * 1024)), total = max(0,min(limits.totalBytes,32 * 1024 * 1024))
                var data=Data(), complete=false, failed=false, firstLine=true, lines=0
                // Modern JSON stops at its first newline; legacy reads at most 64 lines / 16 KiB.
                while data.count < cap && bytes < total && !stopped() {
                    let requested=min(firstLine ? 1 : 4096,cap-data.count,total-bytes)
                    guard let chunk=operations.read(fd,requested), chunk.count<=requested else{failed=true;break}
                    if chunk.isEmpty {complete=true;break}
                    bytes += chunk.count
                    for byte in chunk {
                        data.append(byte)
                        if byte == 10 {
                            lines += 1
                            if firstLine {
                                firstLine=false
                                if let header=(try? JSONSerialization.jsonObject(with:Data(data.dropLast()))) as? [String:Any], header["bug_type"] != nil { complete=true;break }
                            }
                            if lines >= 64 {complete=true;break}
                        }
                    }
                    if complete {break}
                }
                if !complete && !failed {result.limited=true}
                guard complete,!failed else{result.skipped += 1;continue}
                guard !data.isEmpty else { result.skipped += 1; continue }
                switch CrashReportParser.classify(data,extension:ext,now:now) {
                case .ignored: count -= 1; continue
                case .malformed: result.skipped += 1
                case .report(let report): if seen.insert(report.id).inserted { result.reports.append(report) }
                }
            }
        }
        result.reports.sort { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
        if count > min(1000,max(0,limits.candidates)) { result.limited = true }
        result.reports = Array(result.reports.prefix(min(1000,max(0,limits.candidates))))
        if result.reports.count > min(200,max(0,limits.rows)) { result.limited = true; result.reports = Array(result.reports.prefix(min(200,max(0,limits.rows)))) }
        return result
    }
    fileprivate static func openDirectory(_ path: String) -> Int32? {
        guard path.hasPrefix("/") else { return nil }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for component in path.split(separator: "/") {
            guard component != ".", component != ".." else { Darwin.close(fd); return nil }
            let next = openat(fd, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            Darwin.close(fd); guard next >= 0 else { return nil }; fd = next
        }
        return fd
    }
}
extension CrashHistoryEnvironment {
    static func live() -> Self {
        let worker = DispatchQueue(label: "Haris.crash-report-reader", qos: .utility)
        return .init(scan: { complete in
            let cancellation = ToolCancellation()
            worker.async {
                let roots = [URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/DiagnosticReports"), URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")]
                let result = CrashHistoryReader.scan(roots: roots, now: Date(), cancelled: { cancellation.isCancelled })
                DispatchQueue.main.async { if !cancellation.isCancelled { complete(result) } }
            }
            return { cancellation.cancel() }
        }, watchSleep: { callback in
            let center = NSWorkspace.shared.notificationCenter
            let token = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in callback() }
            return { center.removeObserver(token) }
        })
    }
}

struct CrashHistoryFileOperations {
    var openDirectory: (String) -> Int32?
    var entries: (Int32,Int) -> ([String],Bool)?
    var openFile: (Int32,String) -> Int32?
    var regularSingleLink: (Int32) -> Bool
    var read: (Int32,Int) -> Data?
    var close: (Int32) -> Void
    var clock: () -> TimeInterval
    static var live: Self { .init(openDirectory: CrashHistoryReader.openDirectory, entries: { directory,cap in
        let duplicate=dup(directory); guard duplicate>=0 else{return nil}
        guard let stream=fdopendir(duplicate) else{Darwin.close(duplicate);return nil};defer{closedir(stream)}
        var names:[String]=[]
        while true {
            errno=0;guard let entry=readdir(stream) else{return (names,errno != 0)}
            let name=withUnsafePointer(to:&entry.pointee.d_name) { p in p.withMemoryRebound(to:CChar.self,capacity:Int(MAXNAMLEN)+1) {String(cString:$0)} }
            if name == "." || name == ".." {continue}
            if names.count>=cap{return (names,true)};names.append(name)
        }
    }, openFile: { directory,name in let fd=openat(directory,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);return fd>=0 ? fd:nil }, regularSingleLink: { fd in
        var info=stat();return fstat(fd,&info)==0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink==1
    }, read: { fd,count in
        var bytes=[UInt8](repeating:0,count:count)
        while true {let n=Darwin.read(fd,&bytes,count);if n<0 && errno==EINTR{continue};return n>=0 ? Data(bytes.prefix(n)):nil}
    }, close: {_ = Darwin.close($0)}, clock: {ProcessInfo.processInfo.systemUptime}) }
}

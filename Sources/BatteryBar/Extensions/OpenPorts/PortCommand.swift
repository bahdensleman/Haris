import Foundation
import Darwin
struct PortCommandResult { var data: Data?; var limited = false; var cancelled = false }
enum PortCommandRead { case bytes(Data), waiting, end, failed }
struct PortCommandOperations {
    var launch: (String, [String]) -> Bool
    var readOutput: () -> PortCommandRead
    var readError: () -> PortCommandRead
    var running: () -> Bool
    var exitStatus: () -> Int32?
    var now: () -> Double
    var pause: () -> Void
    var terminate: () -> Void
    var kill: () -> Void
    var wait: () -> Void
    var close: () -> Void
}
struct PortChildIdentity: Equatable {
    let pid: Int32; let seconds: UInt64; let microseconds: UInt64
    static func live(_ pid: Int32) -> Self? {
        var info=proc_bsdinfo()
        guard pid>1,proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
              info.pbi_pid==UInt32(pid),info.pbi_start_tvsec>0 else{return nil}
        return .init(pid:pid,seconds:info.pbi_start_tvsec,microseconds:info.pbi_start_tvusec)
    }
}
struct PortOwnedSignal {
    let expected: PortChildIdentity?
    var identity: (Int32) -> PortChildIdentity?
    var send: (Int32,Int32) -> Void
    var ownedPID: Int32? = nil
    var isRunning: () -> Bool = { false }
    func signal(_ value: Int32) {
        if let expected {
            guard identity(expected.pid) == expected else { return }
            send(expected.pid,value)
        } else if let ownedPID, ownedPID > 1, isRunning() {
            // Only the Process instance created here can grant this fallback.
            send(ownedPID,value)
        }
    }
}
enum PortCommand {
    /// All operations belong to one child created by this command; never receives a target-app PID.
    static func run(uid: UInt32, cancelled: () -> Bool, operations: PortCommandOperations) -> PortCommandResult {
        defer { operations.close() }
        guard !cancelled() else { return .init(data: nil, cancelled: true) }
        guard operations.launch("/usr/sbin/lsof", OpenPortsParser.arguments(uid: uid)) else { return .init(data: nil) }
        defer {
            if operations.running() {
                operations.terminate(); let end = operations.now() + 0.2
                while operations.running() && operations.now() < end { operations.pause() }
                if operations.running() { operations.kill() }
            }
            operations.wait()
        }
        let deadline = operations.now() + 3
        var output = Data(), errorBytes = 0, outputEnd = false, errorEnd = false
        while true {
            if cancelled() { return .init(data: nil, cancelled: true) }
            guard operations.now() < deadline else { return .init(data: nil) }
            if !outputEnd {
                switch operations.readOutput() {
                case .bytes(let bytes): guard bytes.count <= 1024 * 1024 - output.count else { return .init(data: Data(), limited: true) }; output.append(bytes)
                case .end: outputEnd = true
                case .failed: return .init(data: nil)
                case .waiting: break
                }
            }
            if !errorEnd {
                switch operations.readError() {
                case .bytes(let bytes): errorBytes += min(bytes.count, 4096 - errorBytes) // Discard immediately; never accumulate diagnostic content.
                case .end: errorEnd = true
                case .failed: errorEnd = true
                case .waiting: break
                }
            }
            if outputEnd && errorEnd && !operations.running() { break }
            operations.pause()
        }
        guard let code = operations.exitStatus(), code == 0 || (code == 1 && output.isEmpty) else { return .init(data: nil) }
        return .init(data: output, limited: String(data: output, encoding: .utf8) == nil)
    }
    static func live(uid: UInt32, cancelled: () -> Bool) -> PortCommandResult {
        let process = Process(), output = Pipe(), error = Pipe()
        var owned: PortOwnedSignal?
        func read(_ file: FileHandle) -> PortCommandRead {
            var bytes = [UInt8](repeating: 0, count: 16384)
            let count = Darwin.read(file.fileDescriptor, &bytes, bytes.count)
            if count > 0 { return .bytes(Data(bytes.prefix(count))) }
            if count == 0 { return .end }
            return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR ? .waiting : .failed
        }
        return run(uid: uid, cancelled: cancelled, operations: .init(launch: { path, args in
            for file in [output.fileHandleForReading, error.fileHandleForReading] {
                let flags = fcntl(file.fileDescriptor, F_GETFL)
                guard flags >= 0, fcntl(file.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
            }
            process.executableURL = URL(fileURLWithPath: path); process.arguments = args
            process.standardOutput = output.fileHandleForWriting; process.standardError = error.fileHandleForWriting; process.standardInput = FileHandle.nullDevice
            do { try process.run(); owned = .init(expected: PortChildIdentity.live(process.processIdentifier), identity: PortChildIdentity.live, send: { _ = Darwin.kill($0,$1) }, ownedPID: process.processIdentifier, isRunning: { process.isRunning }); try? output.fileHandleForWriting.close(); try? error.fileHandleForWriting.close(); return true } catch { return false }
        }, readOutput: { read(output.fileHandleForReading) }, readError: { read(error.fileHandleForReading) },
        running: { process.isRunning }, exitStatus: { process.terminationReason == .exit ? process.terminationStatus : nil },
        now: { ProcessInfo.processInfo.systemUptime }, pause: { usleep(10000) }, terminate: { owned?.signal(SIGTERM) },
        kill: { owned?.signal(SIGKILL) }, wait: { process.waitUntilExit() }, close: {
            for file in [output.fileHandleForReading, output.fileHandleForWriting, error.fileHandleForReading, error.fileHandleForWriting] { try? file.close() }
        }))
    }
}

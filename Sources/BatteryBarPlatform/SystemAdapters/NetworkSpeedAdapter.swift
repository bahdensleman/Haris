import Foundation
import BatteryBarCore
import Darwin

public enum NetworkSpeedFailure: Equatable { case unavailable, cancelled, timeout, outputLimit, io }
public enum NetworkSpeedRead { case data(Data), idle, eof, failed }
public struct NetworkSpeedProcess {
    public var start: (String, [String]) -> Bool
    public var read: () -> NetworkSpeedRead
    /// Returns a status only after the owned child is reaped. Nil means still pending.
    public var reap: () -> Int32?
    public var terminate: () -> Void
    public var kill: () -> Void
    public var close: () -> Void
    public var pause: () -> Void
    public var clock: () -> TimeInterval
    public init(start: @escaping (String, [String]) -> Bool, read: @escaping () -> NetworkSpeedRead,
                reap: @escaping () -> Int32?, terminate: @escaping () -> Void, kill: @escaping () -> Void,
                close: @escaping () -> Void, pause: @escaping () -> Void, clock: @escaping () -> TimeInterval) {
        self.start = start; self.read = read; self.reap = reap; self.terminate = terminate; self.kill = kill
        self.close = close; self.pause = pause; self.clock = clock
    }
}
public struct NetworkSpeedOutcome {
    public let result: NetworkSpeedResult?
    public let failure: NetworkSpeedFailure?
    public init(result: NetworkSpeedResult?, failure: NetworkSpeedFailure?) { self.result = result; self.failure = failure }
}
public enum NetworkSpeedAdapter {
    public static func run(process: NetworkSpeedProcess, cancelled: () -> Bool,
                           now: () -> Date = Date.init, stopping: () -> Void) -> NetworkSpeedOutcome {
        defer { process.close() }
        guard !cancelled() else { return .init(result: nil, failure: .cancelled) }
        guard process.start("/usr/bin/networkQuality", ["-c", "-M", "60"]) else { return .init(result: nil, failure: .unavailable) }
        let started = process.clock()
        var data = Data(), eof = false, exit: Int32?, failure: NetworkSpeedFailure?, terminated: TimeInterval?, killed = false
        while true {
            let time = process.clock()
            if failure == nil {
                if cancelled() { failure = .cancelled }
                else if !time.isFinite || time < started || time - started >= 75 { failure = .timeout }
            }
            if failure == nil && !eof {
                switch process.read() {
                case .data(let chunk):
                    if chunk.count > (1 << 20) - data.count { failure = .outputLimit; data.removeAll() }
                    else { data.append(chunk) }
                case .eof: eof = true
                case .failed: failure = .io
                case .idle: break
                }
            }
            if failure != nil, terminated == nil {
                stopping(); terminated = time
                if exit == nil { process.terminate() }
            }
            if exit == nil { exit = process.reap() }
            if exit != nil && (eof || failure != nil) { break }
            if exit == nil, let terminated, time - terminated >= 5, !killed { killed = true; process.kill() }
            process.pause()
        }
        guard failure == nil, let exit, let result = NetworkSpeedResult.parse(data, exitCode: exit, capturedAt: now()) else {
            return .init(result: nil, failure: failure ?? .unavailable)
        }
        return .init(result: result, failure: nil)
    }
}

extension NetworkSpeedProcess {
    /// The worker alone owns spawn, signals and waitpid. A PID is never signalled after reaping.
    public static func live() -> NetworkSpeedProcess {
        let child = OwnedNetworkQualityChild()
        return .init(start: child.start, read: child.read, reap: child.reap, terminate: { child.signal(SIGTERM) },
                     kill: { child.signal(SIGKILL) }, close: child.close, pause: { usleep(20_000) },
                     clock: { ProcessInfo.processInfo.systemUptime })
    }
}
struct NetworkSpeedChildOperations {
    var pipe: () -> (Int32,Int32)?
    var configure: (Int32) -> Bool
    var spawn: (String,[String],Int32,Int32,Int16,[Int32],[Int32]) -> pid_t?
    var read: (Int32) -> NetworkSpeedRead
    var reap: (pid_t) -> Int32?
    var signal: (pid_t,Int32) -> Void
    var close: (Int32) -> Void
    static var live: Self { .init(pipe: {
        var fds:[Int32] = [-1,-1]
        guard Darwin.pipe(&fds) == 0 else { return nil }
        guard fcntl(fds[0],F_SETFL,O_NONBLOCK) == 0 else { Darwin.close(fds[0]); Darwin.close(fds[1]); return nil }
        return (fds[0],fds[1])
    }, configure: { fcntl($0,F_SETFD,FD_CLOEXEC) == 0 }, spawn: { path,arguments,out,err,flags,mask,defaults in
        var actions:posix_spawn_file_actions_t?, attributes:posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }; defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }; defer { posix_spawnattr_destroy(&attributes) }
        var signalMask = sigset_t(), signalDefaults = sigset_t(); sigemptyset(&signalMask); sigemptyset(&signalDefaults)
        for signal in mask { sigaddset(&signalMask,signal) }; for signal in defaults { sigaddset(&signalDefaults,signal) }
        guard posix_spawnattr_setflags(&attributes,flags) == 0,
              posix_spawnattr_setsigmask(&attributes,&signalMask) == 0, posix_spawnattr_setsigdefault(&attributes,&signalDefaults) == 0,
              posix_spawn_file_actions_adddup2(&actions,out,STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions,err,STDERR_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions,STDIN_FILENO,"/dev/null",O_RDONLY,0) == 0 else { return nil }
        let argv = ([path] + arguments).map { $0.withCString { strdup($0) } }, env = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin","LANG=C"].map { $0.withCString { strdup($0) } }
        defer { (argv+env).forEach { free($0) } }
        guard argv.allSatisfy({$0 != nil}),env.allSatisfy({$0 != nil}) else { return nil }
        var args=argv+[nil], environment=env+[nil], pid:pid_t=0
        return posix_spawn(&pid,path,&actions,&attributes,&args,&environment) == 0 ? pid : nil
    }, read: { fd in
        var bytes=[UInt8](repeating:0,count:4096)
        let n=bytes.withUnsafeMutableBytes { Darwin.read(fd,$0.baseAddress,$0.count) }
        if n>0 {return .data(Data(bytes.prefix(n)))};if n==0{return .eof}
        return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR ? .idle:.failed
    }, reap: { pid in
        var status:Int32=0;let result=waitpid(pid,&status,WNOHANG)
        if result == pid { return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f) }
        return result < 0 && errno == ECHILD ? 127:nil
    }, signal: { _ = Darwin.kill($0,$1) }, close: { _ = Darwin.close($0) }) }
}
final class OwnedNetworkQualityChild {
    private let operations:NetworkSpeedChildOperations
    private var reader:Int32 = -1, writer:Int32 = -1, errorReader:Int32 = -1, errorWriter:Int32 = -1, pid:pid_t=0
    private var reaped=false, errorEnd=false
    init(operations:NetworkSpeedChildOperations = .live) { self.operations=operations }
    func start(_ path:String,_ arguments:[String])->Bool {
        guard pid==0,path=="/usr/bin/networkQuality",arguments==["-c","-M","60"],let output=operations.pipe() else{return false}
        reader=output.0;writer=output.1
        guard let errors=operations.pipe() else{return false};errorReader=errors.0;errorWriter=errors.1
        guard [reader,writer,errorReader,errorWriter].allSatisfy(operations.configure) else{return false}
        let child=operations.spawn(path,arguments,writer,errorWriter,Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF),[],[SIGTERM,SIGINT,SIGPIPE])
        operations.close(writer);writer = -1;operations.close(errorWriter);errorWriter = -1
        guard let child,child>0 else{return false};pid=child;return true
    }
    func read()->NetworkSpeedRead {
        drainErrors()
        return operations.read(reader)
    }
    func reap()->Int32? {
        // Stderr keeps draining until the child exits, also after stdout EOF, so a
        // child blocked on a full stderr pipe can still finish.
        if pid>0,!reaped { drainErrors() }
        guard pid>0,!reaped,let status=operations.reap(pid) else{return nil};reaped=true;return status
    }
    /// Bounded per call (at most 16 chunks); stderr is discarded, never parsed/logged.
    private func drainErrors() {
        for _ in 0..<16 where !errorEnd {
            switch operations.read(errorReader) {
            case .eof,.failed: errorEnd=true
            case .idle: return
            case .data: continue
            }
        }
    }
    func signal(_ value:Int32) { if pid>0,!reaped { operations.signal(pid,value) } }
    func close() {
        for fd in [reader,writer,errorReader,errorWriter] where fd>=0 {operations.close(fd)}
        reader = -1;writer = -1;errorReader = -1;errorWriter = -1
    }
}

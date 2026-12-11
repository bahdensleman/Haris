import Foundation
import Darwin

public enum Shell {
    /// Runs a tool with one monotonic deadline for stdout and direct-child exit.
    /// Blocking; call off the main thread. Failure never returns partial output.
    public static func run(_ path: String, _ args: [String], timeout: TimeInterval = 10, maxBytes: Int = 1 << 20) -> Data? {
        guard let result = runWithStatus(path, args, timeout: timeout, maxBytes: maxBytes), result.status == 0 else { return nil }
        return result.data
    }
    public static func runWithStatus(_ path: String, _ args: [String], timeout: TimeInterval = 10, maxBytes: Int = 1 << 20) -> (data: Data, status: Int32)? {
        let process = Process()
        var pipe: Pipe?
        let operations = Operations(
            pipe: {
                let created = Pipe()
                pipe = created
                return (created.fileHandleForReading.fileDescriptor, created.fileHandleForWriting.fileDescriptor)
            },
            launch: { path, args, _ in
                guard let pipe else { return false }
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = args
                // An explicit FileHandle leaves the parent's write end owned by this loop.
                // Giving Process the Pipe itself would let it close that end during launch.
                process.standardOutput = pipe.fileHandleForWriting
                process.standardError = FileHandle.nullDevice
                do { try process.run(); return true } catch { return false }
            },
            nonblocking: { fd in
                let flags = fcntl(fd, F_GETFL)
                return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
            },
            poll: { fd, milliseconds in
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, Int32(milliseconds))
                if ready < 0 { return errno == EINTR ? .interrupted : .failure }
                if ready == 0 { return .timeout }
                return descriptor.revents & Int16(POLLNVAL) != 0 ? .invalid : .ready
            },
            read: { fd, capacity in
                var bytes = [UInt8](repeating: 0, count: capacity)
                let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 { return .bytes(Data(bytes.prefix(count))) }
                if count == 0 { return .eof }
                if errno == EAGAIN || errno == EWOULDBLOCK { return .wouldBlock }
                return errno == EINTR ? .interrupted : .failure
            },
            clock: { DispatchTime.now().uptimeNanoseconds },
            running: { process.isRunning },
            exitStatus: { (process.terminationReason == .exit, process.terminationStatus) },
            sleep: { usleep($0) },
            terminate: { process.terminate() },
            kill: { Darwin.kill(process.processIdentifier, SIGKILL) },
            wait: { process.waitUntilExit() },
            close: { fd in
                guard let pipe else { return }
                // Close through FileHandle so its deinit cannot close a reused descriptor.
                let handle = fd == pipe.fileHandleForReading.fileDescriptor
                    ? pipe.fileHandleForReading : pipe.fileHandleForWriting
                try? handle.close()
            })
        return runWithStatus(path, args, timeout: timeout, maxBytes: maxBytes, operations: operations)
    }
}

// The same bounded process loop serves injected and live operations.
extension Shell {
    enum PollResult { case ready, timeout, interrupted, invalid, failure }
    enum ReadResult { case bytes(Data), eof, wouldBlock, interrupted, failure }
    struct Operations {
        let pipe: () -> (read: Int32, write: Int32)?
        let launch: (String, [String], Int32) -> Bool
        let nonblocking: (Int32) -> Bool
        let poll: (Int32, Int) -> PollResult
        let read: (Int32, Int) -> ReadResult
        let clock: () -> UInt64
        let running: () -> Bool
        let exitStatus: () -> (normal: Bool, code: Int32)
        let sleep: (UInt32) -> Void
        let terminate: () -> Void
        let kill: () -> Void
        let wait: () -> Void
        let close: (Int32) -> Void
    }
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 10,
                    maxBytes: Int = 1 << 20, operations: Operations) -> Data? {
        guard let result = runWithStatus(path, args, timeout: timeout, maxBytes: maxBytes, operations: operations), result.status == 0 else { return nil }
        return result.data
    }
    static func runWithStatus(_ path: String, _ args: [String], timeout: TimeInterval = 10,
                              maxBytes: Int = 1 << 20, operations: Operations) -> (data: Data, status: Int32)? {
        let duration = max(0, min(timeout.isFinite ? timeout : 0, 3600))
        let deadline = operations.clock() &+ UInt64(duration * 1_000_000_000)
        func remainingMs() -> Int {
            let now = operations.clock()
            return now >= deadline ? 0 : Int((deadline - now) / 1_000_000)
        }
        guard maxBytes >= 0, let pipe = operations.pipe() else { return nil }
        defer { operations.close(pipe.read) }
        var writeOpen = true
        defer { if writeOpen { operations.close(pipe.write) } }
        guard operations.launch(path, args, pipe.write) else { return nil }
        operations.close(pipe.write)
        writeOpen = false
        // Every launched direct child is reaped once, including all early failures.
        var reaped = false
        defer {
            if !reaped {
                if operations.running() {
                    operations.terminate()
                    let graceEnd = operations.clock() &+ 2_000_000_000
                    while operations.running() && operations.clock() < graceEnd { operations.sleep(20_000) }
                    if operations.running() { operations.kill() }
                }
                operations.wait()
            }
        }
        guard operations.nonblocking(pipe.read) else { return nil }
        var data = Data()
        readLoop: while true {
            let ms = remainingMs()
            guard ms > 0 else { return nil }
            switch operations.poll(pipe.read, min(ms, 100)) {
            case .failure, .invalid: return nil
            case .timeout, .interrupted: continue
            case .ready: break
            }
            while true {
                switch operations.read(pipe.read, 64 * 1024) {
                case .bytes(let chunk):
                    guard chunk.count <= maxBytes - data.count else { return nil }
                    data.append(chunk)
                case .eof: break readLoop
                case .wouldBlock: continue readLoop
                case .interrupted: continue
                case .failure: return nil
                }
            }
        }
        while operations.running() && remainingMs() > 0 { operations.sleep(20_000) }
        guard !operations.running() else { return nil }
        operations.wait()
        reaped = true
        let status = operations.exitStatus()
        return status.normal ? (data, status.code) : nil
    }
}

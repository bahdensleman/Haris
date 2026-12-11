import Foundation
import IOKit

/// One process's accumulated GPU time from the IORegistry's GPU clients (1.2 GPU popover).
struct GPUAppCounter: Equatable {
    var pid: Int32
    var name: String
    var gpuTimeNanos: UInt64
}

/// Reads a GPU client's `IOUserClientCreator` text (`"pid 971, NotificationCent"`) and the
/// `accumulatedGPUTime` of its `AppUsage` entries.
enum GPUClientParser {
    static func pid(fromCreator creator: String) -> Int32? { parse(creator)?.pid }
    static func name(fromCreator creator: String) -> String? { parse(creator)?.name }

    /// "pid ", ASCII digits that fit `Int32`, ", ", then a non-empty name; anything else is nil.
    private static func parse(_ creator: String) -> (pid: Int32, name: String)? {
        let text = Substring(creator)
        guard text.hasPrefix("pid ") else { return nil }
        let rest = text.dropFirst(4)
        guard let comma = rest.firstIndex(of: ",") else { return nil }
        let digits = rest[..<comma]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let pid = Int32(digits) else { return nil }
        let tail = rest[rest.index(after: comma)...]
        guard tail.hasPrefix(" ") else { return nil }
        let name = String(tail.dropFirst())
        return name.isEmpty ? nil : (pid, name)
    }

    /// The sum of the Metal entries' non-negative whole `accumulatedGPUTime` values, in nanoseconds;
    /// entries of another or no `API`, and missing, negative or non-numeric values, are ignored.
    static func gpuTimeNanos(_ appUsage: [[String: Any]]) -> UInt64 {
        appUsage.reduce(UInt64(0)) { total, entry in
            guard entry["API"] as? String == "Metal",
                  let nanos = entry["accumulatedGPUTime"].flatMap(nanoseconds) else { return total }
            let (sum, overflow) = total.addingReportingOverflow(nanos)
            return overflow ? .max : sum
        }
    }

    private static func nanoseconds(_ value: Any) -> UInt64? {
        // A CoreFoundation boolean is not a time.
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        if let unsigned = value as? UInt64 { return unsigned }
        if let signed = value as? Int64 { return signed >= 0 ? UInt64(signed) : nil }
        if let signed = value as? Int { return signed >= 0 ? UInt64(signed) : nil }
        return nil
    }

    /// One counter per pid, summing its clients and keeping the first name; unparsable creators are skipped.
    static func counters(from clients: [(creator: String, appUsage: [[String: Any]])]) -> [GPUAppCounter] {
        var counters: [GPUAppCounter] = []
        var index: [Int32: Int] = [:]
        for client in clients {
            guard let parsed = parse(client.creator) else { continue }
            let nanos = gpuTimeNanos(client.appUsage)
            if let at = index[parsed.pid] {
                let (sum, overflow) = counters[at].gpuTimeNanos.addingReportingOverflow(nanos)
                counters[at].gpuTimeNanos = overflow ? .max : sum
            } else {
                index[parsed.pid] = counters.count
                counters.append(GPUAppCounter(pid: parsed.pid, name: parsed.name, gpuTimeNanos: nanos))
            }
        }
        return counters
    }
}

/// One process's share of GPU time, in percent.
struct GPUAppRate: Equatable {
    var pid: Int32
    var name: String
    var percent: Double
}

/// Turns successive counter snapshots into shares of GPU time, per pid and name.
struct GPUAppRates {
    let maximumGap: Double
    private var previous: [Key: UInt64] = [:]
    private var previousAt: Double?
    /// True when the latest snapshot started over because of a gap above `maximumGap`.
    private(set) var startedOver = false

    init(maximumGap: Double) { self.maximumGap = maximumGap }

    private struct Key: Hashable {
        var pid: Int32
        var name: String
    }

    /// The shares since the previous snapshot; nil until there are two usable snapshots.
    /// A process first seen (including a pid reused under another name) has no share; a
    /// counter that went back (a new process on that pid) has none; a gap above
    /// `maximumGap` starts over.
    mutating func rates(from counters: [GPUAppCounter], at time: Double) -> [GPUAppRate]? {
        startedOver = false
        guard time.isFinite else { return nil }
        guard let previousAt else {
            store(counters, at: time)
            return nil
        }
        let elapsed = time - previousAt
        // No time passed (or the clock went back): keep the earlier snapshot as the baseline.
        guard elapsed > 0 else { return nil }
        let earlier = previous
        store(counters, at: time)
        guard elapsed <= maximumGap else {
            startedOver = true
            return nil
        }
        var seen = Set<Key>()
        return counters.compactMap { counter in
            let key = Key(pid: counter.pid, name: counter.name)
            guard seen.insert(key).inserted, let before = earlier[key], counter.gpuTimeNanos >= before else { return nil }
            let percent = Double(counter.gpuTimeNanos - before) / (elapsed * 1e9) * 100
            return GPUAppRate(pid: counter.pid, name: counter.name, percent: percent)
        }
    }

    private mutating func store(_ counters: [GPUAppCounter], at time: Double) {
        previous = Dictionary(counters.map { (Key(pid: $0.pid, name: $0.name), $0.gpuTimeNanos) }, uniquingKeysWith: { first, _ in first })
        previousAt = time
    }
}

/// What the GPU apps sampler last learned: still measuring, the clients could not be read, or the shares.
enum GPUAppsSample: Equatable {
    case measuring
    case unavailable
    case rates([GPUAppRate])
}

/// Reads the busiest GPU apps while the GPU popover is open.
protocol GPUAppsSampling: AnyObject {
    /// Starts one read per interval; `deliver` runs on the main thread with the shares, or
    /// `.unavailable` when the GPU clients could not be read. Nothing is delivered before two
    /// reads; a gap that starts over after shares were delivered delivers `.measuring` once.
    func start(deliver: @escaping (GPUAppsSample) -> Void)
    func stop()
}

/// One IORegistry read per second off the main thread, only while the popover is open.
final class LiveGPUAppsSampler: GPUAppsSampling {
    /// The popover samples every second; a longer gap (sleep) gives no share.
    static let maximumGap: Double = 10

    private let read: () -> [GPUAppCounter]?
    private let clock: () -> Double
    private let interval: TimeInterval
    private let every: (Double, @escaping () -> Void) -> () -> Void
    private let queue = DispatchQueue(label: "com.bysamra.Haris.gpu-apps", qos: .utility)
    /// The running reads; a new start or a stop replaces it, so late results of an old run are dropped.
    private var run: Run?

    /// One start's state: `pending` and `cancel` on the main thread, `rates` and `shown` on
    /// the queue, `stopped` on any thread.
    private final class Run {
        let stopped = SamplerStopFlag()
        var rates = GPUAppRates(maximumGap: LiveGPUAppsSampler.maximumGap)
        /// Shares were delivered since the last start-over.
        var shown = false
        /// Ticks queued or running; a slow read never builds a backlog beyond one waiting tick.
        var pending = 0
        var cancel: (() -> Void)?
    }

    /// `every` schedules the repeating tick and returns its cancel; tests drive it by hand.
    init(read: @escaping () -> [GPUAppCounter]? = GPUClientRegistry.read,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, interval: TimeInterval = 1,
         every: @escaping (Double, @escaping () -> Void) -> () -> Void = AlertsController.repeating) {
        self.read = read
        self.clock = clock
        self.interval = interval
        self.every = every
    }

    deinit { run?.stopped.stop(); run?.cancel?() }

    func start(deliver: @escaping (GPUAppsSample) -> Void) {
        stop()
        let run = Run()
        self.run = run
        let tick: () -> Void = { [weak self, weak run] in
            guard let self, let run, self.run === run, run.pending < 2 else { return }
            run.pending += 1
            self.queue.async { [weak self, read = self.read, clock = self.clock] in
                // Stopped while queued: never read the GPU clients.
                guard !run.stopped.isStopped else { return }
                // nil: nothing to deliver (no shares yet).
                let result: GPUAppsSample?
                if let counters = read() {
                    if let rates = run.rates.rates(from: counters, at: clock()) {
                        run.shown = true
                        result = .rates(rates)
                    } else if run.rates.startedOver && run.shown {
                        // A gap (sleep) after shares were shown: the old rows go until a new pair.
                        run.shown = false
                        result = .measuring
                    } else {
                        result = nil
                    }
                } else {
                    result = .unavailable
                }
                DispatchQueue.main.async { [weak self] in
                    run.pending -= 1
                    guard let self, self.run === run, let result else { return }
                    deliver(result)
                }
            }
        }
        tick()
        run.cancel = every(interval, tick)
    }

    func stop() {
        run?.stopped.stop()
        run?.cancel?()
        run = nil
    }
}

/// The live IORegistry walk over each `IOAccelerator`'s clients, through public IOKit only and
/// with no privilege: each client's `IOUserClientCreator` and `AppUsage`.
enum GPUClientRegistry {
    /// The most clients read in one walk, so an unusual registry never makes a read unbounded.
    static let childLimit = 4_096

    /// The walk's counters; nil when the walk was cut short at `childLimit` or no client carried a
    /// readable `AppUsage` array (so an unsupported registry is not available, never a zero).
    /// Clients without one are skipped.
    static func counters(from clients: [(creator: String, appUsage: [[String: Any]]?)], truncated: Bool) -> [GPUAppCounter]? {
        guard !truncated else { return nil }
        let readable = clients.compactMap { client in client.appUsage.map { (creator: client.creator, appUsage: $0) } }
        return readable.isEmpty ? nil : GPUClientParser.counters(from: readable)
    }

    /// nil when no accelerator matched, an iterator could not be made, the walk was cut short or
    /// no client was measurable.
    static func read() -> [GPUAppCounter]? {
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(accelerators) }
        var clients: [(creator: String, appUsage: [[String: Any]]?)] = []
        var matched = false
        var truncated = false
        var visited = 0
        while !truncated {
            let accelerator = IOIteratorNext(accelerators)
            guard accelerator != 0 else { break }
            defer { IOObjectRelease(accelerator) }
            matched = true
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { return nil }
            defer { IOObjectRelease(children) }
            while visited < childLimit {
                let child = IOIteratorNext(children)
                guard child != 0 else { break }
                defer { IOObjectRelease(child) }
                visited += 1
                guard let creator = property(child, "IOUserClientCreator") as? String else { continue }
                clients.append((creator, property(child, "AppUsage") as? [[String: Any]]))
            }
            if visited >= childLimit {
                // Stopped at the limit: a further child means the walk is incomplete.
                let next = IOIteratorNext(children)
                if next != 0 {
                    IOObjectRelease(next)
                    truncated = true
                }
            }
        }
        return matched ? counters(from: clients, truncated: truncated) : nil
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

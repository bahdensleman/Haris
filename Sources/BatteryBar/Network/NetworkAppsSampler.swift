import Foundation

/// One process's network byte counters from a `nettop` snapshot (1.2 network popover).
struct NetworkAppCounter: Equatable {
    var pid: Int32
    var name: String
    var bytesIn: UInt64
    var bytesOut: UInt64
}

/// Reads `nettop -P -x -J bytes_in,bytes_out -L 1` CSV: a header line, then
/// `time,<name>.<pid>,<bytes_in>,<bytes_out>,` per process. A name may hold dots;
/// the pid follows the last one. Lines that do not fit are skipped.
enum NettopParser {
    static func parse(_ csv: String) -> [NetworkAppCounter] {
        csv.split(whereSeparator: \.isNewline).compactMap { line in
            var fields = line.split(separator: ",", omittingEmptySubsequences: false)
            if fields.count == 5, fields[4].trimmingCharacters(in: .whitespaces).isEmpty { fields.removeLast() }
            guard fields.count == 4, let dot = fields[1].lastIndex(of: ".") else { return nil }
            let name = String(fields[1][..<dot]), pidText = fields[1][fields[1].index(after: dot)...]
            guard !name.isEmpty, let pid = digits(pidText).flatMap({ Int32($0) }),
                  let bytesIn = digits(fields[2]).flatMap({ UInt64($0) }),
                  let bytesOut = digits(fields[3]).flatMap({ UInt64($0) }) else { return nil }
            return NetworkAppCounter(pid: pid, name: name, bytesIn: bytesIn, bytesOut: bytesOut)
        }
    }

    /// The text when it is ASCII digits only.
    private static func digits(_ text: Substring) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else { return nil }
        return trimmed
    }
}

/// One process's download and upload rate in bytes per second.
struct NetworkAppRate: Equatable {
    var pid: Int32
    var name: String
    var downRate: Double
    var upRate: Double
}

/// Turns successive counter snapshots into rates, keyed by pid and name.
struct NetworkAppRates {
    let maximumGap: Double
    private var previous: [NetworkAppCounter] = []
    private var previousAt: Double?
    /// True when the latest snapshot started over because of a gap above `maximumGap`.
    private(set) var startedOver = false

    init(maximumGap: Double) { self.maximumGap = maximumGap }

    private struct Key: Hashable {
        var pid: Int32
        var name: String
    }

    /// The rates since the previous snapshot; nil until there are two usable snapshots.
    /// A process whose counter went back (a reset) has no rate; a gap above
    /// `maximumGap` starts over.
    mutating func rates(from counters: [NetworkAppCounter], at time: Double) -> [NetworkAppRate]? {
        startedOver = false
        guard time.isFinite else { return nil }
        guard let previousAt else {
            previous = counters; self.previousAt = time
            return nil
        }
        let elapsed = time - previousAt
        // No time passed (or the clock went back): keep the earlier snapshot as the baseline.
        guard elapsed > 0 else { return nil }
        let earlier = Dictionary(previous.map { (Key(pid: $0.pid, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first })
        previous = counters; self.previousAt = time
        guard elapsed <= maximumGap else {
            startedOver = true
            return nil
        }
        var seen = Set<Key>()
        return counters.compactMap { counter in
            let key = Key(pid: counter.pid, name: counter.name)
            guard seen.insert(key).inserted, let before = earlier[key],
                  counter.bytesIn >= before.bytesIn, counter.bytesOut >= before.bytesOut else { return nil }
            return NetworkAppRate(pid: counter.pid, name: counter.name, downRate: Double(counter.bytesIn - before.bytesIn) / elapsed,
                                  upRate: Double(counter.bytesOut - before.bytesOut) / elapsed)
        }
    }
}

/// What the apps sampler last learned: still measuring, nettop could not be read, or the rates.
enum NetworkAppsSample: Equatable {
    case measuring
    case unavailable
    case rates([NetworkAppRate])
}

/// Reads the busiest network apps while the network popover is open.
protocol NetworkAppsSampling: AnyObject {
    /// Starts one snapshot per interval; `deliver` runs on the main thread with the rates,
    /// or `.unavailable` when nettop could not be read. Nothing is delivered before two snapshots;
    /// a gap that starts over after rates were delivered delivers `.measuring` once.
    func start(deliver: @escaping (NetworkAppsSample) -> Void)
    func stop()
}

/// One bounded `nettop` snapshot per second through Haris's own Shell, off the main thread.
final class LiveNetworkAppsSampler: NetworkAppsSampling {
    static let arguments = ["-P", "-x", "-J", "bytes_in,bytes_out", "-L", "1", "-t", "external"]
    /// The popover samples every second; a longer gap (sleep) gives no rate.
    static let maximumGap: Double = 10

    private let nettop: ([String]) -> Data?
    private let clock: () -> Double
    private let interval: TimeInterval
    private let every: (Double, @escaping () -> Void) -> () -> Void
    private let queue = DispatchQueue(label: "com.bysamra.Haris.network-apps", qos: .utility)
    /// The running snapshots; a new start or a stop replaces it, so late results of an old run are dropped.
    private var run: Run?

    /// One start's state: `pending` and `cancel` on the main thread, `rates` and `shown` on
    /// the queue, `stopped` on any thread.
    private final class Run {
        let stopped = SamplerStopFlag()
        var rates = NetworkAppRates(maximumGap: LiveNetworkAppsSampler.maximumGap)
        /// Rates were delivered since the last start-over.
        var shown = false
        /// Ticks queued or running; a slow tool never builds a backlog beyond one waiting tick.
        var pending = 0
        var cancel: (() -> Void)?
    }

    /// `every` schedules the repeating tick and returns its cancel; tests drive it by hand.
    init(nettop: @escaping ([String]) -> Data? = { Shell.run("/usr/bin/nettop", $0, timeout: 5) },
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, interval: TimeInterval = 1,
         every: @escaping (Double, @escaping () -> Void) -> () -> Void = AlertsController.repeating) {
        self.nettop = nettop
        self.clock = clock
        self.interval = interval
        self.every = every
    }

    deinit { run?.stopped.stop(); run?.cancel?() }

    func start(deliver: @escaping (NetworkAppsSample) -> Void) {
        stop()
        let run = Run()
        self.run = run
        let tick: () -> Void = { [weak self, weak run] in
            guard let self, let run, self.run === run, run.pending < 2 else { return }
            run.pending += 1
            self.queue.async { [weak self, nettop = self.nettop, clock = self.clock] in
                // Stopped while queued: never run nettop.
                guard !run.stopped.isStopped else { return }
                // nil: nothing to deliver (no rates yet).
                let result: NetworkAppsSample?
                if let data = nettop(Self.arguments) {
                    if let rates = run.rates.rates(from: NettopParser.parse(String(decoding: data, as: UTF8.self)), at: clock()) {
                        run.shown = true
                        result = .rates(rates)
                    } else if run.rates.startedOver && run.shown {
                        // A gap (sleep) after rates were shown: the old rows go until a new pair.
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

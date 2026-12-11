import Foundation

/// One ping to the router: its round trip in milliseconds, or nil when it was lost (1.2 network popover).
struct RouterPing: Equatable {
    var roundTripMs: Double?
}

/// Reads one `ping -c 1 -q` run's summary.
enum RouterPingParser {
    /// The ping's result, or nil when the output is not ping's (no "packets transmitted" line).
    static func parse(_ output: String) -> RouterPing? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let counts = lines.first(where: { $0.contains("packets transmitted") }) else { return nil }
        // "1 packets transmitted, 1 packets received, 0.0% packet loss"
        let fields = counts.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let receivedField = fields.first(where: { $0.hasSuffix("received") }),
              let received = receivedField.split(separator: " ").first.flatMap({ Int($0) }) else { return nil }
        guard received > 0 else { return RouterPing(roundTripMs: nil) }
        // "round-trip min/avg/max/stddev = 2.662/2.662/2.662/0.000 ms"; stddev may read "nan" for one reply.
        guard let summary = lines.first(where: { $0.hasPrefix("round-trip") }),
              let values = summary.split(separator: "=").dropFirst().first else { return RouterPing(roundTripMs: nil) }
        let numbers = values.trimmingCharacters(in: .whitespaces).split(separator: " ").first?.split(separator: "/") ?? []
        guard numbers.count >= 2, let average = Double(numbers[1]), average.isFinite, average >= 0 else {
            return RouterPing(roundTripMs: nil)
        }
        return RouterPing(roundTripMs: average)
    }
}

/// The last `size` pings: latency, jitter and packet loss over them.
struct RouterLatencyWindow: Equatable {
    static let size = 10
    private(set) var pings: [RouterPing] = []

    init() {}

    mutating func add(_ ping: RouterPing) {
        pings.append(ping)
        if pings.count > Self.size { pings.removeFirst(pings.count - Self.size) }
    }

    /// How many results the window holds.
    var count: Int { pings.count }
    private var roundTrips: [Double] { pings.compactMap(\.roundTripMs) }
    /// The mean round trip of the successful pings; nil without one.
    var latencyMs: Double? {
        let trips = roundTrips
        return trips.isEmpty ? nil : trips.reduce(0, +) / Double(trips.count)
    }
    /// The mean absolute difference between consecutive successful round trips; nil with fewer than two.
    var jitterMs: Double? {
        let trips = roundTrips
        guard trips.count >= 2 else { return nil }
        let changes = zip(trips, trips.dropFirst()).map { abs($1 - $0) }
        return changes.reduce(0, +) / Double(changes.count)
    }
    /// Lost pings as a percent of those sent in the window; nil before any result.
    var lossPercent: Double? {
        guard !pings.isEmpty else { return nil }
        return Double(pings.filter { $0.roundTripMs == nil }.count) / Double(pings.count) * 100
    }
}

/// A stop that a sampler's utility queue can see: `stop()` sets it on the main thread and a
/// queued tick checks it before running its tool, so nothing queued runs after a stop.
final class SamplerStopFlag {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped = true; lock.unlock() }
}

/// Pings the router while the network popover is open.
protocol RouterLatencySampling: AnyObject {
    /// Starts one ping per interval to `router`; `deliver` runs on the main thread after each.
    func start(router: String, deliver: @escaping (RouterLatencyWindow) -> Void)
    func stop()
}

/// One bounded `ping` per second through Haris's own Shell, off the main thread.
final class LiveRouterLatencySampler: RouterLatencySampling {
    private let ping: ([String]) -> Data?
    private let clock: () -> Double
    private let interval: TimeInterval
    private let every: (Double, @escaping () -> Void) -> () -> Void
    private let queue = DispatchQueue(label: "com.bysamra.Haris.router-latency", qos: .utility)
    /// The running pings; a new start or a stop replaces it, so late results of an old run are dropped.
    private var run: Run?

    /// One start's state: `stopped` on any thread, the rest on the main thread only.
    private final class Run {
        let stopped = SamplerStopFlag()
        var window = RouterLatencyWindow()
        /// Ticks queued or running; a slow tool never builds a backlog beyond one waiting tick.
        var pending = 0
        var cancel: (() -> Void)?
    }

    /// `every` schedules the repeating tick and returns its cancel; tests drive it by hand.
    init(ping: @escaping ([String]) -> Data? = { Shell.run("/sbin/ping", $0, timeout: 3) },
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, interval: TimeInterval = 1,
         every: @escaping (Double, @escaping () -> Void) -> () -> Void = AlertsController.repeating) {
        self.ping = ping
        self.clock = clock
        self.interval = interval
        self.every = every
    }

    deinit { run?.stopped.stop(); run?.cancel?() }

    /// One reply, numeric output, a summary only, at most a second's wait.
    static func arguments(router: String) -> [String] {
        ["-c", "1", "-W", "1000", "-n", "-q", router]
    }

    /// True only for a dotted-quad IPv4 address, so nothing else reaches ping.
    /// Each part is 1–3 ASCII digits, 0–255, without a leading zero (ping would read it as octal).
    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            let bytes = Array(part.utf8)
            guard (1...3).contains(bytes.count), bytes.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
                  bytes.count == 1 || bytes[0] != UInt8(ascii: "0"), let value = Int(part) else { return false }
            return value <= 255
        }
    }

    func start(router: String, deliver: @escaping (RouterLatencyWindow) -> Void) {
        stop()
        guard Self.isIPv4(router) else { return }
        let run = Run()
        self.run = run
        let arguments = Self.arguments(router: router)
        let tick: () -> Void = { [weak self, weak run] in
            guard let self, let run, self.run === run, run.pending < 2 else { return }
            run.pending += 1
            self.queue.async { [weak self, ping = self.ping] in
                // Stopped while queued: never ping.
                guard !run.stopped.isStopped else { return }
                let output = ping(arguments)
                // No output (ping exits non-zero without a reply) or no summary: a lost ping.
                let result = output.flatMap { String(data: $0, encoding: .utf8) }.flatMap(RouterPingParser.parse) ?? RouterPing(roundTripMs: nil)
                DispatchQueue.main.async { [weak self] in
                    run.pending -= 1
                    guard let self, self.run === run else { return }
                    run.window.add(result)
                    deliver(run.window)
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

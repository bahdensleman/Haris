import Foundation

/// 1.1.1 T4b (owner decision B): live CPU % per process from the CPU time `ps`
/// reports. Between two reads, a process's CPU % is the CPU seconds it used divided
/// by the seconds between the reads, × 100: 100 % is one core, as in Activity
/// Monitor. A process without a usable earlier read gets no rate here, and callers
/// show ps's own %CPU estimate instead.
public struct ProcessCPURates {
    /// Reads further apart than this give an average over the gap, not a live rate.
    public let maximumGap: Double
    private var previous: [String: Double] = [:]
    private var previousTime: Double?

    public init(maximumGap: Double) { self.maximumGap = maximumGap }

    /// `cpuSeconds` maps a process key (its pid with its command, so a reused pid is a
    /// new process) to its total CPU seconds, read at the monotonic time `now`.
    public mutating func update(_ cpuSeconds: [String: Double], at now: Double) -> [String: Double] {
        defer { previous = cpuSeconds; previousTime = now }
        guard let before = previousTime, now > before, now - before <= maximumGap else { return [:] }
        var rates: [String: Double] = [:]
        for (key, seconds) in cpuSeconds {
            // Less CPU time than before is another process with the same key.
            guard let old = previous[key], seconds >= old else { continue }
            rates[key] = (seconds - old) / (now - before) * 100
        }
        return rates
    }

    /// ps's `time` column: `M:SS.CC` (minutes unbounded), `H:MM:SS.CC` or `D-HH:MM:SS.CC`.
    public static func seconds<S: StringProtocol>(_ text: S) -> Double? {
        var rest = Substring(text)
        var days = 0.0, hasDays = false
        if let dash = rest.firstIndex(of: "-") {
            guard let value = whole(rest[..<dash]) else { return nil }
            days = value; hasDays = true
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 || (parts.count == 2 && !hasDays) else { return nil }
        let second = parts[parts.count - 1].split(separator: ".", omittingEmptySubsequences: false)
        guard second.count <= 2, second[0].count == 2, let seconds = whole(second[0]), seconds < 60,
              let minutes = whole(parts[parts.count - 2]) else { return nil }
        var total = minutes * 60 + seconds
        if second.count == 2 {
            guard (1...6).contains(second[1].count), let fraction = whole(second[1]) else { return nil }
            total += fraction / pow(10, Double(second[1].count))
        }
        if parts.count == 3 {
            guard parts[1].count == 2, minutes < 60, let hours = whole(parts[0]) else { return nil }
            // After a day count the hours are a time of day: two digits, below 24.
            guard !hasDays || (parts[0].count == 2 && hours < 24) else { return nil }
            total += hours * 3_600
        }
        return total + days * 86_400
    }

    private static func whole(_ text: Substring) -> Double? {
        guard (1...12).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Double(text)
    }
}

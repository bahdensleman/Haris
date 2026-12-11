import Foundation
import BatteryBarCore
import BatteryBarPlatform

/// Reads every running process's CPU use for the Busy App rule.
protocol ProcessSampler: AnyObject {
    /// Delivers on the main thread: the processes (nil when they couldn't be read)
    /// and the monotonic time they were read.
    func sample(_ done: @escaping ([ProcessUse]?, Double) -> Void)
}

/// `ps` through Haris's own Shell, off the main thread.
final class LiveProcessSampler: ProcessSampler {
    private let queue = DispatchQueue(label: "haris.alerts.processes", qos: .utility)
    /// The previous read's CPU times, used only on `queue`.
    private var rates = ProcessCPURates(maximumGap: LiveProcessSampler.maximumGap)
    private let clock: () -> Double
    private let ps: ([String]) -> Data?
    /// B7 (Issue #478): sorts each process into its app's row; nil keeps one row per process.
    private let group: ((String, String) -> ProcessGroup)?
    /// Names each row on the main thread, as the lists do.
    private let resolve: (ProcessUse) -> ProcessUse
    init(clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         ps: @escaping ([String]) -> Data? = { Shell.run("/bin/ps", $0, timeout: 10) },
         group: ((String, String) -> ProcessGroup)? = nil, resolve: ((ProcessUse) -> ProcessUse)? = nil) {
        self.clock = clock; self.ps = ps; self.group = group; self.resolve = resolve ?? { $0 }
    }

    /// The live app's sampler: an app's processes are one row, named by the resolver every list uses.
    static func named(by resolver: ProcessIdentityResolver,
                      clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
                      ps: @escaping ([String]) -> Data? = { Shell.run("/bin/ps", $0, timeout: 10) }) -> LiveProcessSampler {
        // The home folder only marks a tool's kind, which the alert never shows; the resolver keeps its own.
        LiveProcessSampler(clock: clock, ps: ps, group: { ProcessGrouping.group(path: $0, name: $1) }, resolve: { use in
            ProcessUse(id: use.id, name: resolver.identity(forKey: use.id, hint: use.name).name, percent: use.percent)
        })
    }

    func sample(_ done: @escaping ([ProcessUse]?, Double) -> Void) {
        let clock = clock, resolve = resolve
        queue.async { [self] in
            // Without -c, comm is the full path, so long names aren't cut at 16 characters.
            let output = ps(Self.arguments)
            let time = clock()
            let uses = output.flatMap { String(data: $0, encoding: .utf8) }.map { Self.parse($0, rates: &rates, at: time, group: group) }
            DispatchQueue.main.async { done(uses?.map(resolve), time) }
        }
    }

    static let limit = 20
    static let arguments = ["-Aeo", "pid,pcpu,time,comm", "-r"]
    /// Busy App reads once a minute; a late tick still gives a live rate, an hour's gap doesn't.
    static let maximumGap: Double = 180

    /// `ps -Aeo pid,pcpu,time,comm -r` output: the busiest first, kernel_task (pid 0)
    /// left out. The id is the pid with the full command, so a pid reused by
    /// another program is a new process; the name is the path's last part.
    /// 1.1.1 T4b: the percent is the live rate since the previous read, or ps's
    /// own %CPU estimate for a process without a usable earlier read.
    /// B7: with `group`, rows sharing a group key are summed after each process's
    /// own rate is taken; the id is the key and the name its hint. The cut comes last.
    static func parse(_ text: String, rates: inout ProcessCPURates, at time: Double,
                      group: ((String, String) -> ProcessGroup)? = nil) -> [ProcessUse] {
        var rows: [(use: ProcessUse, seconds: Double?, group: ProcessGroup?)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4, let pid = Int(fields[0]), pid > 0,
                  let percent = Double(fields[1]), percent.isFinite, percent >= 0 else { continue }
            let command = fields[3].trimmingCharacters(in: .whitespaces)
            let name = command.hasPrefix("/") ? (command as NSString).lastPathComponent : command
            guard !name.isEmpty else { continue }
            rows.append((ProcessUse(id: "\(pid) \(command)", name: name, percent: percent), ProcessCPURates.seconds(fields[2]),
                         group?(command, name)))
        }
        var times: [String: Double] = [:]
        for row in rows { if let seconds = row.seconds { times[row.use.id] = seconds } }
        let live = rates.update(times, at: time)
        var uses = rows.map { row in
            let percent = live[row.use.id] ?? row.use.percent
            guard let group = row.group else { return ProcessUse(id: row.use.id, name: row.use.name, percent: percent) }
            return ProcessUse(id: group.key, name: group.hint, percent: percent)
        }
        if group != nil {
            uses = ProcessGrouping.merge(uses, key: \.id) { ProcessUse(id: $0.id, name: $0.name, percent: $0.percent + $1.percent) }
        }
        uses.sort { $0.percent > $1.percent }
        return Array(uses.prefix(limit))
    }
}

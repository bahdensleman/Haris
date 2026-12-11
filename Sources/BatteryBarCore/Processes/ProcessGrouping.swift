import Foundation

/// What a process is, as far as its path and name tell (B7, Issue #460).
public enum ProcessKind: Equatable {
    case app, system, webContent, tool, other
}

/// The row a process belongs to: its app, a known macOS process, or itself.
public struct ProcessGroup: Equatable {
    /// The bundle path, "system:<id>", or "process:" and the path (or the name when the path is too long).
    public let key: String
    public let kind: ProcessKind
    /// Set only for an app; equals `key`.
    public let bundlePath: String?
    /// The name to show when nothing better is known.
    public let hint: String
}

/// Pure: reads no files, so grouping can never raise a permission prompt.
public enum ProcessGrouping {
    /// The longest key a record takes, as for a label.
    static let keyBytes = 1024
    private static let systemFolders = ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"]
    private static let toolFolders = ["/usr/local/", "/opt/"]

    /// The outermost app bundle in a path ("…/zoom.us.app/…/cpthost.app/…" is zoom.us.app); nil outside any.
    public static func appBundle(of path: String) -> String? {
        if let range = path.range(of: ".app/") { return String(path[..<range.lowerBound]) + ".app" }
        return path.hasSuffix(".app") ? path : nil
    }

    /// The bundle's file name without ".app".
    public static func bundleName(_ bundlePath: String) -> String {
        let name = (bundlePath as NSString).lastPathComponent
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// The group for an executable. `path` may be nil when only the name is known; `home` marks the user's own tools.
    public static func group(path: String?, name: String, home: String? = nil) -> ProcessGroup {
        if let path, let bundle = appBundle(of: path), bundle.utf8.count <= keyBytes {
            return ProcessGroup(key: bundle, kind: .app, bundlePath: bundle, hint: bundleName(bundle))
        }
        let absolute = path.flatMap { $0.hasPrefix("/") ? $0 : nil }
        let kind = absolute.map { kind(of: $0, home: home) } ?? .other
        // A plain name is trusted only where macOS keeps its own programs (Homebrew's "bird" is not iCloud),
        // or when ps gives the bare name alone; a relative path ("./externals/…/node") is not trusted.
        let bare = path.map { !$0.contains("/") } ?? true
        if bare || kind == .system, let entry = KnownProcesses.entry(forExecutableName: name) {
            return ProcessGroup(key: "system:" + entry.id, kind: entry.kind, bundlePath: nil, hint: entry.displayName)
        }
        let fileName = absolute.map { ($0 as NSString).lastPathComponent } ?? ""
        guard let hint = [name, fileName].first(where: { !$0.isEmpty }) else {
            // Its own namespace, so it never merges with a program that is really called "Unknown".
            return ProcessGroup(key: "unnamed:", kind: kind, bundlePath: nil, hint: "Unknown")
        }
        let key: String
        if let absolute, absolute.utf8.count + 8 <= keyBytes { key = "process:" + absolute } else { key = "process:" + fitted(hint, bytes: keyBytes - 8) }
        return ProcessGroup(key: key, kind: kind, bundlePath: nil, hint: hint)
    }

    /// The longest start of `text` within `bytes` UTF-8 bytes, cut between characters.
    private static func fitted(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var result = "", used = 0
        for character in text {
            let size = String(character).utf8.count
            guard used + size <= bytes else { break }
            result.append(character)
            used += size
        }
        return result
    }

    private static func kind(of path: String, home: String?) -> ProcessKind {
        if toolFolders.contains(where: path.hasPrefix) { return .tool }
        if systemFolders.contains(where: path.hasPrefix) { return .system }
        if let home, !home.isEmpty, path.hasPrefix(home.hasSuffix("/") ? home : home + "/"),
           (path as NSString).deletingLastPathComponent.hasSuffix("/bin") { return .tool }
        return .other
    }

    /// Rows sharing a key become one, in first-appearance order. A group whose `combine` fails is dropped.
    public static func merge<Row>(_ rows: [Row], key: (Row) -> String, combine: (Row, Row) -> Row?) -> [Row] {
        var order: [String] = []
        var merged: [String: Row?] = [:]
        for row in rows {
            let k = key(row)
            if let existing = merged[k] {
                merged[k] = existing.flatMap { combine($0, row) }
            } else {
                order.append(k)
                merged[k] = row
            }
        }
        return order.compactMap { merged[$0] ?? nil }
    }

    /// Process records sharing a group key become one: CPU and memory summed, members counted, the busiest member's pid kept.
    /// A record without a key groups by its name. Memory is unknown if any member's is.
    public static func merge(_ records: [ProcessRecord]) -> [ProcessRecord] {
        // The busiest member so far rides along, so the pid follows it and an earlier one wins a tie.
        typealias Row = (record: ProcessRecord, busiest: Double)
        let rows: [Row] = records.map { ($0, $0.cpuPercent.value) }
        return merge(rows, key: { $0.record.groupKey ?? "process:" + $0.record.rawExecutableName }) { a, b in
            let cpu = a.record.cpuPercent.value + b.record.cpuPercent.value
            var rss: UInt64?
            if let x = a.record.rssBytes, let y = b.record.rssBytes {
                let (sum, overflow) = x.addingReportingOverflow(y)
                guard !overflow else { return nil }
                rss = sum
            }
            let (count, countOverflow) = a.record.processCount.addingReportingOverflow(b.record.processCount)
            let bWins = b.busiest > a.busiest
            guard !countOverflow, let total = FiniteNumber(cpu),
                  let record = ProcessRecord(rawExecutableName: a.record.rawExecutableName, cpuPercent: total, rssBytes: rss,
                                             pid: bWins ? b.record.pid : a.record.pid, groupKey: a.record.groupKey,
                                             kind: a.record.kind, processCount: count) else { return nil }
            return (record, max(a.busiest, b.busiest))
        }.map(\.record)
    }
}

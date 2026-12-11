import Foundation
import DiskScanCore

/// What the last whole Home or Startup Disk scan found: its categories, shown on the
/// Overview's Disk card and in the disk popover, and its largest items. Names and sizes only.
struct DiskBreakdown: Codable, Equatable {
    struct Item: Codable, Equatable {
        let name: String
        let bytes: UInt64
        /// Set when part of its size is a protected place's last measured size
        /// (1.1.1 T1): the oldest such measurement. Missing in older files.
        var since: Date?
    }
    /// A protected place's last measured size (1.1.1 T1), kept so a scan that
    /// can't measure it still counts it.
    struct Protected: Codable, Equatable {
        /// Relative to Home, one of `ProtectedPlaces.paths`.
        let path: String
        let bytes: UInt64
        let date: Date
    }
    /// "Home" or "Startup Disk".
    let scope: String
    let date: Date
    let items: [Item]
    /// True when Haris refreshed it on its own (Issue #216); missing in older files.
    var automatic: Bool?
    /// The protected places' last measured sizes, relative to Home, for either scope; missing in older files.
    var protected: [Protected]?
    /// What the scan's bytes are used for (B8, Issue #499), largest first; nil in files
    /// written before them.
    var categories: [DiskCategory]?
    /// True when a protected place was neither read nor measured by an earlier scan,
    /// so what it holds is in no category (B8, Issue #502); missing otherwise.
    var unmeasured: Bool?

    static let scopes = ["Home", "Startup Disk"]
    static let limit = 3
    /// Only what a finished scan could have left: a known scope, one to three named,
    /// measured items, and measured categories of distinct kinds carried from no later date.
    var isSensible: Bool {
        let categories = categories ?? []
        return Self.scopes.contains(scope) && (1...Self.limit).contains(items.count)
            && items.allSatisfy { !$0.name.isEmpty && $0.bytes > 0 } && date.timeIntervalSince1970.isFinite
            && categories.allSatisfy { $0.bytes > 0 && ($0.since.map { $0 <= date } ?? true) }
            && Set(categories.map(\.kind)).count == categories.count
    }

    /// A finished Home or Startup Disk scan's record; `home` is Home's path parts
    /// below the scan's root, [] for a Home scan. A protected place it didn't
    /// measure (skipped, unreadable, or inside something unreadable) keeps its
    /// last measured size from `previous`, counted in the top-level item and the
    /// category that hold it. A place no longer in Home is dropped. Runs on a scan
    /// worker; nil when the scan was rescanned since it finished, so its tree no
    /// longer matches `largest`.
    static func make(_ scan: DiskScan, largest: [DiskNodeSummary], scope: String, home: [String], date: Date,
                     previous: DiskBreakdown?, automatic: Bool? = nil) -> DiskBreakdown? {
        let home = home.filter { !$0.isEmpty && $0 != "." }
        var last: [String: Protected] = [:]
        for place in previous?.protected ?? [] { last[place.path] = place }
        var sizes: [String: UInt64] = [:]
        for item in largest { sizes[item.name, default: 0] += item.allocated }
        var since: [String: Date] = [:]
        var kept: [Protected] = []
        var carried: [DiskCategorizer.Carry] = []
        var unmeasured = false
        // Without Home on the scanned disk, a place can't be told gone: the saved sizes stay.
        var homeFound = true
        if !home.isEmpty, case .gone = lookUp(home.joined(separator: "/"), in: scan, top: largest) {
            homeFound = false
            kept = previous?.protected ?? []
        }
        for path in homeFound ? ProtectedPlaces.paths : [] {
            let top: String, unread: UInt64
            switch lookUp((home + [path]).joined(separator: "/"), in: scan, top: largest) {
            case .gone: continue
            case .measured(let bytes):
                kept.append(Protected(path: path, bytes: bytes, date: date))
                continue
            case .unread(let name, let own): (top, unread) = (name, own)
            }
            guard let old = last[path] else { unmeasured = true; continue }
            // The old size replaces what the scan counted for the place itself.
            sizes[top] = (sizes[top] ?? 0) - min(sizes[top] ?? 0, unread) + old.bytes
            // Never dated after this scan, even when the clock was set back since.
            let measured = min(old.date, date)
            since[top] = min(since[top] ?? measured, measured)
            carried.append(.init(path: path, delta: Int64(clamping: old.bytes) - Int64(clamping: unread), since: measured))
            kept.append(old)
        }
        let categories = DiskCategorizer.categories(of: scan, top: largest, root: scope == "Home" ? .home : .startupDisk(home: home),
                                                    carried: carried)
        guard scan.unchangedSinceRead() else { return nil }
        let items = sizes.filter { $0.value > 0 }.map { Item(name: $0.key, bytes: $0.value, since: since[$0.key]) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
        return DiskBreakdown(scope: scope, date: date, items: Array(items.prefix(limit)), automatic: automatic, protected: kept,
                             categories: categories, unmeasured: unmeasured ? true : nil)
    }

    private enum Lookup {
        /// Not there: its folder was read and has no such item.
        case gone
        case measured(UInt64)
        /// There, or maybe there, but not read; `top` is the scan's name for the
        /// top-level item that holds it, `own` what the scan counted for the place itself.
        case unread(top: String, own: UInt64)
    }
    /// The protected place at `path` (relative to the scan's root) in a finished scan.
    /// On a disk that ignores case, names match whatever their case.
    private static func lookUp(_ path: String, in scan: DiskScan, top: [DiskNodeSummary]) -> Lookup {
        let fold = scan.scope.ignoresCase
        let names = path.split(separator: "/").map { fold ? $0.lowercased() : String($0) }
        var level = top
        var topName: String?
        for (depth, name) in names.enumerated() {
            // Only a folder that was read is looked into, so a missing name is gone.
            guard let item = level.first(where: { (fold ? $0.name.lowercased() : $0.name) == name }) else { return .gone }
            if depth == 0 { topName = item.name }
            let holder = topName ?? item.name
            guard item.kind == .directory else {
                // An item whose details couldn't be read may still be the folder.
                return item.state == .unreadable ? .unread(top: holder, own: item.allocated) : .gone
            }
            let read = item.state == .complete || item.state == .incomplete
            if depth == names.count - 1 {
                return read ? .measured(item.allocated) : .unread(top: holder, own: item.allocated)
            }
            guard read else { return .unread(top: holder, own: 0) }
            level = scan.children(of: item.id)
        }
        return .gone
    }

    /// "just now", "5 minutes ago", "1 hour ago", "3 days ago".
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        func count(_ value: Double, _ unit: String) -> String {
            let whole = Int(value)
            return "\(whole) \(unit)\(whole == 1 ? "" : "s") ago"
        }
        guard seconds.isFinite, seconds >= 60 else { return "just now" }
        if seconds < 3_600 { return count(seconds / 60, "minute") }
        if seconds < 86_400 { return count(seconds / 3_600, "hour") }
        return count(min(seconds / 86_400, 9_999), "day")
    }
    /// " · Library and Documents as of Oct 20": items whose size is partly from an earlier scan
    /// (1.1.1 T1), named in order, with the oldest date. Empty without such items. Shared by the
    /// Overview's Disk card and the disk popover.
    static func asOf(_ names: [String], since date: Date?, timeZone: TimeZone = .current) -> String {
        guard let date, let last = names.last else { return "" }
        let list = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d"
        return " · \(list) as of \(formatter.string(from: date))"
    }
    /// "today at 5:43 AM", "yesterday at 5:43 AM", "Oct 18 at 5:43 AM".
    static func when(_ date: Date, now: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "h:mm a"
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at \(time)"
        }
        formatter.dateFormat = "MMM d"
        return "\(formatter.string(from: date)) at \(time)"
    }
}

/// Where the last breakdown is kept between launches.
protocol DiskBreakdownPersistence {
    /// nil when nothing was saved yet.
    func load() throws -> Data?
    func save(_ data: Data) throws
}

/// ~/Library/Application Support/Haris/disk-breakdown.json, on this Mac only.
struct DiskBreakdownFile: DiskBreakdownPersistence {
    let url: URL
    static var live: DiskBreakdownFile {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return DiskBreakdownFile(url: base.appendingPathComponent("Haris", isDirectory: true).appendingPathComponent("disk-breakdown.json"))
    }
    /// The Keep it up to date switch, beside the breakdown: Restore Defaults never reaches it.
    static var liveSettings: DiskBreakdownFile {
        DiskBreakdownFile(url: live.url.deletingLastPathComponent().appendingPathComponent("disk-breakdown-settings.json"))
    }
    func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
    func save(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }
}

/// The app's one record of the last breakdown: the Disk page writes it, the Overview reads it.
/// Confined to the main thread.
final class DiskBreakdownStore {
    private let persistence: DiskBreakdownPersistence
    private let settings: DiskBreakdownPersistence?
    private var loaded = false
    private var saved: DiskBreakdown?
    private var switchLoaded = false
    private var keep = true
    private var observers: [UInt64: () -> Void] = [:]
    private var nextObserver: UInt64 = 0
    private weak var pageScan: DiskScan?
    /// Where a failed save is noted (the app's log); the record still shows until Haris quits.
    var log: (String) -> Void = { NSLog("Haris: %@", $0) }

    /// `settings` keeps the Keep it up to date switch; nil keeps it until Haris quits.
    init(persistence: DiskBreakdownPersistence, settings: DiskBreakdownPersistence? = nil) {
        self.persistence = persistence
        self.settings = settings
    }

    private struct Switch: Codable { let keepUpToDate: Bool }
    /// Keep it up to date (Settings): on until the owner turns it off. Anything unreadable counts as on.
    var keepUpToDate: Bool {
        if !switchLoaded {
            switchLoaded = true
            let data = try? settings?.load()
            keep = data.flatMap { try? JSONDecoder().decode(Switch.self, from: $0) }?.keepUpToDate ?? true
        }
        return keep
    }
    /// Saves the switch; false when it couldn't be saved, and the switch stays as it was.
    @discardableResult func setKeepUpToDate(_ on: Bool) -> Bool {
        guard on != keepUpToDate else { return true }
        if let settings {
            do { try settings.save(JSONEncoder().encode(Switch(keepUpToDate: on))) } catch {
                log("Couldn't keep Keep it up to date: \(error.localizedDescription)")
                return false
            }
        }
        keep = on
        changed()
        return true
    }

    /// Called after a record or a change of the switch.
    @discardableResult func observe(_ handler: @escaping () -> Void) -> UInt64 {
        nextObserver &+= 1
        observers[nextObserver] = handler
        return nextObserver
    }
    func removeObserver(_ token: UInt64) { observers.removeValue(forKey: token) }
    /// Read-only test seam: how many observers are registered (a closed popover leaves none behind).
    var observerCount: Int { observers.count }
    private func changed() { for handler in Array(observers.values) { handler() } }

    /// The Disk page started a scan: a refresh never runs beside it.
    func pageStarted(_ scan: DiskScan) {
        pageScan = scan
        onPageScan?()
    }
    /// Whether the Disk page's latest scan is still reading.
    var pageScanning: Bool { pageScan?.progress.state == .scanning }
    /// Told when the Disk page starts a scan (the automatic refresh).
    var onPageScan: (() -> Void)?

    /// The last sensible record; read from disk on first use. Anything unreadable counts as none.
    var current: DiskBreakdown? {
        if !loaded {
            loaded = true
            let data = try? persistence.load()
            saved = data.flatMap { try? JSONDecoder().decode(DiskBreakdown.self, from: $0) }.flatMap { $0.isSensible ? $0 : nil }
        }
        return saved
    }
    /// Keeps a finished scan's breakdown in place of the last one; anything not sensible is ignored.
    func record(_ breakdown: DiskBreakdown) {
        guard breakdown.isSensible else { return }
        loaded = true
        saved = breakdown
        do { try persistence.save(JSONEncoder().encode(breakdown)) } catch { log("Couldn't keep the disk breakdown: \(error.localizedDescription)") }
        changed()
    }
}

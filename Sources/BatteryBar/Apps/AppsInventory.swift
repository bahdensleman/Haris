import Foundation
import DiskScanCore

/// A size as far as it could be read.
enum AppsSize: Equatable {
    case bytes(UInt64)
    /// Part of it couldn't be read; this much at least.
    case atLeast(UInt64)
    case noAccess

    var known: UInt64 {
        switch self {
        case .bytes(let value), .atLeast(let value): return value
        case .noAccess: return 0
        }
    }
    /// A sum stays "at least" (or "no access") when any part couldn't be read.
    static func sum(_ parts: [AppsSize]) -> AppsSize {
        let known = parts.reduce(UInt64(0)) { $0 + $1.known }
        if parts.allSatisfy({ if case .bytes = $0 { return true } else { return false } }) { return .bytes(known) }
        return known > 0 || parts.contains(where: { if case .atLeast = $0 { return true } else { return false } }) ? .atLeast(known) : .noAccess
    }
}

/// One file or folder in the home Library that belongs to an app.
struct AppsFile: Equatable {
    let path: String
    let size: AppsSize
    /// The item as measured, so a move can tell when it changed; nil when it couldn't be read.
    var identity: FileIdentity? = nil
}

/// One app bundle and the files it keeps.
struct AppsApp: Equatable {
    let path: String
    let name: String
    let version: String
    let bundleID: String?
    let size: AppsSize
    let files: [AppsFile]
    let lastUsed: Date?
    var identity: FileIdentity? = nil
    /// What its executable is built for (B5, Issue #453).
    var architecture = AppArchitecture.unknown

    var filesSize: AppsSize { AppsSize.sum(files.map(\.size)) }
    var total: AppsSize { AppsSize.sum([size] + files.map(\.size)) }
}

/// Files whose app is no longer on this Mac, by the identifier they are named after.
struct AppsLeftover: Equatable {
    let id: String
    let files: [AppsFile]
    var size: AppsSize { AppsSize.sum(files.map(\.size)) }
}

struct AppsResult: Equatable {
    var apps: [AppsApp] = []
    var leftovers: [AppsLeftover] = []
    /// Places macOS didn't let BatteryBar read, as full paths.
    var deniedLibraryFolders: [String] = []
    var deniedAppFolders: [String] = []
}

/// Set from the main thread to stop a measurement between and during scans.
final class AppsStop {
    private let lock = NSLock()
    private var stopped = false
    private var scan: DiskScan?
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() {
        lock.lock(); stopped = true; let current = scan; lock.unlock()
        current?.stop()
    }
    fileprivate func running(_ scan: DiskScan?) {
        lock.lock(); self.scan = scan; let stopNow = stopped; lock.unlock()
        if stopNow { scan?.stop() }
    }
}

/// Finds the apps and the files they keep in the home Library, reading only
/// names, sizes and dates (and each app's own Info.plist). Runs off the main thread.
enum AppsInventory {
    /// Library folders that hold files named after an app; the flag says whether
    /// a plain app name (not only its identifier) also counts there.
    static let libraryFolders: [(name: String, byName: Bool)] = [
        ("Application Support", true), ("Caches", true), ("Logs", true), ("Containers", false),
        ("Group Containers", false), ("Saved Application State", false), ("HTTPStorages", false),
        ("WebKit", false), ("Application Scripts", false), ("Preferences", false)]
    /// Days within which a change to an entry (or a file directly inside it) means
    /// its tool is still in use, so its data is never a leftover.
    static let inUseDays = 14
    /// Folders whose launchd jobs, by file name, mean their tool is still installed;
    /// the first is under the home folder.
    static let launchdFolders = ["Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"]

    static func measure(_ environment: AppsEnvironment, stop: AppsStop, progress: (Int, Int) -> Void) -> AppsResult {
        var result = AppsResult()
        if stop.isStopped { return result }
        let listing = environment.listing
        let scanner = DiskScanner(listing: listing, workers: environment.workers, clock: environment.clock)

        /// The size, and the item as measured.
        func measured(_ path: String) -> (size: AppsSize, identity: FileIdentity?) {
            guard let entry = try? listing.entry(at: path) else { return (.noAccess, nil) }
            return (size(of: path, entry), entry.identity)
        }
        func size(of path: String, _ entry: DiskEntry) -> AppsSize {
            switch entry.kind {
            case .file: return .bytes(entry.allocated)
            case .directory:
                guard !stop.isStopped, let scope = try? DiskScope.folder(path, listing: listing) else { return .noAccess }
                let scan = scanner.start(scope)
                stop.running(scan)
                while !scan.wait(timeout: 1) {}
                stop.running(nil)
                guard let root = scan.summary(scan.root) else { return .noAccess }
                switch root.state {
                case .complete: return .bytes(root.allocated)
                case .incomplete: return root.allocated > 0 ? .atLeast(root.allocated) : .noAccess
                default: return .noAccess
                }
            default: return .bytes(0)
            }
        }

        let bundles = AppsInventory.bundles(in: environment.appFolders(), listing: listing, denied: &result.deniedAppFolders, stop: stop)
        if stop.isStopped { return result }

        // The Library entries, read once and shared out.
        let library = environment.homePath() + "/Library"
        var entries: [(folder: String, byName: Bool, name: String, path: String, item: DiskEntry)] = []
        for folder in libraryFolders {
            if stop.isStopped { return result }
            let path = library + "/" + folder.name
            guard let children = AppsInventory.children(path, listing: listing, denied: &result.deniedLibraryFolders) else { continue }
            entries += children.filter { $0.kind != .symlink }.map { (folder.name, folder.byName, $0.name, path + "/" + $0.name, $0) }
        }

        var infos: [AppBundleInfo?] = []
        for path in bundles {
            if stop.isStopped { return result }
            infos.append(environment.bundleInfo(path))
        }
        let names = bundles.enumerated().map { infos[$0.offset]?.name ?? String(($0.element as NSString).lastPathComponent.dropLast(4)) }
        let installed = infos.compactMap { $0?.bundleID?.lowercased() }
        // Each entry goes to the app it is most precisely named after, whatever the order.
        var owner: [String: Int] = [:]
        for entry in entries {
            var best: (app: Int, score: Int)?
            for app in bundles.indices {
                guard let score = match(entry.name, id: infos[app]?.bundleID, appName: entry.byName ? names[app] : nil),
                      score > (best?.score ?? -1) else { continue }
                best = (app, score)
            }
            if let best { owner[entry.path] = best.app }
        }
        for (index, path) in bundles.enumerated() {
            if stop.isStopped { return result }
            progress(index, bundles.count)
            let info = infos[index]
            let files = entries.filter { owner[$0.path] == index }.map { entry -> AppsFile in
                let file = measured(entry.path)
                return AppsFile(path: entry.path, size: file.size, identity: file.identity)
            }
            let bundle = measured(path)
            result.apps.append(AppsApp(path: path, name: names[index], version: info?.version ?? "", bundleID: info?.bundleID,
                                       size: bundle.size, files: files, lastUsed: environment.lastUsed(path), identity: bundle.identity,
                                       architecture: environment.architecture(path)))
        }

        // Leftovers: named after an app that is neither here nor anywhere macOS knows,
        // and not after a tool still in use (a launchd job, or a recent change).
        if stop.isStopped { return result }
        let jobs = launchdJobs(home: environment.homePath(), listing: listing)
        let since = environment.now().timeIntervalSince1970 - Double(inUseDays) * 86_400
        var candidates: [String: [String]] = [:]
        var inUse: Set<String> = []
        for entry in entries where owner[entry.path] == nil && entry.folder != "Group Containers" {
            if stop.isStopped { return result }
            guard let id = identifier(entry.name), !id.hasPrefix("com.apple."),
                  !installed.contains(where: { id == $0 || id.hasPrefix($0 + ".") }),
                  !known(id, environment.isRegistered), !jobs.contains(where: { sameTool(id, $0) }),
                  !inUse.contains(id) else { continue }
            if changed(entry.path, entry.item, since: since, listing: listing) { inUse.insert(id); continue }
            candidates[id, default: []].append(entry.path)
        }
        // A tool in use keeps its helpers off the list too ("com.foo.tool.helper").
        for id in candidates.keys.sorted() where !inUse.contains(where: { sameTool(id, $0) }) {
            var files: [AppsFile] = []
            for path in candidates[id] ?? [] {
                if stop.isStopped { return result }
                let file = measured(path)
                files.append(AppsFile(path: path, size: file.size, identity: file.identity))
            }
            result.leftovers.append(AppsLeftover(id: id, files: files))
        }
        progress(bundles.count, bundles.count)
        return result
    }

    /// The app bundles in each folder, and in plain folders one level down; links aren't followed.
    static func bundles(in folders: [String], listing: DiskListing, denied: inout [String], stop: AppsStop? = nil) -> [String] {
        var bundles: [String] = []
        for folder in folders {
            if stop?.isStopped == true { return bundles }
            guard let children = children(folder, listing: listing, denied: &denied) else { continue }
            for child in children.sorted(by: { $0.name < $1.name }) where child.kind == .directory {
                if stop?.isStopped == true { return bundles }
                let path = folder + "/" + child.name
                if child.name.hasSuffix(".app") { bundles.append(path); continue }
                guard let inner = self.children(path, listing: listing, denied: &denied) else { continue }
                bundles += inner.filter { $0.kind == .directory && $0.name.hasSuffix(".app") }
                    .sorted { $0.name < $1.name }.map { path + "/" + $0.name }
            }
        }
        return bundles
    }

    /// How precisely the entry is named after the app, nil when it isn't: its exact
    /// identifier, the identifier with a suffix such as ".plist" or ".helper" (a
    /// longer identifier is more precise), its team-prefixed group, or, where
    /// allowed, its name.
    static func match(_ entry: String, id: String?, appName: String?) -> Int? {
        let name = entry.lowercased()
        if let id = id?.lowercased(), !id.isEmpty {
            if name == id { return 3_000_000 }
            if name.hasPrefix(id + ".") { return 2_000_000 + id.count }
            if name.hasSuffix("." + id) { return 1_000_000 + id.count }
        }
        if let appName, name == appName.lowercased() { return 0 }
        return nil
    }

    /// macOS knows an app with this identifier, or one it is a helper of
    /// ("us.zoom.xos.shipit" belongs to "us.zoom.xos").
    static func known(_ id: String, _ isRegistered: (String) -> Bool) -> Bool {
        var parts = id.split(separator: ".")
        while parts.count >= 3 {
            if isRegistered(parts.joined(separator: ".")) { return true }
            parts.removeLast()
        }
        return false
    }

    /// The launchd jobs' names, lowercased and without ".plist"; an unreadable folder adds none.
    static func launchdJobs(home: String, listing: DiskListing) -> [String] {
        var ignored: [String] = []
        return launchdFolders.flatMap { folder -> [String] in
            let path = folder.hasPrefix("/") ? folder : home + "/" + folder
            return (children(path, listing: listing, denied: &ignored) ?? []).compactMap { child in
                let name = child.name.lowercased()
                return name.hasSuffix(".plist") ? String(name.dropLast(6)) : nil
            }
        }
    }

    /// Both names are the same tool: equal, or one is the other plus a dotted suffix (any case).
    static func sameTool(_ id: String, _ job: String) -> Bool {
        let id = id.lowercased(), job = job.lowercased()
        return id == job || id.hasPrefix(job + ".") || job.hasPrefix(id + ".")
    }

    /// The entry, or for a folder a file directly inside it, changed at or after `since`
    /// (seconds since 1970). An unknown date or an unreadable folder is not a change.
    static func changed(_ path: String, _ entry: DiskEntry, since: Double, listing: DiskListing) -> Bool {
        if let modified = entry.modified, modified >= since { return true }
        guard entry.kind == .directory else { return false }
        var ignored: [String] = []
        return (children(path, listing: listing, denied: &ignored) ?? []).contains { ($0.modified ?? -.infinity) >= since }
    }

    /// A folder's children by path; a denied folder is recorded, a missing one is skipped.
    static func children(_ path: String, listing: DiskListing, denied: inout [String]) -> [DiskEntry]? {
        do {
            let entry = try listing.entry(at: path)
            guard entry.kind == .directory else { return nil }
            return try listing.children(of: path, expecting: entry.identity)
        } catch DiskListingFailure.missing {
            return nil
        } catch {
            denied.append(path); return nil
        }
    }

    /// The reverse-DNS identifier an entry is named after, without a known suffix;
    /// nil for plain names such as "loginwindow.plist" or "Spotify".
    static func identifier(_ entry: String) -> String? {
        var name = entry.lowercased()
        for suffix in [".plist", ".savedstate", ".binarycookies"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard parts.count >= 3, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              parts[0].first?.isLetter == true else { return nil }
        return name
    }
}

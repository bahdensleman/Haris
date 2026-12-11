import AppKit
import BatteryBarCore

/// A running app as Launch Services describes it; nothing is read from the bundle.
struct RunningAppInfo: Equatable {
    let bundlePath: String
    let name: String
    let icon: NSImage?
}

/// Everything the resolver asks of macOS, so tests can hand it a fake (B7, Issue #466).
struct ProcessIdentityEnvironment {
    var runningApps: () -> [RunningAppInfo]
    var pathForPID: (Int32) -> String?
    /// Calls back on the main thread when an app launches or quits; returns what stops it.
    var observeRunningApps: (@escaping () -> Void) -> () -> Void
    /// Monotonic seconds.
    var now: () -> Double
    var home: String?
    /// What an app bundle that is not running says about itself; asked only for folders `iconReadable` allows.
    var bundleInfo: (String) -> ClosedBundle? = { _ in nil }

    /// A bundle whose folders, Contents included, are plain folders reached without a symbolic link, and
    /// whose Info.plist is a small plain file, so the read stays in the folder `iconReadable` allowed and
    /// never waits; nil otherwise, as NSWorkspace would draw a blank page. `attributesOfItem` does not
    /// follow links. The icon is read only when the bundle declares one; a background tool such as
    /// Claude Code's declares none (B7, Issue #486).
    static func liveBundleInfo(_ path: String) -> ClosedBundle? {
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        var walked = ""
        for part in parts + ["Contents"] {
            walked += "/" + part
            guard (try? FileManager.default.attributesOfItem(atPath: walked))?[.type] as? FileAttributeType == .typeDirectory
            else { return nil }
        }
        guard let info = infoDictionary(at: walked + "/Info.plist") else { return nil }
        let name = ["CFBundleDisplayName", "CFBundleName"].lazy.compactMap { info[$0] as? String }
            .map { String(Fmt.sanitized($0).trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength)) }
            .first { !$0.isEmpty }
        let declaresIcon = ["CFBundleIconFile", "CFBundleIconName"].contains { (info[$0] as? String).map { !$0.isEmpty } ?? false }
        return ClosedBundle(name: name, icon: declaresIcon ? NSWorkspace.shared.icon(forFile: path) : nil)
    }

    static let maxNameLength = 128
    static let maxInfoBytes = 1 << 20

    /// Opened without following a link or waiting on a pipe, then checked on the open file itself.
    private static func infoDictionary(at path: String) -> [String: Any]? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= maxInfoBytes,
              let data = try? file.read(upToCount: maxInfoBytes + 1), data.count <= maxInfoBytes else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    static func live() -> ProcessIdentityEnvironment {
        ProcessIdentityEnvironment(
            runningApps: {
                // Only app bundles: a group key is never an XPC service or a bare executable.
                NSWorkspace.shared.runningApplications.compactMap { app in
                    guard let path = app.bundleURL?.path, path.hasSuffix(".app") else { return nil }
                    return RunningAppInfo(bundlePath: path, name: app.localizedName ?? "", icon: app.icon)
                }
            },
            pathForPID: { pid in
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
                return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
            },
            observeRunningApps: { changed in
                let center = NSWorkspace.shared.notificationCenter
                let tokens = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map {
                    center.addObserver(forName: $0, object: nil, queue: .main) { _ in changed() }
                }
                return { tokens.forEach(center.removeObserver) }
            },
            now: { ProcessInfo.processInfo.systemUptime },
            home: NSHomeDirectory(),
            bundleInfo: liveBundleInfo)
    }
}

/// An app bundle that is not running, as its Info.plist describes it.
struct ClosedBundle {
    /// CFBundleDisplayName, else CFBundleName.
    let name: String?
    /// Nil when the bundle declares no icon.
    let icon: NSImage?
}

/// What a row draws for a group key.
struct ProcessIdentity: Equatable {
    let key: String
    let name: String
    /// "System", "Tool" or nil.
    let mark: String?
    let icon: NSImage?
    let kind: ProcessKind
    /// True when the name and icon came from a running app.
    let isRunningApp: Bool
}

/// What every process list asks of the app's one resolver (B7); tests pass `.raw` or a fake.
struct ProcessNaming {
    /// For a record of the main list.
    var record: (ProcessRecord) -> ProcessIdentity
    /// For a row that knows only its pid and kernel name (GPU, network).
    var pid: (Int32, String) -> ProcessIdentity
    /// The pids a pid-only list ("gpu", "network") shows now, so the resolver forgets paths no list shows.
    var showing: (String, Set<Int32>) -> Void

    static let raw = ProcessNaming(record: PopoverParts.rawIdentity, pid: PopoverParts.rawIdentity(pid:name:), showing: { _, _ in })

    static func live(_ resolver: ProcessIdentityResolver) -> ProcessNaming {
        ProcessNaming(record: { resolver.identity(for: $0) }, pid: { resolver.identity(pid: $0, name: $1) },
                      showing: { resolver.showing($1, in: $0) })
    }
}

/// Names, marks and icons for every process list, from one cached place. Main thread only.
final class ProcessIdentityResolver {
    static let maxAge: Double = 60
    /// A safety net for callers that never prune: past this, the pid paths start over.
    static let maxPIDPaths = 4096

    /// How many times the running apps were read.
    private(set) var snapshotCount = 0

    private struct PIDName: Hashable { let pid: Int32, name: String }

    private let environment: ProcessIdentityEnvironment
    private var stopObserving: (() -> Void)?
    /// Running apps by exact and by matching path; nil until a row needs it, and again after a launch or quit.
    private var snapshot: [String: RunningAppInfo]?
    private var snapshotTime: Double = 0
    /// By key, kind and hint (a stored key may come back with another hint or kind); cleared with
    /// the snapshot, so it never outgrows the rows seen in one snapshot's life.
    private var identities: [Row: ProcessIdentity] = [:]
    private struct Row: Hashable { let key: String, kind: ProcessKind, hint: String }
    private var paths: [PIDName: String?] = [:]
    /// The pids each pid-only list shows now.
    private var shown: [String: Set<Int32>] = [:]
    private let symbols: [ProcessKind: NSImage]

    init(environment: ProcessIdentityEnvironment) {
        self.environment = environment
        symbols = Self.symbolNames.compactMapValues { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        stopObserving = environment.observeRunningApps { [weak self] in self?.snapshot = nil }
    }

    deinit { stopObserving?() }

    /// For a record of the main list, which carries its group key, kind and hint.
    func identity(for record: ProcessRecord) -> ProcessIdentity {
        guard let kind = record.kind else {
            return identity(forKey: record.groupKey ?? "process:" + record.rawExecutableName, hint: record.rawExecutableName)
        }
        return resolve(key: record.groupKey ?? "process:" + record.rawExecutableName, kind: kind, hint: record.rawExecutableName)
    }

    /// For a row that knows only its pid and name (GPU, network): the path is looked up once per (pid, name).
    func identity(pid: Int32, name: String) -> ProcessIdentity {
        assert(Thread.isMainThread)
        let id = PIDName(pid: pid, name: name)
        let path: String?
        if let known = paths[id] { path = known } else {
            if paths.count >= Self.maxPIDPaths { paths = [:] }
            path = environment.pathForPID(pid)
            paths[id] = .some(path)
        }
        let group = ProcessGrouping.group(path: path, name: name, home: environment.home)
        return resolve(key: group.key, kind: group.kind, hint: group.hint)
    }

    /// For a stored key with no live process: a bundle path, "system:<id>" or "process:<path or name>".
    func identity(forKey key: String, hint: String?) -> ProcessIdentity {
        if key.hasPrefix("/") { return resolve(key: key, kind: .app, hint: hint ?? ProcessGrouping.bundleName(key)) }
        if key.hasPrefix("system:") {
            let id = String(key.dropFirst("system:".count))
            // An id a later version dropped keeps its saved hint, or at least its own text.
            guard let entry = KnownProcesses.entries.first(where: { $0.id == id }) else {
                return resolve(key: key, kind: .system, hint: hint ?? id)
            }
            return resolve(key: key, kind: entry.kind, hint: entry.displayName)
        }
        if key.hasPrefix("process:") {
            let rest = String(key.dropFirst("process:".count))
            let name = (rest as NSString).lastPathComponent
            let kind = rest.hasPrefix("/") ? ProcessGrouping.group(path: rest, name: name, home: environment.home).kind : .other
            return resolve(key: key, kind: kind, hint: hint ?? name)
        }
        return resolve(key: key, kind: .other, hint: hint ?? "Unknown")
    }

    /// Forgets the paths of pids that are gone, so a reused pid is looked up again.
    func keepPIDs(_ live: Set<Int32>) {
        assert(Thread.isMainThread)
        paths = paths.filter { live.contains($0.key.pid) }
    }

    /// The pids `list` shows now; paths are kept for the pids any list shows, since the GPU and
    /// network popovers share one resolver.
    func showing(_ pids: Set<Int32>, in list: String) {
        shown[list] = pids
        keepPIDs(shown.values.reduce(into: Set<Int32>()) { $0.formUnion($1) })
    }

    /// What bundles that are not running say about themselves (icon and name), read once per bundle (B7, Issues #483 and #486).
    /// Not cleared with the snapshot, so a closed app is read once per run.
    private var bundleInfos: [String: ClosedBundle?] = [:]
    static let maxClosedBundles = 256

    /// Only folders that never raise a privacy prompt: never Desktop, Documents, Downloads,
    /// iCloud, another app's container or a removable or network volume.
    static func iconReadable(_ path: String, home: String?) -> Bool {
        guard !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return false }
        let path = matchingPath(path)
        // Folded once; a second Data-volume prefix could still lead into the home folder.
        guard !path.hasPrefix("/System/Volumes/Data/") else { return false }
        if ["/Applications/", "/System/", "/Library/"].contains(where: path.hasPrefix) { return true }
        guard let home, home.hasPrefix("/"), home.count > 1 else { return false }
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        return ["/Applications/", "/Library/Application Support/", "/Library/Developer/"].contains { path.hasPrefix(base + $0) }
    }

    /// Keyed by the folded spelling, so one bundle is read once whichever path names it.
    private func bundleInfo(_ path: String) -> ClosedBundle? {
        let key = Self.matchingPath(path)
        if let known = bundleInfos[key] { return known }
        guard Self.iconReadable(path, home: environment.home) else { return nil }
        if bundleInfos.count >= Self.maxClosedBundles { bundleInfos = [:] }
        let info = environment.bundleInfo(path)
        bundleInfos[key] = .some(info)
        return info
    }

    /// The generic icon for a kind; an app that is not running gets the `.app` one.
    func genericIcon(for kind: ProcessKind) -> NSImage? { symbols[kind] }

    static let symbolNames: [ProcessKind: String] = [
        .system: "gearshape", .webContent: "globe", .tool: "terminal", .app: "app.dashed", .other: "questionmark.app.dashed",
    ]

    private func resolve(key: String, kind: ProcessKind, hint: String) -> ProcessIdentity {
        assert(Thread.isMainThread)
        let apps = runningApps()
        let id = Row(key: key, kind: kind, hint: hint)
        if let known = identities[id] { return known }
        let identity: ProcessIdentity
        switch kind {
        case .app:
            let app = apps[key] ?? apps[Self.matchingPath(key)]
            // A closed bundle names itself; a running app Launch Services gives no icon falls back to its bundle's.
            let closed = app?.icon == nil ? bundleInfo(key) : nil
            let name = app.flatMap { Self.shown($0.name) } ?? closed?.name.flatMap(Self.shown) ?? Self.shown(hint)
                ?? Self.shown(ProcessGrouping.bundleName(key)) ?? "Unknown"
            // A bundle without an icon of its own gets the Terminal symbol, not macOS's blank app icon.
            let icon = app?.icon ?? closed.flatMap { $0.icon ?? symbols[.tool] } ?? symbols[.app]
            identity = ProcessIdentity(key: key, name: name, mark: nil, icon: icon, kind: kind,
                                       isRunningApp: app != nil)
        case .system, .webContent, .tool, .other:
            let mark = kind == .system ? "System" : kind == .tool ? "Tool" : nil
            identity = ProcessIdentity(key: key, name: Self.shown(hint) ?? "Unknown", mark: mark, icon: symbols[kind], kind: kind,
                                       isRunningApp: false)
        }
        identities[id] = identity
        return identity
    }

    /// The snapshot, read again only after a launch or quit, or when it is older than `maxAge`.
    private func runningApps() -> [String: RunningAppInfo] {
        let now = environment.now()
        if let snapshot, now - snapshotTime < Self.maxAge { return snapshot }
        // Exact paths first, so a third-party "/Applications/Calendar.app" keeps its own icon
        // beside Apple's "/System/Applications/Calendar.app"; the folded spelling only fills gaps.
        let running = environment.runningApps()
        var apps: [String: RunningAppInfo] = [:]
        for app in running where apps[app.bundlePath] == nil { apps[app.bundlePath] = app }
        for app in running where apps[Self.matchingPath(app.bundlePath)] == nil { apps[Self.matchingPath(app.bundlePath)] = app }
        snapshot = apps
        snapshotTime = now
        snapshotCount += 1
        identities = [:]
        return apps
    }

    /// One spelling for the places macOS reports the same bundle: Safari runs from its Cryptex
    /// ("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app") but may be named
    /// "/Applications/Safari.app", and the Data volume's firmlinks give a second spelling of the rest.
    static func matchingPath(_ path: String) -> String {
        var path = path
        for prefix in ["/System/Volumes/Preboot/Cryptexes/App", "/System/Cryptexes/App", "/System/Volumes/Data"]
        where path.hasPrefix(prefix + "/") {
            path.removeFirst(prefix.count)
            break
        }
        if path.hasPrefix("/System/Applications/") { path.removeFirst("/System".count) }
        return path
    }

    private static func shown(_ text: String) -> String? {
        let clean = Fmt.sanitized(text).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }
}

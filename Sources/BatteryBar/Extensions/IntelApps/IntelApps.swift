import AppKit
import Darwin
import DiskScanCore

/// What an app's own executable is built for (B5, Issue #453).
enum AppArchitecture: Equatable {
    case appleSilicon, intelOnly, unknown

    /// From the CPU types in an executable, as `Bundle.executableArchitectures`
    /// gives them: any arm64 code runs natively; 64-bit Intel code without it
    /// needs Rosetta. Anything else (nothing readable, 32-bit only) is unknown.
    static func of(_ types: [Int]) -> AppArchitecture {
        if types.contains(NSBundleExecutableArchitectureARM64) { return .appleSilicon }
        if types.contains(NSBundleExecutableArchitectureX86_64) { return .intelOnly }
        return .unknown
    }
    /// The bundle's own executable, read only; unknown when it can't be read.
    static func read(_ path: String) -> AppArchitecture {
        of(Bundle(path: path)?.executableArchitectures?.map(\.intValue) ?? [])
    }
}

/// An app running with Rosetta now, as macOS describes it: nothing is read from its bundle.
struct IntelAppsRunning: Equatable {
    let path: String
    let name: String
    var icon: NSImage? = nil
}

/// Everything the Intel Apps page reads, injected so tests never touch real apps.
/// It only reads; its one action shows an app in Finder.
struct IntelAppsEnvironment {
    var listing: DiskListing
    /// Folders whose apps are checked, one level deep (an app inside a plain folder counts).
    var appFolders: () -> [String]
    var architecture: (String) -> AppArchitecture
    var bundleInfo: (String) -> AppBundleInfo?
    var lastUsed: (String) -> Date?
    /// The apps running with Rosetta now. Main thread.
    var translated: () -> [IntelAppsRunning]
    var rosettaInstalled: () -> Bool
    var appleSilicon: () -> Bool
    var now: () -> Date
    var reveal: (String) -> Void
    var icon: (String) -> NSImage? = { _ in nil }
    /// Calls back on the main thread when an app opens or quits; the result stops it.
    var watchApps: (@escaping () -> Void) -> () -> Void = { _ in {} }
    var inBackground: (@escaping () -> Void) -> Void = { $0() }
    var onMain: (@escaping () -> Void) -> Void = { $0() }

    static func live() -> IntelAppsEnvironment {
        let apps = AppsEnvironment.live()
        return IntelAppsEnvironment(
            listing: apps.listing, appFolders: apps.appFolders, architecture: AppArchitecture.read,
            bundleInfo: apps.bundleInfo, lastUsed: apps.lastUsed,
            translated: {
                NSWorkspace.shared.runningApplications
                    .filter { $0.executableArchitecture == NSBundleExecutableArchitectureX86_64 }
                    .compactMap { app in
                        app.bundleURL.map { url in
                            IntelAppsRunning(path: url.path, name: app.localizedName ?? url.deletingPathExtension().lastPathComponent,
                                             icon: app.icon)
                        }
                    }
            },
            rosettaInstalled: { FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime") },
            appleSilicon: {
                var value: Int32 = 0
                var size = MemoryLayout<Int32>.size
                return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
            },
            now: { Date() }, reveal: apps.reveal, icon: apps.icon,
            watchApps: { callback in
                let center = NSWorkspace.shared.notificationCenter
                let tokens = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map {
                    center.addObserver(forName: $0, object: nil, queue: .main) { _ in callback() }
                }
                return { tokens.forEach(center.removeObserver) }
            },
            inBackground: { work in queue.async(execute: work) },
            onMain: { work in DispatchQueue.main.async(execute: work) })
    }
    private static let queue = DispatchQueue(label: "Haris intel apps", qos: .utility)
}

struct IntelAppsRow: Equatable {
    /// The app's bundle path.
    let id: String
    /// Its name and version.
    let name: String
    let detail: String
    let running: Bool
}

struct IntelAppsPageModel: Equatable {
    var note = IntelAppsController.lastFullRosetta
    var needRosetta = "—"
    var runningNow = "—"
    var appleSilicon = "—"
    var rows: [IntelAppsRow] = []
    /// Said in place of the list: while the first check runs, or when no app is listed.
    var empty: String?
    var checking = false
}

/// Owns the Intel Apps page: checks the apps each time it is shown (again on
/// Check again) in the background, and follows apps opening and quitting while
/// shown. Main thread only.
final class IntelAppsController {
    static let lastFullRosetta = "Apple says macOS 27 is the last version with full Rosetta. Apps that need it may stop opening after that. Check each one for an update."

    private struct App {
        let path: String
        let name: String
        let version: String
        let architecture: AppArchitecture
        let lastUsed: Date?
    }
    private let environment: IntelAppsEnvironment
    private(set) var model = IntelAppsPageModel()
    var onChange: () -> Void = {}
    /// The apps in the folders, from the last check.
    private var found: [App]?
    private var running: [IntelAppsRunning] = []
    private var silicon = true
    private var rosetta = true
    private var started = false
    private var checking = false
    /// Bumped by every check and by stop, so an older check's result is dropped.
    private var generation: UInt64 = 0
    private var stopWatching: (() -> Void)?

    init(environment: IntelAppsEnvironment) { self.environment = environment }
    deinit { stopWatching?() }

    func start() {
        guard !started else { return }
        started = true
        stopWatching = environment.watchApps { [weak self] in self?.runningChanged() }
        check()
    }
    func stop() {
        guard started else { return }
        started = false
        checking = false
        generation &+= 1
        stopWatching?(); stopWatching = nil
    }
    func checkAgain() { if started { check() } }
    /// Only an app on the list.
    func reveal(_ id: String) {
        if model.rows.contains(where: { $0.id == id }) { environment.reveal(id) }
    }
    /// A listed app's icon: macOS's own for an app running from elsewhere, so
    /// nothing is read from a folder it protects.
    func icon(_ id: String) -> NSImage? {
        if let app = running.first(where: { $0.path == id }), found?.contains(where: { $0.path == id }) != true { return app.icon }
        return environment.icon(id)
    }

    private func check() {
        guard !checking else { return }
        checking = true
        generation &+= 1
        silicon = environment.appleSilicon()
        rosetta = environment.rosettaInstalled()
        let turn = generation, environment = self.environment
        render()
        environment.inBackground { [weak self] in
            var ignored: [String] = []
            let apps = AppsInventory.bundles(in: environment.appFolders(), listing: environment.listing, denied: &ignored)
                .map { Self.read($0, environment) }
            environment.onMain { [weak self] in
                guard let self, turn == self.generation else { return }
                self.checking = false
                self.found = apps
                self.runningChanged()
            }
        }
    }

    /// Lists the apps running with Rosetta again, without checking the folders again.
    private func runningChanged() {
        guard started, found != nil else { return }
        // On an Intel Mac every app runs natively, so none runs with Rosetta.
        running = silicon ? environment.translated() : []
        render()
    }

    private static func read(_ path: String, _ environment: IntelAppsEnvironment) -> App {
        let architecture = environment.architecture(path)
        let info = environment.bundleInfo(path)
        return App(path: path, name: info?.name ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                   version: info?.version ?? "", architecture: architecture,
                   lastUsed: architecture == .appleSilicon ? nil : environment.lastUsed(path))
    }

    private func render() {
        var next = IntelAppsPageModel(checking: checking)
        if let found {
            // A running helper counts for the listed or running app it sits inside
            // (an app sorts before its helpers); any other is listed itself.
            var runningPaths: Set<String> = []
            var listed = found.filter { $0.architecture == .intelOnly }
            var seen: Set<String> = []
            for app in running.sorted(by: { $0.path < $1.path }) where seen.insert(app.path).inserted {
                if found.contains(where: { $0.path == app.path }) { runningPaths.insert(app.path); continue }
                if let outer = (Array(runningPaths) + listed.map(\.path)).first(where: { app.path.hasPrefix($0 + "/") }) {
                    runningPaths.insert(outer); continue
                }
                // Nothing is read from an app elsewhere: it may sit in a folder macOS protects.
                listed.append(App(path: app.path, name: app.name, version: "", architecture: .unknown, lastUsed: nil))
                runningPaths.insert(app.path)
            }
            listed += found.filter { $0.architecture != .intelOnly && runningPaths.contains($0.path) }
            let text = AppsText(unit: .decimal, now: environment.now(), home: "")
            next.rows = listed.map { app in
                IntelAppsRow(id: app.path, name: app.version.isEmpty ? app.name : app.name + " " + app.version,
                             detail: Self.detail(app, text), running: runningPaths.contains(app.path))
            }.sorted { a, b in
                a.running != b.running ? a.running : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            let need = listed.filter { $0.architecture == .intelOnly }.count
            next.needRosetta = "\(need)"
            next.runningNow = "\(runningPaths.count)"
            next.appleSilicon = "\(found.filter { $0.architecture == .appleSilicon }.count)"
            next.empty = next.rows.isEmpty ? "All your apps are built for Apple silicon." : nil
            if !silicon { next.note = "This Mac has an Intel chip, so these apps run without Rosetta here." }
            else if !rosetta, need > 0 { next.note = "Rosetta isn't installed, so these apps can't open." }
        } else if checking {
            next.empty = "Checking your apps…"
        }
        if !silicon, found == nil { next.note = "This Mac has an Intel chip, so these apps run without Rosetta here." }
        guard next != model else { return }
        model = next
        onChange()
    }

    private static func detail(_ app: App, _ text: AppsText) -> String {
        switch app.architecture {
        case .intelOnly:
            guard let used = app.lastUsed else { return "Intel only" }
            let when = text.lastUsed(used)
            return "Intel only · last used " + when.prefix(1).lowercased() + when.dropFirst()
        case .appleSilicon: return "Set to open using Rosetta"
        case .unknown: return "Runs with Rosetta"
        }
    }
}

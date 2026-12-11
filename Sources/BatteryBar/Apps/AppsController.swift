import AppKit
import DiskScanCore

/// What an app bundle says about itself; nil fields are unknown.
struct AppBundleInfo: Equatable {
    var bundleID: String?
    var name: String?
    var version: String?
}

/// Everything the Apps page reads, injected so tests never touch real apps or files.
/// Files are only ever moved through the app's SafeTrash, after the owner's review.
struct AppsEnvironment {
    var listing: DiskListing
    var workers: Int
    var clock: () -> Double
    var homePath: () -> String
    /// Folders whose apps are listed, one level deep (an app inside a plain folder counts).
    var appFolders: () -> [String]
    var bundleInfo: (String) -> AppBundleInfo?
    var lastUsed: (String) -> Date?
    /// True when macOS knows an app with this identifier somewhere on this Mac.
    var isRegistered: (String) -> Bool
    var now: () -> Date
    var reveal: (String) -> Void
    var icon: (String) -> NSImage? = { _ in nil }
    /// True while the app at this path is running.
    var isRunning: (String) -> Bool = { _ in false }
    /// What an app's executable is built for, so an Intel-only app gets its tag.
    var architecture: (String) -> AppArchitecture = { _ in .unknown }
    /// Shows the review list; the indices of the items to move, or nil when cancelled.
    var review: (TrashReview) -> Set<Int>? = { _ in nil }
    var inBackground: (@escaping () -> Void) -> Void = { $0() }
    var onMain: (@escaping () -> Void) -> Void = { $0() }

    static func live() -> AppsEnvironment {
        let home = NSHomeDirectory()
        return AppsEnvironment(
            listing: PosixDiskListing(policy: .system), workers: 4, clock: { ProcessInfo.processInfo.systemUptime },
            homePath: { home }, appFolders: { ["/Applications", home + "/Applications"] },
            bundleInfo: { path in
                guard let info = NSDictionary(contentsOf: URL(fileURLWithPath: path + "/Contents/Info.plist")) else { return nil }
                func text(_ key: String) -> String? { (info[key] as? String).map(Fmt.sanitized).flatMap { $0.isEmpty ? nil : $0 } }
                return AppBundleInfo(bundleID: text("CFBundleIdentifier"),
                                     name: text("CFBundleDisplayName") ?? text("CFBundleName"),
                                     version: text("CFBundleShortVersionString") ?? text("CFBundleVersion"))
            },
            lastUsed: { path in
                guard let item = MDItemCreate(nil, path as CFString) else { return nil }
                return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
            },
            isRegistered: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil },
            now: { Date() },
            reveal: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) },
            icon: { NSWorkspace.shared.icon(forFile: $0) },
            isRunning: { path in NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.path == path } },
            architecture: AppArchitecture.read,
            review: TrashReviewSheet.ask,
            inBackground: { work in AppsEnvironment.queue.async(execute: work) },
            onMain: { work in DispatchQueue.main.async(execute: work) })
    }
    /// One measurement at a time.
    private static let queue = DispatchQueue(label: "Haris apps", qos: .utility)
}

enum AppsSort: Equatable { case totalSize, name, lastUsed }

enum AppsPageRequest: Equatable {
    case search(String)
    case sort(AppsSort)
    case selectApp(String?)
    case selectLeftover(String?)
    case selectFile(Int?)
    case reveal
    case refresh
    case uninstall
    case trashLeftover
    case showTrash
    /// A leftover's checkbox (Issue #448).
    case tickLeftover(String, Bool)
}

/// The list the owner reviews before anything goes to the Trash.
struct TrashReview: Equatable {
    struct Item: Equatable {
        let shownPath: String
        let size: String
        let checked: Bool
        /// False for an item that couldn't be read: shown, never moved.
        var enabled = true
    }
    let title: String
    let items: [Item]
    /// The known size of each item in bytes, for the running total.
    let bytes: [UInt64]
    /// False where only part of an item's size is known (or none of it).
    let exact: [Bool]
    let unit: ByteUnit
    /// A large removal needs "I've reviewed these items" ticked.
    let needsReviewMark: Bool
    let button: String
}

struct AppsRow: Equatable {
    let id: String
    let name: String
    let version: String
    let appSize: String
    let filesSize: String
    let total: String
    let lastUsed: String
    /// Built only for Intel Macs, so it needs Rosetta (B5, Issue #453).
    var intel = false
}
struct AppsFileRow: Equatable {
    let path: String
    let shownPath: String
    let size: String
    var kind = AppsFileKind.data
}
struct AppsLeftoverRow: Equatable {
    let id: String
    /// A readable app name made from the identifier.
    let name: String
    /// The kinds of files and their count; starts with the identifier when the name is a guess.
    let detail: String
    let size: String
    var ticked = false
}
/// What a file in the home Library is for, by the folder it sits in (Issue #448).
enum AppsFileKind: Equatable, CaseIterable {
    case temporary, web, settings, data

    /// By the folder the item sits in directly: the inventory lists the entries of Library's own folders.
    static func of(_ path: String) -> AppsFileKind {
        switch ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent {
        case "Caches", "Logs", "Saved Application State": return .temporary
        case "HTTPStorages", "WebKit": return .web
        case "Preferences": return .settings
        default: return .data
        }
    }
    var title: String {
        switch self {
        case .temporary: return "Temporary files"
        case .web: return "Web data"
        case .settings: return "Settings"
        case .data: return "App data"
        }
    }
    var detail: String {
        switch self {
        case .temporary: return "Rebuilt when needed"
        case .web: return "Sign-ins and cookies"
        case .settings: return "Your choices in the app"
        case .data: return "Saved documents and data"
        }
    }
    var badge: String {
        switch self {
        case .temporary: return "Safe to remove"
        case .web: return "May sign you out"
        case .settings: return "Resets the app"
        case .data: return "Deletes saved data"
        }
    }
    /// The kind inside a sentence, such as "Cache and settings".
    var word: String {
        switch self {
        case .temporary: return "cache"
        case .web: return "web data"
        case .settings: return "settings"
        case .data: return "app data"
        }
    }
}
struct AppsPageModel: Equatable {
    var status = ""
    var notes: [String] = []
    var search = ""
    var sort = AppsSort.totalSize
    var apps: [AppsRow] = []
    var selectedApp: String?
    var leftovers: [AppsLeftoverRow] = []
    var selectedLeftover: String?
    var filesTitle = ""
    var files: [AppsFileRow] = []
    var selectedFile: Int?
    /// The outcome of the last move, or why it couldn't start.
    var message: String?
    var canUninstall = false
    var canTrashLeftover = false
    var showTrashShown = false
}

/// Owns the Apps page: measures once when first shown (again on Refresh) in the
/// background and only reads. Main thread only.
final class AppsController {
    let view = AppsView()
    private let environment: AppsEnvironment
    private let commands: () -> (any TopbarCommands)?
    private var unitsOwner: (any TopbarCommands)?
    private var unitsObserver: UInt64?
    private var storageUnit = ByteUnit.decimal

    private var result: AppsResult?
    private var progress: (done: Int, of: Int)?
    private var stop: AppsStop?
    private var generation: UInt64 = 0
    private var attached = false
    private var stopped = false
    private var search = ""
    private var sort = AppsSort.totalSize
    private var selectedApp: String?
    private var selectedLeftover: String?
    /// Leftovers the owner ticked to move to the Trash.
    private var ticked: Set<String> = []
    private var selectedFile: Int?
    private let trash: () -> SafeTrash?
    /// The outcome of the last move, or why it couldn't start.
    private var message: String?
    private var movedSomething = false

    init(environment: AppsEnvironment, commands: @escaping () -> (any TopbarCommands)? = { nil },
         trash: @escaping () -> SafeTrash? = { nil }) {
        self.environment = environment
        self.commands = commands
        self.trash = trash
        view.onRequest = { [weak self] in self?.handle($0) }
        view.icon = environment.icon
    }

    func attach() {
        guard !stopped else { return }
        attached = true
        followStorageUnit()
        if result == nil && stop == nil { measure() }
        render()
    }
    func detach() {
        attached = false
        if let unitsObserver { unitsOwner?.removeObserver(unitsObserver) }
        unitsObserver = nil; unitsOwner = nil
    }
    func ownersChanged() { if attached { followStorageUnit(); render() } }
    /// Stops any measurement; the page stays as it was.
    func shutdown() {
        guard !stopped else { return }
        stopped = true
        stop?.stop(); stop = nil
        detach()
    }

    private func followStorageUnit() {
        if let unitsObserver { unitsOwner?.removeObserver(unitsObserver) }
        unitsObserver = nil
        unitsOwner = commands()
        storageUnit = unitsOwner?.snapshot.byteUnits.storage ?? .decimal
        unitsObserver = unitsOwner?.observe { [weak self] _, snapshot in
            guard let self, self.attached, self.storageUnit != snapshot.byteUnits.storage else { return }
            self.storageUnit = snapshot.byteUnits.storage
            self.render()
        }
    }

    private func measure() {
        stop?.stop()
        generation &+= 1
        let current = generation, stop = AppsStop(), environment = self.environment
        self.stop = stop
        progress = nil
        environment.inBackground { [weak self] in
            let result = AppsInventory.measure(environment, stop: stop) { done, total in
                environment.onMain { [weak self] in
                    guard let self, self.generation == current, self.stop === stop else { return }
                    self.progress = (done, total)
                    self.render()
                }
            }
            environment.onMain { [weak self] in
                guard let self, !self.stopped, self.generation == current, !stop.isStopped else { return }
                self.stop = nil
                self.result = result
                self.progress = nil
                self.render()
            }
        }
    }

    private func handle(_ request: AppsPageRequest) {
        guard !stopped else { return }
        switch request {
        case .search(let text): search = text
        case .sort(let order): sort = order
        case .selectApp(let id):
            if id != selectedApp { message = nil }
            selectedApp = id; selectedLeftover = nil; selectedFile = nil
        case .selectLeftover(let id):
            if id != selectedLeftover { message = nil }
            selectedLeftover = id; selectedApp = nil; selectedFile = nil
        case .selectFile(let index): selectedFile = index
        case .reveal:
            let files = selectedFiles()
            if let index = selectedFile, files.indices.contains(index) { environment.reveal(files[index].path) }
            else if let app = selectedApp { environment.reveal(app) }
            return
        case .refresh:
            measure()
        case .uninstall:
            uninstall()
        case .trashLeftover:
            trashLeftover()
        case .showTrash:
            trash()?.showTrash()
            return
        case .tickLeftover(let id, let on):
            // A tick for a leftover that isn't listed is dropped when the page is drawn.
            if on { ticked.insert(id) } else { ticked.remove(id) }
        }
        render()
    }

    static let turnOn = "Turn on “Allow Move to Trash” in Settings to remove apps and files."
    /// Apple's apps are part of macOS and are never offered.
    static func isApple(_ app: AppsApp) -> Bool {
        app.bundleID?.lowercased().hasPrefix("com.apple.") == true || app.path.hasPrefix("/System/")
    }

    /// Reviews the app and all its files, everything checked.
    private func uninstall() {
        guard let app = result?.apps.first(where: { $0.path == selectedApp }) else { return }
        guard let safe = trash(), safe.allowed else { message = Self.turnOn; return }
        if Self.isApple(app) { message = "Apple's apps can't be removed here."; return }
        if environment.isRunning(app.path) { message = "Quit \(app.name) first, then try again."; return }
        let bundle = AppsFile(path: app.path, size: app.size, identity: app.identity)
        review(safe, title: "Uninstall \(app.name)?", [bundle] + selectedFiles(), checked: true, app: app)
    }

    /// Reviews the files of every ticked leftover, checked: the owner chose them, and can untick any.
    private func trashLeftover() {
        let groups = (result?.leftovers ?? []).filter { ticked.contains($0.id) }.sorted { ($0.size.known, $1.id) > ($1.size.known, $0.id) }
        guard let first = groups.first else { return }
        guard let safe = trash(), safe.allowed else { message = Self.turnOn; return }
        let made = AppsText.leftoverName(first.id)
        let title = groups.count == 1 ? "Move \(made.sure ? made.name : first.id)'s files to the Trash?"
                                      : "Move the files of \(groups.count) removed apps to the Trash?"
        // Once reviewed, they are unticked: a file kept now isn't offered checked again.
        review(safe, title: title, groups.flatMap { Self.biggestFirst($0.files) }, checked: true, app: nil) { [weak self] in
            self?.ticked.subtract(groups.map(\.id))
        }
    }

    private func review(_ safe: SafeTrash, title: String, _ files: [AppsFile], checked: Bool, app: AppsApp?,
                        reviewed: () -> Void = {}) {
        guard !safe.isMoving else { message = "Wait for the current move to the Trash to finish."; return }
        let text = AppsText(unit: storageUnit, now: environment.now(), home: environment.homePath())
        // An item that couldn't be read is shown but can't be checked: there is nothing to check it against.
        let exact = files.map { file -> Bool in if case .bytes = file.size { return true }; return false }
        let total = files.reduce(UInt64(0)) { $0 + $1.size.known }
        let question = TrashReview(title: title,
                                   items: files.map { .init(shownPath: text.shown($0.path), size: text.size($0.size),
                                                            checked: checked && $0.identity != nil, enabled: $0.identity != nil) },
                                   bytes: files.map(\.size.known), exact: exact, unit: storageUnit,
                                   needsReviewMark: files.count > 20 || total > 10_000_000_000, button: "Move to Trash")
        guard let chosen = environment.review(question), !chosen.isEmpty else { return }
        reviewed()
        // The app may have been opened while the list was shown.
        if let app, environment.isRunning(app.path) { message = "Quit \(app.name) first, then try again."; return render() }
        let picked = files.indices.filter { chosen.contains($0) && files[$0].identity != nil }.map { index in
            TrashCandidate(path: files[index].path, name: (files[index].path as NSString).lastPathComponent,
                           identity: files[index].identity!, size: files[index].size.known, exactSize: exact[index])
        }
        let unreadable = files.filter { $0.identity == nil }
        for file in unreadable {
            safe.record(name: (file.path as NSString).lastPathComponent, path: file.path, size: nil, moved: false,
                        reason: "it couldn't be read")
        }
        guard !picked.isEmpty else { return moved([], unreadable: unreadable) }
        message = "Moving \(picked.count) item\(picked.count == 1 ? "" : "s") to the Trash…"
        render()
        // An app opened while its files move keeps the rest.
        let isRunning = environment.isRunning
        let stop: (() -> String?)? = app.map { app in { isRunning(app.path) ? "\(app.name) was opened; quit it first" : nil } }
        safe.move(picked, stopIf: stop) { [weak self] in self?.moved($0, unreadable: unreadable) }
    }

    private func moved(_ results: [TrashResult], unreadable: [AppsFile]) {
        guard !stopped else { return }
        let done = results.filter { $0.outcome == .moved }
        var parts: [String]
        if done.isEmpty {
            parts = ["Nothing was moved to the Trash."]
        } else {
            let bytes = done.reduce(UInt64(0)) { $0 + ($1.candidate.size ?? 0) }
            let known = DiskText.size(bytes, unit: storageUnit)
            let size = done.allSatisfy(\.candidate.exactSize) ? known : bytes == 0 ? "size unknown" : "at least " + known
            parts = ["Moved \(done.count) item\(done.count == 1 ? "" : "s") (\(size)) to the Trash. The space is freed when you empty the Trash."]
        }
        var refused: [String] = []
        for result in results {
            switch result.outcome {
            case .refused(let why), .failed(let why): refused.append("Couldn't move \(result.candidate.name): \(why).")
            case .moved, .notStarted: break
            }
        }
        refused += unreadable.map { "Couldn't move \(($0.path as NSString).lastPathComponent): it couldn't be read." }
        // A long list would be cut off here; Settings keeps every outcome.
        if refused.count > 2 {
            parts.append("Couldn't move \(refused.count) items; Settings › Move to Trash lists each one with the reason.")
        } else {
            parts += refused
        }
        message = parts.joined(separator: " ")
        if !done.isEmpty { movedSomething = true }
        if done.contains(where: { $0.candidate.path == selectedApp }) { selectedApp = nil }
        selectedFile = nil
        if !done.isEmpty { measure() }
        render()
    }

    private func selectedFiles() -> [AppsFile] {
        let files: [AppsFile]
        if let id = selectedApp { files = result?.apps.first { $0.path == id }?.files ?? [] }
        else if let id = selectedLeftover { files = result?.leftovers.first { $0.id == id }?.files ?? [] }
        else { files = [] }
        return Self.biggestFirst(files)
    }
    private static func biggestFirst(_ files: [AppsFile]) -> [AppsFile] {
        files.sorted { ($0.size.known, $1.path) > ($1.size.known, $0.path) }
    }

    private func render() {
        guard attached else { return }
        var model = AppsPageModel(search: search, sort: sort)
        let text = AppsText(unit: storageUnit, now: environment.now(), home: environment.homePath())
        guard let result else {
            model.status = progress.map { "Measuring apps… \($0.done) of \($0.of)" } ?? "Measuring apps…"
            return view.render(model)
        }
        model.status = text.status(result.apps)
        model.notes = result.deniedAppFolders.map { "No access to \(text.shown($0)); apps there aren't listed." }
            + result.deniedLibraryFolders.map { "No access to \(text.shown($0)); files kept there aren't counted." }
        if let progress { model.status = "Measuring apps… \(progress.done) of \(progress.of)" }
        let query = search.trimmingCharacters(in: .whitespaces)
        let apps = result.apps.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        model.apps = AppsText.sorted(apps, by: sort).map(text.row)
        model.selectedApp = selectedApp
        // A tick is kept only while its leftover is listed.
        ticked = ticked.filter { id in result.leftovers.contains { $0.id == id } }
        model.leftovers = result.leftovers.sorted { ($0.size.known, $1.id) > ($1.size.known, $0.id) }.map { group in
            var row = text.leftover(group)
            row.ticked = ticked.contains(group.id)
            return row
        }
        model.selectedLeftover = selectedLeftover
        if let id = selectedApp, let app = result.apps.first(where: { $0.path == id }) { model.filesTitle = "\(app.name)'s files" }
        else if let id = selectedLeftover { model.filesTitle = "Left by \(AppsText.leftoverName(id).name)" }
        model.files = selectedFiles().map(text.file)
        model.selectedFile = selectedFile
        model.message = message
        model.canUninstall = result.apps.first { $0.path == selectedApp }.map { !Self.isApple($0) } ?? false
        model.canTrashLeftover = !ticked.isEmpty
        model.showTrashShown = movedSomething
        view.render(model)
    }
}

/// The words and sizes the Apps page shows.
struct AppsText {
    let unit: ByteUnit
    let now: Date
    let home: String
    var calendar = Calendar.current

    func size(_ value: UInt64) -> String { DiskText.size(value, unit: unit) }
    func size(_ value: AppsSize) -> String {
        switch value {
        case .bytes(let bytes): return size(bytes)
        case .atLeast(let bytes): return "at least " + size(bytes)
        case .noAccess: return "No access"
        }
    }
    /// A path under the home folder starts with "~".
    func shown(_ path: String) -> String { path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path }

    func row(_ app: AppsApp) -> AppsRow {
        // An app whose own bundle can't be read has no total worth showing.
        let total = app.size == .noAccess ? "No access" : size(app.total)
        return AppsRow(id: app.path, name: app.name, version: app.version, appSize: size(app.size),
                       filesSize: size(app.filesSize), total: total, lastUsed: lastUsed(app.lastUsed),
                       intel: app.architecture == .intelOnly)
    }
    func file(_ file: AppsFile) -> AppsFileRow {
        AppsFileRow(path: file.path, shownPath: shown(file.path), size: size(file.size), kind: .of(file.path))
    }
    func leftover(_ group: AppsLeftover) -> AppsLeftoverRow {
        let made = Self.leftoverName(group.id)
        let kinds = AppsFileKind.allCases.filter { kind in group.files.contains { AppsFileKind.of($0.path) == kind } }.map(\.word)
        var phrase = kinds.count > 1 ? kinds.dropLast().joined(separator: ", ") + " and " + kinds[kinds.count - 1] : kinds.first ?? ""
        phrase = phrase.prefix(1).uppercased() + phrase.dropFirst()
        let count = "\(group.files.count) item\(group.files.count == 1 ? "" : "s")"
        let detail = (made.sure ? [] : [group.id]) + (phrase.isEmpty ? [] : [phrase]) + [count]
        return AppsLeftoverRow(id: group.id, name: made.name, detail: detail.joined(separator: " · "), size: size(group.size))
    }
    /// Words that name a kind of build, not the app ("com.spotify.client" is Spotify).
    private static let genericParts: Set<String> = ["app", "mac", "macos", "osx", "client", "desktop", "helper", "launcher", "agent"]
    /// A readable app name for a leftover's identifier: the maker and the product
    /// ("com.microsoft.excel" is Microsoft Excel), or one of them when they repeat.
    /// It is sure only for two plain words of at least three letters.
    static func leftoverName(_ id: String) -> (name: String, sure: Bool) {
        var parts = id.lowercased().split(separator: ".").dropFirst().map(String.init)
        while parts.count > 1, let last = parts.last, genericParts.contains(last) { parts.removeLast() }
        func title(_ word: String) -> String {
            word.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        // A part with no letter or digit ("_") names nothing.
        let words = parts.filter { $0.contains { $0.isLetter || $0.isNumber } }
        guard let vendor = words.first, let product = words.last else { return (id, false) }
        let name = words.count == 1 || vendor.contains(product) || product.contains(vendor) ? title(product) : title(vendor) + " " + title(product)
        let sure = parts.count <= 2 && parts.allSatisfy { $0.count >= 3 && $0.allSatisfy(\.isLetter) }
        return (name, sure)
    }
    func status(_ apps: [AppsApp]) -> String {
        "\(apps.count) app\(apps.count == 1 ? "" : "s") · \(size(AppsSize.sum(apps.map(\.total)))) with their files"
    }
    /// "Today", "Yesterday", "5 days ago", "3 months ago", "2 years ago"; "—" when unknown.
    func lastUsed(_ date: Date?) -> String {
        guard let date else { return "—" }
        let days = max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0)
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case ..<30: return "\(days) days ago"
        case ..<365: let months = days / 30; return months == 1 ? "1 month ago" : "\(months) months ago"
        default: let years = days / 365; return years == 1 ? "1 year ago" : "\(years) years ago"
        }
    }
    static func sorted(_ apps: [AppsApp], by order: AppsSort) -> [AppsApp] {
        func name(_ a: AppsApp, _ b: AppsApp) -> Bool { a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
        switch order {
        case .name: return apps.sorted(by: name)
        case .totalSize:
            return apps.sorted { a, b in
                let x = a.total.known, y = b.total.known
                return x != y ? x > y : name(a, b)
            }
        case .lastUsed:
            return apps.sorted { a, b in
                switch (a.lastUsed, b.lastUsed) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return name(a, b)
                }
            }
        }
    }
}

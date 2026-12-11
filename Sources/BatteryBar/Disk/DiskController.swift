import AppKit
import DiskScanCore

/// An external disk the owner can choose to scan.
struct DiskVolume: Equatable {
    let name: String
    let path: String
}

/// What the owner chose to scan.
enum DiskScopeChoice: Equatable {
    case home, startupDisk, volume(DiskVolume), folder(String)

    var title: String {
        switch self {
        case .home: return "Home Folder"
        case .startupDisk: return "Startup Disk"
        case .volume(let volume): return volume.name
        case .folder(let path): return (path as NSString).lastPathComponent
        }
    }
    /// The SF Symbol beside the scope's name in the path bar.
    var symbol: String {
        switch self {
        case .home: return "house"
        case .startupDisk: return "internaldrive"
        case .volume: return "externaldrive"
        case .folder: return "folder"
        }
    }
    /// A whole disk can be compared with what macOS reports for it.
    var wholeDisk: String? {
        switch self {
        case .startupDisk: return "/"
        case .volume(let volume): return volume.path
        case .home, .folder: return nil
        }
    }
}

/// Every native effect the Disk page uses, injected so tests never read the owner's disks.
struct DiskEnvironment {
    var listing: DiskListing
    var workers: Int
    var clock: () -> Double
    var homePath: () -> String
    var externalVolumes: () -> [DiskVolume]
    var chooseFolder: () -> String?
    /// Total and available bytes macOS reports for the volume holding a path.
    var volumeUsage: (String) -> (total: UInt64, available: UInt64)?
    var startTicker: (Double, @escaping () -> Void) -> (() -> Void)
    /// Calls back with the path of each disk that is unmounted; returns a stop function.
    var observeUnmount: (@escaping (String) -> Void) -> (() -> Void)
    /// What the page's actions do outside the app.
    var actions = DiskActions.none
    /// Where page preparation runs, and how its result gets back to the main thread.
    var inBackground: (@escaping () -> Void) -> Void = { $0() }
    var onMain: (@escaping () -> Void) -> Void = { $0() }
    /// Where the outcome of a move to the Trash is recorded (the app's log).
    /// The text is an argument, never the format: a name may hold "%".
    var log: (String) -> Void = { NSLog("Haris: %@", $0) }
    /// Whether the owner allows moving to the Trash (Settings). The window
    /// always answers from the app's SafeTrash.
    var trashAllowed: () -> Bool = { true }
    /// Taken on the main thread when a move is confirmed: answers the switch
    /// from any thread right before the move. nil uses `trashAllowed`.
    var trashGate: (() -> (() -> Bool))? = nil
    /// Adds a move's outcome to the app's Trash log: name, path, size, moved, why not.
    var recordTrash: (String, String, UInt64?, Bool, String?) -> Void = { _, _, _, _, _ in }
    /// Runs once after the given seconds on the main thread; returns a function that calls it off.
    var startTimer: (Double, @escaping () -> Void) -> (() -> Void) = { _, _ in {} }
    /// The time a finished scan is recorded with.
    var now: () -> Date = { Date() }
    /// 1.1.1 T1: Full Disk Access, asked before a manual scan of protected folders.
    var fullDiskAccess = FullDiskAccessEnvironment.granted

    static func live() -> DiskEnvironment {
        DiskEnvironment(
            listing: PosixDiskListing(), workers: DiskScanner.defaultWorkers,
            clock: { ProcessInfo.processInfo.systemUptime },
            homePath: { FileManager.default.homeDirectoryForCurrentUser.path },
            externalVolumes: {
                let keys: [URLResourceKey] = [.volumeIsRootFileSystemKey, .volumeLocalizedNameKey, .volumeIsBrowsableKey]
                let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
                return urls.compactMap { url in
                    guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsRootFileSystem != true,
                          values.volumeIsBrowsable != false else { return nil }
                    return DiskVolume(name: values.volumeLocalizedName ?? url.lastPathComponent, path: url.path)
                }
            },
            chooseFolder: {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.prompt = "Choose"
                panel.message = "Choose a folder to scan."
                return panel.runModal() == .OK ? panel.url?.path : nil
            },
            volumeUsage: { path in
                let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
                guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
                      let total = values.volumeTotalCapacity, let available = values.volumeAvailableCapacity,
                      total >= available else { return nil }
                return (UInt64(total), UInt64(available))
            },
            startTicker: { seconds, tick in
                let timer = Timer(timeInterval: seconds, repeats: true) { _ in tick() }
                timer.tolerance = seconds / 4
                RunLoop.main.add(timer, forMode: .common)
                return { timer.invalidate() }
            },
            observeUnmount: { handler in
                let center = NSWorkspace.shared.notificationCenter
                let token = center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { note in
                    if let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { handler(url.path) }
                }
                return { center.removeObserver(token) }
            },
            actions: .live,
            inBackground: { pagePreparation.async(execute: $0) },
            onMain: { DispatchQueue.main.async(execute: $0) },
            startTimer: { seconds, fire in
                let timer = Timer(timeInterval: seconds, repeats: false) { _ in fire() }
                timer.tolerance = seconds / 10
                RunLoop.main.add(timer, forMode: .common)
                return { timer.invalidate() }
            }, fullDiskAccess: .live())
    }
    /// One serial queue, so page preparations finish in the order they were asked for.
    private static let pagePreparation = DispatchQueue(label: "Haris disk page", qos: .userInitiated)
}

/// What the Move to Trash confirmation shows.
struct TrashQuestion: Equatable {
    let name: String
    let path: String
    let size: String
}

/// Reveal, Copy Path, Open and Quick Look, injected so tests never touch Finder.
struct DiskActions {
    var reveal: (String) -> Void
    var copyPath: (String) -> Void
    var open: (String) -> Void
    /// nil: the page's own Quick Look panel control.
    var quickLook: ((String) -> Void)?
    /// Asks before opening something that may download; true to go ahead.
    var confirmDownload: (String) -> Bool
    /// Moves one item to the macOS Trash (never deletes); throws why it couldn't.
    var moveToTrash: (String) throws -> Void = { _ in throw CocoaError(.featureUnsupported) }
    /// Asks before moving to the Trash; true only when the owner chooses Move to Trash.
    var confirmTrash: (TrashQuestion) -> Bool = { _ in false }
    static let none = DiskActions(reveal: { _ in }, copyPath: { _ in }, open: { _ in }, quickLook: { _ in },
                                  confirmDownload: { _ in false })
    static let live = DiskActions(
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) },
        copyPath: { path in
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(path, forType: .string)
        },
        open: { NSWorkspace.shared.open(URL(fileURLWithPath: $0)) },
        quickLook: nil,
        confirmDownload: { name in
            let alert = NSAlert()
            alert.messageText = "Download “\(name)” from iCloud?"
            alert.informativeText = "It isn't on this Mac. Opening it will download it."
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn
        },
        moveToTrash: { try FileManager.default.trashItem(at: URL(fileURLWithPath: $0), resultingItemURL: nil) },
        confirmTrash: { DestructiveAlert.confirmed(trashAlert($0).runModal()) })

    static func trashAlert(_ question: TrashQuestion) -> NSAlert {
        DestructiveAlert.make("Move “\(question.name)” to the Trash?",
                              informative: "\(question.path)\nSize: \(question.size)\n\nIt goes to the macOS Trash. To restore it, open the Trash in Finder and use Put Back. The space is freed only when you empty the Trash.",
                              action: "Move to Trash")
    }
}

/// Owns the Disk page: the chosen scope, the current scan and what the page
/// shows. The scan keeps going while the page is hidden; only drawing stops.
/// All state is confined to the main thread.
final class DiskController {
    let view = DiskView()
    private let environment: DiskEnvironment
    private lazy var scanner = DiskScanner(listing: environment.listing, workers: environment.workers, clock: environment.clock)
    private(set) var scan: DiskScan?
    private var scanned: DiskScopeChoice?
    private var choices: [DiskScopeChoice] = []
    private var chosen = DiskScopeChoice.home
    private var scopeFailure: DiskListingFailure?
    /// The selected item in each column, left to right.
    private var selection: [DiskNodeID] = []
    /// The selected file in the largest-files list.
    private var largestSelection: DiskNodeID?
    private var showLargest = false
    private var attached = false
    private var stopTicker: (() -> Void)?
    private var stopUnmount: (() -> Void)?
    private var stopped = false
    /// Bumped by every change the owner makes or the scan's scope sees; a page
    /// prepared from an older state is dropped. Display ticks don't bump it.
    private var stateVersion: UInt64 = 0
    /// One preparation runs at a time; asks meanwhile are merged into one more.
    private var preparing = false
    private var prepareAgain = false
    /// Keyboard focus to move once the page that shows it has been drawn.
    private var pendingFocus: (version: UInt64, column: Int)?
    /// Only the latest action runs once its item has been checked.
    private var actionToken: UInt64 = 0
    /// The page last drawn; arrow keys move within what it shows.
    private var shown: DiskPageModel?

    /// The shared settings owner, for the storage unit; nil counts sizes as Finder does.
    private let commands: () -> (any TopbarCommands)?
    private var unitsOwner: (any TopbarCommands)?
    private var unitsObserver: UInt64?
    private var storageUnit = ByteUnit.decimal

    /// Where a finished Home or Startup Disk scan leaves its largest items for the Overview.
    private let breakdown: () -> DiskBreakdownStore?

    /// 1.1.1 T1: the access sheet over the page, Scan anyway chosen in this launch,
    /// and whether access was missing when last read.
    private var accessPrompt: FullDiskAccessPrompt?
    private var scanAnyway = false
    private var accessMissing = false
    private var activeObserver: NSObjectProtocol?

    init(environment: DiskEnvironment, commands: @escaping () -> (any TopbarCommands)? = { nil },
         breakdown: @escaping () -> DiskBreakdownStore? = { nil }) {
        self.environment = environment
        self.commands = commands
        self.breakdown = breakdown
        view.onRequest = { [weak self] in self?.handle($0) }
        stopUnmount = environment.observeUnmount { [weak self] in self?.unmounted($0) }
    }

    func attach() {
        attached = true
        followStorageUnit()
        // The person may come back from System Settings.
        activeObserver = activeObserver ?? NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in self?.refreshAccess() }
        accessMissing = !environment.fullDiskAccess.granted()
        render()
    }
    func detach() {
        attached = false
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = nil
        stopTicker?(); stopTicker = nil
        if let unitsObserver { unitsOwner?.removeObserver(unitsObserver) }
        unitsObserver = nil; unitsOwner = nil
    }
    /// Owners bound after the page was shown take effect at once.
    func ownersChanged() { if attached { followStorageUnit(); render() } }

    /// Sizes follow the storage choice; a change redraws the page with no new scan.
    private func followStorageUnit() {
        if let unitsObserver { unitsOwner?.removeObserver(unitsObserver) }
        unitsObserver = nil
        unitsOwner = commands()
        use(unitsOwner?.snapshot.byteUnits.storage ?? .decimal)
        unitsObserver = unitsOwner?.observe { [weak self] _, snapshot in
            guard let self, self.attached, !self.stopped, self.storageUnit != snapshot.byteUnits.storage else { return }
            self.use(snapshot.byteUnits.storage)
            self.render()
        }
    }
    /// A page still being prepared with the old unit is dropped, also one asked
    /// for before the page was hidden and the unit changed.
    private func use(_ unit: ByteUnit) {
        guard unit != storageUnit else { return }
        storageUnit = unit
        stateVersion &+= 1
    }
    /// Calls `done` once no move to the Trash is running. A confirmed move that
    /// hasn't started is called off and never starts; one already moving is
    /// waited for, so Quit records its outcome first (FR-004).
    func whenMovesEnd(_ done: @escaping () -> Void) {
        guard let current = moving else { return done() }
        if current.ticket.cancel() {
            moving = nil
            environment.log("Quit before “\(current.name)” was moved to the Trash; nothing was moved.")
            return done()
        }
        moveWaiters.append(done)
    }

    /// How long a closed window keeps the scan. A full startup-disk scan holds
    /// hundreds of megabytes, so it isn't kept while the app sits in the menu bar.
    static let releaseDelay: Double = 300
    private var cancelRelease: (() -> Void)?
    /// The window was shown again: the scan is kept.
    func windowOpened() {
        cancelRelease?()
        cancelRelease = nil
        refreshAccess()
    }
    /// The window was closed: the scan is let go once it has stayed closed for `releaseDelay`.
    func windowClosed() {
        guard !stopped, scan != nil else { return }
        cancelRelease?()
        cancelRelease = environment.startTimer(Self.releaseDelay) { [weak self] in self?.releaseScan() }
    }
    /// The page goes back to no scan. A scan still running or a move to the
    /// Trash is never cut short: the release is tried again later. The last
    /// reference is dropped in the background, where the memory is freed.
    private func releaseScan() {
        cancelRelease = nil
        guard !stopped, let state = scan?.progress.state else { return }
        guard state != .scanning, moving == nil else { return windowClosed() }
        stateVersion &+= 1
        cancelPendingActions()
        let parting = Parting(scan)
        scan = nil
        scanned = nil
        scopeFailure = nil
        selection = []
        largestSelection = nil
        shown = nil
        pendingFocus = nil
        environment.inBackground { parting.drop() }
    }
    /// Carries the last reference to the background, so the main thread never holds it to the end.
    private final class Parting {
        private var scan: DiskScan?
        init(_ scan: DiskScan?) { self.scan = scan }
        func drop() { scan = nil }
    }

    /// Stops the scan and every observer; the page stays as it was.
    func shutdown() {
        guard !stopped else { return }
        // Stopped first: closing the sheet must not start a scan.
        stopped = true
        accessPrompt?.close()
        cancelRelease?()
        cancelRelease = nil
        cancelPendingActions()
        detach()
        scan?.stop()
        stopUnmount?(); stopUnmount = nil
    }

    // MARK: - Requests

    private func handle(_ request: DiskPageRequest) {
        guard !stopped else { return }
        stateVersion &+= 1
        switch request {
        case .choose(let index):
            if index < choices.count { chosen = choices[index] }
            else if let path = environment.chooseFolder() { chosen = .folder(path) }
        case .scanOrStop:
            if scan?.progress.state == .scanning { scan?.stop() } else { scanAsking(chosen) }
        case .allowAccess:
            if let window = view.window { presentAccess(.intro, over: window) { _ in } }
        case .rescan:
            cancelPendingActions()
            if let scan, let folder = selectedFolder, scan.rescan(folder) {
                scopeFailure = nil
                breakdown()?.pageStarted(scan)
            }
        case .showLargest(let on):
            showLargest = on
        case .select(let column, let id):
            selection = Array(selection.prefix(column)) + (id.map { [$0] } ?? [])
        case .selectLargest(let id):
            largestSelection = id
        case .moveRight(let column):
            // Only into a column already drawn: no query here on the main thread.
            guard let columns = shown?.columns, column + 1 < columns.count, column < selection.count,
                  columns[column].selected == selection[column], let first = columns[column + 1].rows.first else { return }
            selection = Array(selection.prefix(column + 1)) + [first.id]
            pendingFocus = (stateVersion, column + 1)
        case .moveLeft(let column):
            guard column > 0 else { return }
            selection = Array(selection.prefix(column))
            pendingFocus = (stateVersion, column - 1)
        case .goTo(let level):
            // The folder at `level` stays selected in its column; anything deeper closes.
            selection = Array(selection.prefix(max(0, level)))
        case .reveal, .copyPath, .open, .quickLook:
            act(request)
            return
        case .moveToTrash:
            trash()
            return
        }
        render()
    }

    // MARK: - Full Disk Access (1.1.1 T1)

    /// Without access, a scan that may reach protected folders asks first, once
    /// per launch: Scan anyway, or Open System Settings and scan once access is on.
    private func scanAsking(_ choice: DiskScopeChoice) {
        guard holdsProtectedFolders(choice), !scanAnyway, !environment.fullDiskAccess.granted(),
              let window = view.window else { return start(choice) }
        let prompt = presentAccess(.scan, over: window) { [weak self] granted in
            guard granted else { return }
            self?.startNow(choice)
        }
        prompt?.onScanAnyway = { [weak self] in
            self?.scanAnyway = true
            self?.startNow(choice)
        }
    }
    /// A scan started from the sheet, outside a request: the page follows at once.
    private func startNow(_ choice: DiskScopeChoice) {
        guard !stopped else { return }
        start(choice)
        render()
    }
    @discardableResult
    private func presentAccess(_ kind: FullDiskAccessSheet.Kind, over window: NSWindow,
                               closed: @escaping (Bool) -> Void) -> FullDiskAccessPrompt? {
        guard accessPrompt == nil else { return nil }
        let prompt = FullDiskAccessPrompt(environment: environment.fullDiskAccess, kind: kind)
        prompt.onClose = { [weak self] granted in
            self?.accessPrompt = nil
            self?.refreshAccess()
            closed(granted)
        }
        guard prompt.present(over: window) else { return nil }
        accessPrompt = prompt
        return prompt
    }
    /// Home, the startup disk and folders inside Home hold the places macOS protects.
    /// A chosen folder is compared as the scan will see it: links resolved, and
    /// case ignored on a disk that ignores it, whole path parts only.
    private func holdsProtectedFolders(_ choice: DiskScopeChoice) -> Bool {
        switch choice {
        case .home, .startupDisk: return true
        case .volume: return false
        case .folder(let path):
            let listing = environment.listing
            var home = (try? listing.canonicalPath(environment.homePath())) ?? environment.homePath()
            var folder = (try? listing.canonicalPath(path)) ?? path
            if listing.ignoresCase(at: home) { home = home.lowercased(); folder = folder.lowercased() }
            return folder == home || folder.hasPrefix(home.hasSuffix("/") ? home : home + "/")
        }
    }
    private func refreshAccess() {
        guard !stopped else { return }
        accessMissing = !environment.fullDiskAccess.granted()
        render()
    }
    /// The note while access is missing: how many folders the last record
    /// carried from an earlier scan, or the plain rule when it carried none.
    private func accessNote() -> String {
        let record = breakdown()?.current
        let carried = record.flatMap { r in r.protected?.filter { $0.date < r.date }.count } ?? 0
        let rest = "Automatic updates skip them without asking."
        switch carried {
        case 0: return "Protected folders aren't measured without Full Disk Access. \(rest)"
        case 1: return "1 protected folder wasn't measured. \(rest)"
        default: return "\(carried) protected folders weren't measured. \(rest)"
        }
    }

    private func start(_ choice: DiskScopeChoice) {
        stateVersion &+= 1
        cancelPendingActions()
        let listing = environment.listing
        selection = []
        largestSelection = nil
        scanned = choice
        do {
            let scope: DiskScope
            switch choice {
            case .home: scope = try DiskScope.folder(environment.homePath(), listing: listing)
            case .startupDisk: scope = try DiskScope.startupDisk(listing: listing)
            case .volume(let volume): scope = try DiskScope.folder(volume.path, listing: listing)
            case .folder(let path): scope = try DiskScope.folder(path, listing: listing)
            }
            scopeFailure = nil
            let recorded: String?
            switch choice {
            // The Overview measures the startup disk: a Home folder elsewhere is not recorded.
            case .home: recorded = onStartupDisk(scope) ? "Home" : nil
            case .startupDisk: recorded = "Startup Disk"
            case .volume, .folder: recorded = nil
            }
            // Read now, on the main thread: the record the protected places' last sizes come from,
            // and where Home is on the startup disk, as the scan sees it.
            let previous = breakdown()?.current
            let homePath = (try? listing.canonicalPath(environment.homePath())) ?? environment.homePath()
            let home = recorded == "Startup Disk" ? homePath.split(separator: "/").map(String.init) : []
            let started = scanner.start(scope, whenRead: recorded.map { name in
                { [weak self] in self?.read($0, $1, scope: name, home: home, previous: previous) } })
            scan = started
            // An automatic refresh stops: the owner's own scan comes first.
            breakdown()?.pageStarted(started)
        } catch {
            scan?.stop()
            scan = nil
            scopeFailure = error as? DiskListingFailure ?? .failed(-1)
        }
    }

    /// A whole Home or Startup Disk scan was read: its largest items and categories
    /// are kept for the Overview. Runs on a scan worker; the record is kept on the
    /// main thread, only while that scan is still the latest.
    private func read(_ finished: DiskScan, _ largest: [DiskNodeSummary], scope: String, home: [String],
                      previous: DiskBreakdown?) {
        let breakdown = DiskBreakdown.make(finished, largest: largest, scope: scope, home: home, date: environment.now(),
                                           previous: previous)
        environment.onMain { [weak self] in
            guard let self, !self.stopped, self.scanner.current === finished,
                  finished.progress.state != .disconnected else { return }
            if let breakdown { self.breakdown()?.record(breakdown) }
        }
    }
    private func onStartupDisk(_ scope: DiskScope) -> Bool { Self.onStartupDisk(scope, listing: environment.listing) }
    /// Whether every disk the scope may enter is part of the startup disk.
    static func onStartupDisk(_ scope: DiskScope, listing: DiskListing) -> Bool {
        guard let startup = try? DiskScope.startupDisk(listing: listing) else { return false }
        return scope.devices.isSubset(of: startup.devices)
    }

    /// The scan stops at once; a hidden page is drawn only when shown again.
    private func unmounted(_ path: String) {
        guard let scan, path != "/" else { return }
        let root = scan.scope.root
        guard root == path || root.hasPrefix(path.hasSuffix("/") ? path : path + "/") else { return }
        stateVersion &+= 1
        cancelPendingActions()
        scan.disconnect()
        render()
    }

    // MARK: - Actions

    /// Acts on the selected item: the list's selection while it is shown,
    /// otherwise the deepest column selection. Before touching the item, its
    /// path must still hold the same item the scan saw; that check runs in the
    /// background, and only the latest action goes ahead. Symlinks are never
    /// opened or previewed (their target was never checked). Cloud-only content
    /// is never previewed, and opens only after the owner agrees to a download
    /// and a second check finds the same item. What another app or Quick Look
    /// reads after the hand-off is up to it.
    private func act(_ request: DiskPageRequest) {
        guard let scan, let id = showLargest ? largestSelection : selection.last,
              let item = scan.summary(id), let path = scan.path(of: id) else { return }
        actionToken &+= 1
        let token = actionToken
        if request == .copyPath {
            environment.actions.copyPath(path)
            return view.showMessage(nil)
        }
        if request != .reveal {
            if item.state == .unreadable { return view.showMessage("This item can't be read.") }
            if item.kind == .symlink { return view.showMessage("This is a symlink. Show it in Finder to see where it points.") }
        }
        check(path, is: item, token: token) { [weak self] dataless in
            guard let self else { return }
            let inCloud = item.state == .cloudOnly || dataless
            switch request {
            case .reveal:
                self.environment.actions.reveal(path)
            case .quickLook:
                guard !inCloud else {
                    return self.view.showMessage("Quick Look isn't available for items in iCloud that aren't downloaded, so nothing is downloaded.")
                }
                if let quickLook = self.environment.actions.quickLook { quickLook(path) } else { self.view.preview(path: path) }
            case .open:
                guard inCloud else { self.environment.actions.open(path); return self.view.showMessage(nil) }
                guard self.environment.actions.confirmDownload(item.name) else { return self.view.showMessage(nil) }
                // The question may have been open a while: check again before opening.
                self.check(path, is: item, token: token) { [weak self] _ in
                    self?.environment.actions.open(path)
                    self?.view.showMessage(nil)
                }
                return
            default:
                return
            }
            self.view.showMessage(nil)
        }
    }
    /// The home folder's own folders: never moved from here, though what is inside them may be.
    private static let mainFolders = ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music",
                                      "Pictures", "Public", "Applications", ".Trash"]
    private enum TrashCheck { case same, changed, protected }
    /// A queued move that a new scan, a rescan, a disconnect or shutdown can
    /// still call off. The background step claims it right before its last
    /// check; once claimed, the move goes ahead.
    private final class TrashTicket {
        private let lock = NSLock()
        private var cancelled = false, claimed = false
        /// True when the move is called off; false when it has already started.
        @discardableResult func cancel() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if !claimed { cancelled = true }
            return !claimed
        }
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            claimed = true
            return true
        }
    }
    /// The confirmed move until its outcome is back, and who waits for it to end.
    private var moving: (ticket: TrashTicket, name: String)?
    private var moveWaiters: [() -> Void] = []
    /// Calls off any queued action and any move not started yet; a started move ends on its own.
    private func cancelPendingActions() {
        actionToken &+= 1
        if let moving, moving.ticket.cancel() { self.moving = nil }
    }
    private func moveEnded(_ ticket: TrashTicket) {
        guard moving?.ticket === ticket else { return }
        moving = nil
        let waiters = moveWaiters
        moveWaiters = []
        waiters.forEach { $0() }
    }
    private struct TrashRefused: Error { let check: TrashCheck }
    private struct TrashOff: Error {}

    /// Is the item at `path` still the scanned one, and not the home folder or
    /// one of its main folders (by identity, whatever the letter case)? Off the main thread.
    private static func verify(_ path: String, _ item: DiskNodeSummary, listing: DiskListing, protected: [String]) -> TrashCheck {
        guard let now = try? listing.entry(at: path), now.identity == item.identity else { return .changed }
        for location in protected where (try? listing.entry(at: location))?.identity == now.identity { return .protected }
        return .same
    }

    /// Moves the one selected item to the macOS Trash, and only that: never a
    /// permanent delete. Only items inside the home folder (not its main
    /// folders, in any letter case, or anything already in the Trash), only
    /// once the scan has ended, and only after the owner confirms. The item is
    /// checked before the question; afterwards the last check and the move run
    /// together off the main thread. A new scan, a rescan or a disconnect while
    /// waiting drops the move. A file system can still change between that last
    /// check and the move; the two are not one atomic step.
    private func trash() {
        guard let scan, scan.progress.state != .scanning, let id = showLargest ? largestSelection : selection.last,
              let item = scan.summary(id), let path = scan.path(of: id) else { return }
        guard environment.trashAllowed() else {
            return view.showMessage("Turn on “Allow Move to Trash” in Settings to move items to the Trash.")
        }
        actionToken &+= 1
        let token = actionToken
        let homePath = environment.homePath()
        let home = (try? environment.listing.canonicalPath(homePath)) ?? homePath
        guard path.hasPrefix(home + "/") else { return view.showMessage("Only items inside your home folder can be moved to the Trash.") }
        let inside = String(path.dropFirst(home.count + 1)).lowercased()
        let mainFolder = "“\(item.name)” is one of your main folders and can't be moved to the Trash here."
        if Self.mainFolders.contains(where: { $0.lowercased() == inside }) { return view.showMessage(mainFolder) }
        if inside.hasPrefix(".trash/") { return view.showMessage("“\(item.name)” is already in the Trash.") }
        if item.kind == .directory, inside.hasPrefix("library/"), !inside.dropFirst("library/".count).contains("/") {
            return view.showMessage("“\(item.name)” is one of your Library's own folders and can't be moved to the Trash here.")
        }
        if item.state == .otherVolume { return view.showMessage("“\(item.name)” is another disk and can't be moved to the Trash.") }
        let size: String
        switch item.state {
        case .complete: size = "\(DiskText.size(item.allocated, unit: storageUnit)) on disk"
        case .incomplete: size = "at least \(DiskText.size(item.allocated, unit: storageUnit)) on disk (part unknown)"
        default: size = "unknown"
        }
        let question = TrashQuestion(name: item.name, path: path, size: size)
        let protected = [home] + Self.mainFolders.map { home + "/" + $0 }
        let environment = self.environment, listing = environment.listing, actions = environment.actions
        let changed = "This item changed since the scan. Rescan its folder first."
        // Waiting steps know the scan by its number only, so they never keep one that was let go.
        let generation = scan.generation
        /// Still the action asked for, on the scan shown, with the item still in it.
        let current: () -> Bool = { [weak self] in
            guard let self, token == self.actionToken, let shown = self.scan, shown.generation == generation else { return false }
            return shown.summary(id) != nil
        }
        environment.inBackground { [weak self] in
            let first = Self.verify(path, item, listing: listing, protected: protected)
            environment.onMain { [weak self] in
                guard let self, !self.stopped, current() else { return }
                switch first {
                case .changed: return self.view.showMessage(changed)
                case .protected: return self.view.showMessage(mainFolder)
                case .same: break
                }
                guard actions.confirmTrash(question) else { return self.view.showMessage(nil) }
                guard current() else { return }
                let stillAllowed = environment.trashGate?() ?? environment.trashAllowed
                let ticket = TrashTicket()
                self.moving = (ticket, item.name)
                environment.inBackground { [weak self] in
                    guard ticket.claim() else { return }
                    let result: Result<Void, Error>
                    switch Self.verify(path, item, listing: listing, protected: protected) {
                    // Turned off in Settings after the question: nothing moves.
                    case .same where !stillAllowed(): result = .failure(TrashOff())
                    case .same: result = Result { try actions.moveToTrash(path) }
                    case let check: result = .failure(TrashRefused(check: check))
                    }
                    environment.onMain { [weak self] in
                        // Recorded even when the page has stopped, as at Quit.
                        let size = item.state == .complete ? item.allocated : nil
                        switch result {
                        case .failure(is TrashOff):
                            environment.log("Didn't move “\(item.name)” to the Trash: Move to Trash was turned off.")
                            environment.recordTrash(item.name, path, size, false, SafeTrash.offReason)
                        case .success:
                            environment.log("Moved “\(item.name)” to the Trash.")
                            environment.recordTrash(item.name, path, size, true, nil)
                        case .failure(let refused as TrashRefused):
                            let reason = refused.check == .protected ? "it is a main folder" : "it changed since the scan"
                            environment.log("Didn't move “\(item.name)” to the Trash: \(reason).")
                            environment.recordTrash(item.name, path, size, false, reason)
                        case .failure(let error):
                            environment.log("Couldn't move “\(item.name)” to the Trash: \(error.localizedDescription)")
                            environment.recordTrash(item.name, path, size, false, error.localizedDescription)
                        }
                        self?.moveEnded(ticket)
                        guard let self, !self.stopped else { return }
                        switch result {
                        case .failure(is TrashOff):
                            self.view.showMessage("Move to Trash was turned off in Settings; nothing was moved.")
                        case .failure(let refused as TrashRefused):
                            self.view.showMessage(refused.check == .protected ? mainFolder : changed)
                        case .failure(let error):
                            self.view.showMessage("Couldn't move “\(item.name)” to the Trash: \(error.localizedDescription)")
                        case .success:
                            var note = "Moved “\(item.name)” to the Trash. To restore it, open the Trash in Finder and use Put Back."
                            let shown = self.scan?.generation == generation ? self.scan : nil
                            if !(shown.flatMap { scan in scan.parent(of: id).map { scan.rescan($0) } } ?? false) {
                                note += " Rescan its folder to update the sizes."
                            }
                            self.view.showMessage(note)
                            self.stateVersion &+= 1
                            self.render()
                        }
                    }
                }
            }
        }
    }

    /// Reads the item at `path` in the background; on the main thread, goes on
    /// only if this is still the latest action and it is the same item.
    private func check(_ path: String, is item: DiskNodeSummary, token: UInt64, then: @escaping (_ dataless: Bool) -> Void) {
        let environment = self.environment
        environment.inBackground { [weak self] in
            let now = try? environment.listing.entry(at: path)
            environment.onMain { [weak self] in
                guard let self, !self.stopped, token == self.actionToken else { return }
                guard let now, now.identity == item.identity else {
                    return self.view.showMessage("This item changed since the scan. Rescan its folder first.")
                }
                then(now.dataless)
            }
        }
    }

    // MARK: - What the page shows

    private func isOpenFolder(_ id: DiskNodeID) -> Bool {
        guard let item = scan?.summary(id) else { return false }
        return Self.opens(item)
    }
    private static func opens(_ item: DiskNodeSummary) -> Bool {
        item.kind == .directory && (item.state == .complete || item.state == .incomplete)
    }
    /// The deepest selected folder, for rescanning and the largest-files list.
    private var selectedFolder: DiskNodeID? {
        selection.last { scan?.summary($0)?.kind == .directory }
    }

    /// What the page needs from the main thread to be prepared elsewhere.
    private struct Inputs {
        let scan: DiskScan?
        let selection: [DiskNodeID]
        let largestSelection: DiskNodeID?
        let showLargest: Bool
        let scopeFailure: DiskListingFailure?
        let scanned: DiskScopeChoice?
        let chosen: DiskScopeChoice
        let choices: [DiskScopeChoice]
        let storage: ByteUnit
    }
    private struct Prepared {
        let model: DiskPageModel
        let selection: [DiskNodeID]
        let largestSelection: DiskNodeID?
        let scanning: Bool
    }

    /// Captures the state on the main thread, prepares the page in the
    /// background (queries can be large) and draws it back on the main thread.
    /// One preparation runs at a time; asks meanwhile become one more. A page
    /// prepared before a change is dropped; a display tick never drops one.
    /// A hidden page isn't prepared.
    private func render() {
        guard !stopped, attached else { return }
        view.showAccessNote(accessMissing ? accessNote() : nil)
        choices = [.home, .startupDisk] + environment.externalVolumes().map(DiskScopeChoice.volume)
        if case .folder = chosen, !choices.contains(chosen) { choices.append(chosen) }
        if !choices.contains(chosen) { chosen = .home }
        updateTicker(scanning: scan?.progress.state == .scanning)
        guard !preparing else { prepareAgain = true; return }
        preparing = true
        let inputs = Inputs(scan: scan, selection: selection, largestSelection: largestSelection, showLargest: showLargest,
                            scopeFailure: scopeFailure, scanned: scanned, chosen: chosen, choices: choices,
                            storage: storageUnit)
        let version = stateVersion
        let environment = self.environment
        environment.inBackground { [weak self] in
            let prepared = Self.prepare(inputs, environment: environment)
            environment.onMain { [weak self] in self?.draw(prepared, version: version) }
        }
    }

    private func draw(_ prepared: Prepared, version: UInt64) {
        preparing = false
        guard !stopped, attached else { prepareAgain = false; return }
        if version == stateVersion {
            selection = prepared.selection
            largestSelection = prepared.largestSelection
            shown = prepared.model
            view.render(prepared.model)
            updateTicker(scanning: prepared.scanning)
            if let focus = pendingFocus, focus.version <= version {
                pendingFocus = nil
                view.focusColumn(focus.column)
            }
        }
        if prepareAgain || version != stateVersion {
            prepareAgain = false
            render()
        }
    }

    private func updateTicker(scanning: Bool) {
        if attached && scanning {
            if stopTicker == nil { stopTicker = environment.startTicker(0.5) { [weak self] in self?.render() } }
        } else {
            stopTicker?(); stopTicker = nil
        }
    }

    /// Builds the whole page from captured inputs; runs off the main thread.
    private static func prepare(_ inputs: Inputs, environment: DiskEnvironment) -> Prepared {
        let scan = inputs.scan
        let progress = scan?.progress
        let scanning = progress?.state == .scanning
        // Keep only selections that still exist and still sit in their column;
        // each folder's children are queried once and reused for its column.
        var columns: [DiskColumnModel] = []
        var kept: [DiskNodeID] = []
        if let scan {
            var folder: DiskNodeID? = scan.root
            while let current = folder {
                let items = scan.children(of: current)
                let position = columns.count
                var selected: DiskNodeID?
                folder = nil
                if position < inputs.selection.count, let item = items.first(where: { $0.id == inputs.selection[position] }) {
                    selected = item.id
                    kept.append(item.id)
                    if opens(item) { folder = item.id }
                }
                columns.append(DiskColumnModel(rows: DiskText.column(items, scanning: scanning, unit: inputs.storage), selected: selected))
                if selected == nil { break }
            }
        }
        let deepestFolder = kept.last { scan?.summary($0)?.kind == .directory }
        // The scope, then each selected folder whose column is open.
        var path: [DiskCrumb] = []
        if let scan {
            let scope = inputs.scanned.map { DiskCrumb(name: $0.title, symbol: $0.symbol) }
                ?? DiskCrumb(name: scan.summary(scan.root)?.name ?? "", symbol: "folder")
            path = [scope] + kept.prefix(columns.count - 1).map { DiskCrumb(name: scan.summary($0)?.name ?? "", symbol: "folder") }
        }
        var largest: [DiskRowModel] = []
        var largestSelection = inputs.largestSelection
        if inputs.showLargest, let scan {
            largest = scan.largestFiles(under: deepestFolder ?? scan.root, limit: 50).map { item in
                DiskText.largest(item, folder: ((scan.path(of: item.id) ?? "") as NSString).deletingLastPathComponent,
                                 unit: inputs.storage)
            }
        }
        if let id = largestSelection, scan?.summary(id) == nil { largestSelection = nil }
        // While the list is shown, only an item in it can be selected.
        if inputs.showLargest, let id = largestSelection, !largest.contains(where: { $0.id == id }) { largestSelection = nil }
        let rescannable = !scanning && deepestFolder != nil && (progress?.state == .finished || progress?.state == .stopped)
        let described = inputs.showLargest ? largestSelection : kept.last
        let canAct = described.flatMap { scan?.summary($0) } != nil
        let canTrash = canAct && !scanning
        var result: String?
        if let scanned = inputs.scanned, scanned != inputs.chosen, scan != nil || inputs.scopeFailure != nil {
            result = "Showing the last scan of \(scanned.title). Press Scan to scan \(inputs.chosen.title)."
        }
        let model = DiskPageModel(
            scopes: inputs.choices.map(\.title), chosen: inputs.choices.firstIndex(of: inputs.chosen) ?? 0,
            scanning: scanning, canRescan: rescannable, canAct: canAct, canTrash: canTrash, showLargest: inputs.showLargest,
            status: status(progress, failure: inputs.scopeFailure), result: result,
            volumeNote: volumeNote(scan, progress, scanned: inputs.scanned, environment: environment, unit: inputs.storage),
            columns: columns, largest: largest, largestSelected: largestSelection,
            selection: describe(described, in: scan, scanning: scanning, unit: inputs.storage), path: path)
        return Prepared(model: model, selection: kept, largestSelection: largestSelection, scanning: scanning)
    }

    private static func status(_ progress: DiskScanProgress?, failure: DiskListingFailure?) -> String {
        if let failure { return DiskText.failure(failure) }
        guard let progress else { return "Choose what to scan, then press Scan." }
        let counts = "\(DiskText.count(progress.files, "file")) · \(DiskText.count(progress.folders, "folder"))"
            + (progress.unreadable > 0 ? " · \(DiskText.number(progress.unreadable)) unreadable" : "")
        let time = DiskText.elapsed(progress.elapsed)
        switch progress.state {
        case .scanning: return "Scanning… \(counts) · \(time)"
        case .finished: return "Done in \(time) · \(counts)"
        case .stopped: return "Stopped after \(time) · incomplete result · \(counts)"
        case .disconnected: return "The disk was disconnected · this result is out of date"
        case .failed(let failure): return DiskText.failure(failure)
        }
    }

    /// Only a finished scan of a whole disk is compared with what macOS reports.
    private static func volumeNote(_ scan: DiskScan?, _ progress: DiskScanProgress?, scanned: DiskScopeChoice?,
                                   environment: DiskEnvironment, unit: ByteUnit) -> String? {
        guard progress?.state == .finished, let scan, let disk = scanned?.wholeDisk,
              let usage = environment.volumeUsage(disk), let counted = scan.summary(scan.root)?.allocated else { return nil }
        let used = usage.total - usage.available
        let size = { DiskText.size($0, unit: unit) }
        let start = "macOS reports \(size(used)) used on this disk. This scan counted \(size(counted))"
        guard used > counted else { return start + "." }
        return start + "; the other \(size(used - counted)) isn't counted here (system files, snapshots, other users, hidden or unreadable items) and isn't something you can delete."
    }

    private static func describe(_ id: DiskNodeID?, in scan: DiskScan?, scanning: Bool, unit: ByteUnit) -> String {
        guard let scan, let id, let item = scan.summary(id), let path = scan.path(of: id) else { return "" }
        return "\(path) — \(DiskText.detail(item, scanning: scanning, unit: unit))"
    }
}

/// Requests from the Disk page's controls.
enum DiskPageRequest: Equatable {
    case choose(Int)
    case scanOrStop
    /// The note's Allow access (1.1.1 T1).
    case allowAccess
    case rescan
    case showLargest(Bool)
    case select(column: Int, id: DiskNodeID?)
    case selectLargest(DiskNodeID?)
    case moveRight(column: Int)
    case moveLeft(column: Int)
    /// The path bar: make the folder at this level current; 0 is the scanned scope.
    case goTo(level: Int)
    case reveal, copyPath, open, quickLook, moveToTrash
}

/// The words the Disk page uses for sizes, counts and states.
enum DiskText {
    /// One formatter per storage choice; decimal (like Finder) unless the owner chose binary.
    private static let bytes: [ByteUnit: ByteCountFormatter] = Dictionary(uniqueKeysWithValues: ByteUnit.allCases.map { unit in
        let formatter = ByteCountFormatter()
        formatter.countStyle = unit.countStyle
        formatter.allowsNonnumericFormatting = false
        return (unit, formatter)
    })
    private static let numbers: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter
    }()
    static func size(_ value: UInt64, unit: ByteUnit = .decimal) -> String {
        bytes[unit]!.string(fromByteCount: Int64(clamping: value))
    }
    static func number(_ value: Int) -> String { numbers.string(from: NSNumber(value: value)) ?? "\(value)" }
    static func count(_ value: Int, _ noun: String) -> String { "\(number(value)) \(noun)\(value == 1 ? "" : "s")" }
    static func elapsed(_ seconds: Double) -> String {
        let shown = max(0, seconds)
        guard shown >= 60 else { return String(format: "%.1f s", shown) }
        let whole = Int(shown)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
    static func failure(_ failure: DiskListingFailure) -> String {
        switch failure {
        case .denied: return "Can't read this location. Allow access in System Settings › Privacy & Security, or choose another folder."
        case .missing, .changed: return "This location is no longer available."
        case .cloudOnly: return "This location is in iCloud and not downloaded, so it wasn't scanned."
        case .failed: return "Couldn't read this location."
        }
    }
    private static func items(_ item: DiskNodeSummary) -> Int { item.files + item.folders }

    /// One row: what is shown and what VoiceOver reads.
    /// An incomplete folder is still being read while scanning; after it, part of it is unknown.
    private static func unfinished(_ scanning: Bool) -> String { scanning ? " so far" : ", part unknown" }

    static func row(_ item: DiskNodeSummary, of total: UInt64, scanning: Bool = false, unit: ByteUnit = .decimal) -> DiskRowModel {
        let size = { Self.size($0, unit: unit) }
        let share = total > 0 ? Double(item.allocated) / Double(total) : 0
        let percent = Int((share * 100).rounded())
        let detail: String
        switch item.state {
        case .unreadable: detail = "unknown size, can't be read"
        case .cloudOnly where item.kind == .directory: detail = "unknown size, in iCloud and not downloaded"
        case .cloudOnly: detail = "\(size(item.logical)) in iCloud, not downloaded"
        case .otherVolume: detail = "on another disk, not scanned"
        case .counted: detail = "counted elsewhere"
        case .notScanned: detail = "not scanned"
        case .complete where item.kind == .directory:
            detail = "\(size(item.allocated)) (\(percent)%), \(count(items(item), "item"))"
        case .incomplete:
            detail = "at least \(size(item.allocated)) (\(percent)%), \(count(items(item), "item"))\(unfinished(scanning))"
        case .complete:
            detail = "\(size(item.allocated)) (\(percent)%)"
        }
        let known = [.complete, .incomplete].contains(item.state)
        return DiskRowModel(id: item.id, name: item.name, detail: detail, fraction: known ? share : 0,
                            folder: item.kind == .directory, known: known)
    }
    /// A column's rows. Shares are of the rows shown, read together, so a total
    /// read a moment earlier can never make a share exceed the whole.
    static func column(_ items: [DiskNodeSummary], scanning: Bool = false, unit: ByteUnit = .decimal) -> [DiskRowModel] {
        let total = items.filter { [.complete, .incomplete].contains($0.state) }.reduce(UInt64(0)) { $0 &+ $1.allocated }
        return items.map { row($0, of: total, scanning: scanning, unit: unit) }
    }
    /// A largest-files row: its size, or what is known instead, and its folder.
    static func largest(_ item: DiskNodeSummary, folder: String, unit: ByteUnit = .decimal) -> DiskRowModel {
        let known = item.state == .complete || item.state == .incomplete
        let what = known ? size(item.allocated, unit: unit) : row(item, of: 0, unit: unit).detail
        return DiskRowModel(id: item.id, name: item.name, detail: "\(what), \(folder)", fraction: 0, folder: false, known: known)
    }
    /// The selected item's sizes, count and path, below the columns.
    static func detail(_ item: DiskNodeSummary, scanning: Bool = false, unit: ByteUnit = .decimal) -> String {
        switch item.state {
        case .complete, .incomplete:
            let sizes = "\(size(item.allocated, unit: unit)) on disk, \(size(item.logical, unit: unit)) in size"
            guard item.kind == .directory else { return sizes }
            return sizes + ", \(count(items(item), "item"))" + (item.state == .incomplete ? unfinished(scanning) : "")
        default:
            return row(item, of: 0, unit: unit).detail
        }
    }
}

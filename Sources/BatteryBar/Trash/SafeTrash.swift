import AppKit
import DiskScanCore

/// One item moved to the Trash (or refused), kept for 30 days.
struct TrashLogEntry: Codable, Equatable {
    var at: Date
    var name: String
    var path: String
    var size: UInt64?
    var moved: Bool
    /// Why it wasn't moved.
    var reason: String?
}

/// The Allow Move to Trash switch and the log, saved on this Mac.
struct TrashState: Codable, Equatable {
    static let currentVersion = 1
    var version = TrashState.currentVersion
    var allowed = false
    var log: [TrashLogEntry] = []
}

protocol TrashPersistence {
    /// nil when nothing was saved yet.
    func load() throws -> Data?
    func save(_ data: Data) throws
}

/// ~/Library/Application Support/Haris/trash.json, on this Mac only.
struct TrashFile: TrashPersistence {
    let url: URL
    static var live: TrashFile {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return TrashFile(url: base.appendingPathComponent("Haris", isDirectory: true).appendingPathComponent("trash.json"))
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

/// One item to move, as it was measured.
struct TrashCandidate: Equatable {
    let path: String
    let name: String
    let identity: FileIdentity
    /// The known size; only part of it when `exactSize` is false.
    let size: UInt64?
    var exactSize = true
}

enum TrashOutcome: Equatable {
    case moved
    /// Refused before moving, with the reason.
    case refused(String)
    /// macOS didn't move it.
    case failed(String)
    /// Called off at Quit before it started.
    case notStarted
}

struct TrashResult: Equatable {
    let candidate: TrashCandidate
    let outcome: TrashOutcome
}

/// What moving to the Trash touches outside the app, injected so tests never
/// touch the owner's files or Trash.
struct TrashEnvironment {
    var listing: DiskListing
    var homePath: () -> String
    /// Folders whose apps may be moved, as the Apps page lists them.
    var appFolders: () -> [String]
    /// Moves one item to the macOS Trash (never deletes); throws why it couldn't.
    var moveToTrash: (String) throws -> Void
    var showTrash: () -> Void
    var now: () -> Date
    var inBackground: (@escaping () -> Void) -> Void = { $0() }
    var onMain: (@escaping () -> Void) -> Void = { $0() }

    static func live() -> TrashEnvironment {
        let home = NSHomeDirectory()
        return TrashEnvironment(
            listing: PosixDiskListing(policy: .system), homePath: { home },
            appFolders: { ["/Applications", home + "/Applications"] },
            moveToTrash: { try FileManager.default.trashItem(at: URL(fileURLWithPath: $0), resultingItemURL: nil) },
            showTrash: { NSWorkspace.shared.open(URL(fileURLWithPath: home + "/.Trash", isDirectory: true)) },
            now: Date.init,
            inBackground: { work in TrashEnvironment.queue.async(execute: work) },
            onMain: { work in DispatchQueue.main.async(execute: work) })
    }
    /// One move at a time, in order.
    private static let queue = DispatchQueue(label: "Haris trash", qos: .userInitiated)
}

/// The app's one way to move things to the Trash: off until the owner allows
/// it, only items inside the home Library or an app's own bundle, each checked
/// again right before it moves, never a permanent delete, and every outcome
/// logged for 30 days. Main thread only, except the moves themselves.
final class SafeTrash {
    static let keptDays = 30
    static let offReason = "Move to Trash is off in Settings"

    private(set) var state = TrashState()
    /// Saved by a newer version, or the file couldn't be read: shown, never changed.
    private(set) var readOnly = false
    var allowed: Bool { state.allowed && !readOnly }
    var isMoving: Bool { batch != nil }

    /// The switch as the background moves see it: read right before each item moves.
    final class Gate {
        private let lock = NSLock()
        private var open = false
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
        fileprivate func set(_ value: Bool) { lock.lock(); open = value; lock.unlock() }
    }
    let gate = Gate()

    private let environment: TrashEnvironment
    private let persistence: TrashPersistence
    private var opened = false
    private var stopped = false
    private var observers: [UInt64: () -> Void] = [:]
    private var nextObserver: UInt64 = 0

    /// The moves under way: Quit calls off items not started and waits for the one moving.
    private final class Batch {
        private let lock = NSLock()
        private var cancelled = false, started = false
        /// Claims the next item; false once Quit called the rest off.
        func begin() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            started = true
            return true
        }
        /// Calls off the items not started; true when an item has started,
        /// so its outcome must be saved before Quit goes on.
        func cancel() -> Bool {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            return started
        }
    }
    private var batch: Batch?
    private var waiters: [() -> Void] = []

    init(environment: TrashEnvironment, persistence: TrashPersistence) {
        self.environment = environment
        self.persistence = persistence
    }

    @discardableResult func observe(_ handler: @escaping () -> Void) -> UInt64 {
        nextObserver &+= 1
        observers[nextObserver] = handler
        return nextObserver
    }
    func removeObserver(_ token: UInt64) { observers.removeValue(forKey: token) }
    private func changed() {
        for handler in Array(observers.values) { handler() }
    }

    /// Loads the saved switch and log.
    func open() {
        guard !opened else { return }
        opened = true
        struct Version: Decodable { let version: Int }
        let data: Data?
        do { data = try persistence.load() } catch { readOnly = true; return }
        guard let data else { return }
        guard let saved = try? JSONDecoder().decode(Version.self, from: data),
              let decoded = try? JSONDecoder().decode(TrashState.self, from: data) else { readOnly = true; return }
        readOnly = saved.version > TrashState.currentVersion
        state = decoded
        state.log = pruned(state.log)
        gate.set(allowed)
        changed()
    }

    private func pruned(_ log: [TrashLogEntry]) -> [TrashLogEntry] {
        let cutoff = environment.now().addingTimeInterval(-Double(Self.keptDays) * 86_400)
        return log.filter { $0.at >= cutoff }
    }

    private func save(_ next: TrashState) throws {
        guard !readOnly else { throw CocoaError(.fileWriteNoPermission) }
        try persistence.save(try JSONEncoder().encode(next))
    }

    func setAllowed(_ on: Bool) throws {
        guard !readOnly, !stopped else { throw CocoaError(.fileWriteNoPermission) }
        var next = state
        next.allowed = on
        try save(next)
        state = next
        gate.set(allowed)
        changed()
    }

    /// Adds an outcome from a page that moves items itself (the Disk page).
    func record(name: String, path: String, size: UInt64?, moved: Bool, reason: String?) {
        append([TrashLogEntry(at: environment.now(), name: name, path: path, size: size, moved: moved, reason: reason)])
    }

    private func append(_ entries: [TrashLogEntry]) {
        guard !readOnly, !entries.isEmpty else { return }
        var next = state
        next.log = pruned(next.log + entries)
        state = next
        // A log that can't be saved is still shown until BatteryBar quits.
        try? save(next)
        changed()
    }

    func showTrash() { environment.showTrash() }

    /// Moves the items one at a time; each is checked first. `stopIf` is asked
    /// in the background before each item; a reason refuses that item and the
    /// rest. `done` gets every outcome on the main thread.
    func move(_ items: [TrashCandidate], stopIf: (() -> String?)? = nil, done: @escaping ([TrashResult]) -> Void) {
        guard allowed, !stopped else { return done(items.map { TrashResult(candidate: $0, outcome: .refused(Self.offReason)) }) }
        guard batch == nil else {
            return done(items.map { TrashResult(candidate: $0, outcome: .refused("another move to the Trash is still running")) })
        }
        let batch = Batch(), environment = self.environment, gate = self.gate
        self.batch = batch
        environment.inBackground { [weak self] in
            var results: [TrashResult] = []
            // The first stop reason holds for every later item.
            var stopped: String?
            for item in items {
                guard batch.begin() else {
                    results.append(TrashResult(candidate: item, outcome: .notStarted)); continue
                }
                let outcome: TrashOutcome
                if !gate.isOpen {
                    // Turned off in Settings after the review.
                    outcome = .refused(Self.offReason)
                } else if let reason = stopped ?? stopIf?() {
                    stopped = reason
                    outcome = .refused(reason)
                } else if let reason = Self.refusal(item, environment) {
                    outcome = .refused(reason)
                } else {
                    do { try environment.moveToTrash(item.path); outcome = .moved }
                    catch { outcome = .failed(error.localizedDescription) }
                }
                results.append(TrashResult(candidate: item, outcome: outcome))
            }
            environment.onMain { [weak self] in
                self?.finish(batch, results)
                done(results)
            }
        }
    }

    private func finish(_ finished: Batch, _ results: [TrashResult]) {
        append(results.map { result in
            let reason: String?
            switch result.outcome {
            case .moved: reason = nil
            case .refused(let why), .failed(let why): reason = why
            case .notStarted: reason = "Haris quit before it was moved"
            }
            // A part size is never logged as the whole.
            return TrashLogEntry(at: environment.now(), name: result.candidate.name, path: result.candidate.path,
                                 size: result.candidate.exactSize ? result.candidate.size : nil,
                                 moved: result.outcome == .moved, reason: reason)
        })
        guard batch === finished else { return }
        batch = nil
        let waiting = waiters
        waiters = []
        waiting.forEach { $0() }
    }

    /// Calls `done` once nothing is moving: items not started are called off,
    /// the one moving is waited for.
    func whenMovesEnd(_ done: @escaping () -> Void) {
        guard let batch, batch.cancel() else { return done() }
        waiters.append(done)
    }

    func shutdown() {
        guard !stopped else { return }
        stopped = true
        gate.set(false)
        _ = batch?.cancel()
        observers.removeAll()
    }

    /// The home folder's own folders: never moved, though what is inside some of them may be.
    private static let mainFolders = ["desktop", "documents", "downloads", "library", "movies", "music",
                                      "pictures", "public", "applications", ".trash"]

    /// Why an item may not move, or nil when it may: it must still be the
    /// item measured, and either inside a folder of the home Library or an
    /// app's own bundle in an apps folder (or one plain folder below it).
    /// Off the main thread. A file system can still change between this check
    /// and the move; the two are not one atomic step.
    static func refusal(_ item: TrashCandidate, _ environment: TrashEnvironment) -> String? {
        let listing = environment.listing
        func canonical(_ path: String) -> String { ((try? listing.canonicalPath(path)) ?? path).lowercased() }
        let home = canonical(environment.homePath())
        let path = canonical(item.path)
        if path == home || mainFolders.contains(where: { path == home + "/" + $0 }) { return "it is one of your main folders" }
        if path.hasPrefix(home + "/.trash/") { return "it is already in the Trash" }
        let library = home + "/library/"
        let parent = (path as NSString).deletingLastPathComponent
        let appFolders = environment.appFolders().map(canonical)
        // Directly in an apps folder, or one plain folder (not another app) below it.
        let isApp = path.hasSuffix(".app") && appFolders.contains {
            parent == $0 || (!parent.hasSuffix(".app") && (parent as NSString).deletingLastPathComponent == $0)
        }
        if path.hasPrefix(library) {
            if !path.dropFirst(library.count).contains("/") { return "it is one of your main folders" }
        } else if !isApp {
            return "it isn't in your Library or an apps folder"
        }
        guard let now = try? listing.entry(at: item.path), now.identity == item.identity else {
            return "it changed since it was measured"
        }
        return nil
    }
}

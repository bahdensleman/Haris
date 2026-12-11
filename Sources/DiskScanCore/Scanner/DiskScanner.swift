import Foundation

/// Starts scans. Starting a new scan stops the current one; each scan is its
/// own object, so older work can never change a newer result.
public final class DiskScanner {
    /// Measured on /System/Library: four workers beat eight (the file system, not the CPU, is the limit).
    public static var defaultWorkers: Int { min(4, max(2, ProcessInfo.processInfo.activeProcessorCount)) }
    /// The latest scan, held weakly: whoever shows it decides how long it is kept.
    public private(set) weak var current: DiskScan?
    private let listing: DiskListing
    private let workers: Int
    private let clock: () -> Double
    private var generation: UInt64 = 0
    /// How urgently the scan's workers run: the Disk page's own scans are
    /// `.userInitiated`; a refresh nobody waits for runs lower.
    public let qualityOfService: QualityOfService

    public init(listing: DiskListing, workers: Int = DiskScanner.defaultWorkers,
                clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
                qualityOfService: QualityOfService = .userInitiated) {
        self.listing = listing; self.workers = max(1, workers); self.clock = clock
        self.qualityOfService = qualityOfService
    }

    /// `whenRead` is called once, on a worker thread, when the whole scope has
    /// been read, with the scope's own items, largest first, as they were at that
    /// moment; never after Stop, a disconnect, a failure or a rescan.
    /// `whenFailed` is called once, on a worker thread, when the scope's own
    /// folder turns out unreadable after `start` returned; a scope that can't
    /// even be looked up has already failed when `start` returns.
    @discardableResult public func start(_ scope: DiskScope, whenRead: ((DiskScan, [DiskNodeSummary]) -> Void)? = nil,
                                         whenFailed: ((DiskScan) -> Void)? = nil) -> DiskScan {
        current?.stop()
        generation &+= 1
        let scan = DiskScan(generation: generation, scope: scope, listing: listing, workers: workers, clock: clock,
                            quality: qualityOfService)
        scan.whenRead = whenRead
        scan.whenFailed = whenFailed
        current = scan
        scan.begin()
        return scan
    }
}

/// One scan of one scope: its tree, totals, progress and queries.
///
/// Worker threads read folders outside the lock and merge each result under it
/// in bounded steps, so Stop and queries never wait behind a huge folder. Each
/// reading belongs to a run; Stop, disconnect and rescans start a new run, and a
/// reading from an older run is refused, so a stopped, superseded or
/// disconnected scan never changes again.
public final class DiskScan {
    private enum Own: UInt8 { case complete, pending, unreadable, cloudOnly, otherVolume, counted, notScanned }
    private struct Node {
        var name: String
        var parent: Int32
        var kind: DiskEntryKind
        var own: Own
        var identity: FileIdentity
        var links: UInt32
        /// The item's own sizes as the file system reports them.
        var entryAllocated: UInt64
        var entryLogical: UInt64
        /// What this item itself adds to totals (zero when it is counted elsewhere).
        var ownAllocated: UInt64
        var ownLogical: UInt64
        /// Totals for the item and everything inside it that was read.
        var allocated: UInt64
        var logical: UInt64
        var files: Int32 = 0
        var folders: Int32 = 0
        var unreadableInside: Int32 = 0
        /// Folders inside that are unknown or not yet read.
        var unknownInside: Int32 = 0
        var children: [Int32] = []
        var detached = false
        var version: UInt32 = 0
    }
    private struct Work { let node: Int32; let version: UInt32; let path: String; let identity: FileIdentity; let run: UInt64 }
    private struct Delta {
        var allocated: UInt64 = 0, logical: UInt64 = 0
        var files: Int32 = 0, folders: Int32 = 0, unreadable: Int32 = 0, unknown: Int32 = 0
    }

    public let generation: UInt64
    public let scope: DiskScope
    public var root: DiskNodeID { DiskNodeID(index: 0, version: 0, scan: generation) }
    /// Entries merged per step; the lock is released between steps so Stop and queries never wait long.
    static let mergeChunk = 512
    /// Items handled per lock hold by queries.
    var queryChunk = 20_000
    /// Called between query steps, outside the lock; tests use it to act mid-query.
    var afterQueryChunk: (() -> Void)?
    /// Called between merge steps, outside the lock; tests use it to act mid-folder.
    var afterMergeChunk: (() -> Void)?
    /// Node slots held, live or reusable; tests check repeated rescans don't grow it.
    var storedNodes: Int { condition.lock(); defer { condition.unlock() }; return nodes.count }

    private let listing: DiskListing
    private let workerCount: Int
    private let clock: () -> Double
    private let condition = NSCondition()
    private var nodes: [Node] = []
    private var freeSlots: [Int32] = []
    private var queue: [Work] = []
    private var queueHead = 0
    /// Readings in progress for the current run only.
    private var active = 0
    private var run: UInt64 = 0
    private var state = DiskScanState.scanning
    /// Called once when the first run reads the whole scope. Cleared when it is called and by Stop or
    /// a disconnect, so a rescan (only after one of those) never calls it.
    fileprivate var whenRead: ((DiskScan, [DiskNodeSummary]) -> Void)?
    /// Called once if the first run can't read the scope's own folder; cleared like `whenRead`.
    fileprivate var whenFailed: ((DiskScan) -> Void)?
    private var started: Double = 0
    private var ended: Double?
    private var files = 0, folders = 0, unreadable = 0
    private var pending: Set<Int32> = []
    /// Hard-linked files: which name counts each one, and every name it has.
    private var owners: [FileIdentity: Int32] = [:]
    private var aliases: [FileIdentity: [Int32]] = [:]
    /// Folders already entered, so one reached twice is entered once.
    private var enteredFolders: Set<FileIdentity> = []
    /// The scope itself has been read once; until then a failure fails the scan.
    private var rootRead = false
    /// Changes whenever items are removed (a rescan); queries that span it start over.
    private var structure: UInt64 = 0
    /// `structure` when the whole scope was first read; nil before.
    private var readRevision: UInt64?
    /// Queries that keep meeting rescans give up after this many tries.
    private static let queryAttempts = 8

    /// Worker threads that have not returned yet; for tests (SC-007).
    var runningWorkers: Int { condition.lock(); defer { condition.unlock() }; return liveWorkers }
    private var liveWorkers = 0
    /// When the last worker returned (DispatchTime uptime nanoseconds); for tests (SC-007).
    var workersEnded: UInt64? { condition.lock(); defer { condition.unlock() }; return lastWorkerEnded }
    private var lastWorkerEnded: UInt64?

    init(generation: UInt64, scope: DiskScope, listing: DiskListing, workers: Int, clock: @escaping () -> Double,
         quality: QualityOfService = .userInitiated) {
        self.generation = generation; self.scope = scope; self.listing = listing
        self.workerCount = workers; self.clock = clock; self.quality = quality
    }
    /// The priority of every worker this scan starts, rescans included.
    private let quality: QualityOfService

    func begin() {
        let name = scope.root == "/" ? "/" : (scope.root.split(separator: "/").last.map(String.init) ?? scope.root)
        let found = Result { try listing.entry(at: scope.root) }
        condition.lock()
        started = clock()
        let identity = (try? found.get())?.identity ?? FileIdentity(device: 0, inode: 0)
        nodes = [Node(name: name, parent: -1, kind: .directory, own: .pending, identity: identity, links: 2,
                      entryAllocated: 0, entryLogical: 0, ownAllocated: 0, ownLogical: 0, allocated: 0, logical: 0)]
        if case .failure(let error) = found {
            state = .failed(error as? DiskListingFailure ?? .failed(-1))
            nodes[0].own = .unreadable
            ended = started
            condition.broadcast()
            condition.unlock()
            return
        }
        enteredFolders = [identity]
        pending = [0]
        condition.unlock()
        launch(0, path: scope.root)
    }

    // MARK: - Progress and queries

    public var progress: DiskScanProgress {
        condition.lock(); defer { condition.unlock() }
        return DiskScanProgress(state: state, files: files, folders: folders, unreadable: unreadable,
                                elapsed: (ended ?? clock()) - started)
    }
    /// Whether nothing was rescanned since the whole scope was first read, so
    /// queries now agree with the items `whenRead` was given.
    public func unchangedSinceRead() -> Bool {
        condition.lock(); defer { condition.unlock() }
        return readRevision == structure
    }
    public func summary(_ id: DiskNodeID) -> DiskNodeSummary? {
        condition.lock(); defer { condition.unlock() }
        return live(id).map(summary(at:))
    }
    /// Largest first; equal sizes by name. Built `queryChunk` items per lock hold
    /// and sorted outside the lock; a rescan in between starts it over. Items
    /// added while it runs may be missed until the next query.
    public func children(of id: DiskNodeID) -> [DiskNodeSummary] {
        for _ in 0..<Self.queryAttempts {
            condition.lock()
            guard let index = live(id) else { condition.unlock(); return [] }
            let ids = nodes[Int(index)].children, revision = structure
            var found: [DiskNodeSummary] = []
            found.reserveCapacity(ids.count)
            var position = 0, intact = true
            while position < ids.count {
                let end = min(ids.count, position + max(1, queryChunk))
                for i in position..<end { found.append(summary(at: ids[i])) }
                position = end
                if position < ids.count && !pause(keeping: revision) { intact = false; break }
            }
            condition.unlock()
            if intact { return found.sorted(by: Self.largestFirst) }
        }
        return []
    }
    /// The largest files (not folders) anywhere inside a folder, walked
    /// `queryChunk` items per lock hold; a rescan in between starts it over.
    public func largestFiles(under id: DiskNodeID, limit: Int) -> [DiskNodeSummary] {
        guard limit > 0 else { return [] }
        for _ in 0..<Self.queryAttempts {
            condition.lock()
            guard let start = live(id) else { condition.unlock(); return [] }
            let revision = structure
            var best: [DiskNodeSummary] = []
            func consider(_ index: Int32) {
                guard nodes[Int(index)].kind != .directory, nodes[Int(index)].own != .counted else { return }
                let item = summary(at: index)
                guard best.count < limit || Self.largestFirst(item, best[best.count - 1]) else { return }
                best.insert(item, at: best.firstIndex { Self.largestFirst(item, $0) } ?? best.count)
                if best.count > limit { best.removeLast() }
            }
            // Without a rescan nothing is removed and folders only grow, so positions stay valid.
            var stack: [(folder: Int32, next: Int)] = nodes[Int(start)].kind == .directory ? [(start, 0)] : []
            if stack.isEmpty { consider(start) }
            var handled = 0, intact = true
            while let top = stack.last {
                let kids = nodes[Int(top.folder)].children
                guard top.next < kids.count else { stack.removeLast(); continue }
                stack[stack.count - 1].next += 1
                let child = kids[top.next]
                if nodes[Int(child)].kind == .directory { stack.append((child, 0)) } else { consider(child) }
                handled += 1
                if handled % max(1, queryChunk) == 0 && !pause(keeping: revision) { intact = false; break }
            }
            condition.unlock()
            if intact { return best }
        }
        return []
    }
    /// Lets go of the lock between query steps. false when a rescan changed the
    /// tree meanwhile, so the query must start over. Runs with the lock held.
    private func pause(keeping revision: UInt64) -> Bool {
        condition.unlock()
        afterQueryChunk?()
        condition.lock()
        return structure == revision
    }
    /// The folder an item sits in; nil for the scope itself.
    public func parent(of id: DiskNodeID) -> DiskNodeID? {
        condition.lock(); defer { condition.unlock() }
        guard let index = live(id), nodes[Int(index)].parent >= 0 else { return nil }
        let parent = nodes[Int(index)].parent
        return DiskNodeID(index: parent, version: nodes[Int(parent)].version, scan: generation)
    }
    public func path(of id: DiskNodeID) -> String? {
        condition.lock(); defer { condition.unlock() }
        return live(id).map(pathLocked)
    }

    private static func join(_ parent: String, _ name: String) -> String { parent == "/" ? "/\(name)" : "\(parent)/\(name)" }
    private static func largestFirst(_ a: DiskNodeSummary, _ b: DiskNodeSummary) -> Bool {
        a.allocated != b.allocated ? a.allocated > b.allocated : a.name < b.name
    }
    private func live(_ id: DiskNodeID) -> Int32? {
        guard id.scan == generation, id.index >= 0, Int(id.index) < nodes.count else { return nil }
        let node = nodes[Int(id.index)]
        return node.detached || node.version != id.version ? nil : id.index
    }
    private func pathLocked(_ start: Int32) -> String {
        var names: [String] = []
        var index = start
        while index > 0 { names.append(nodes[Int(index)].name); index = nodes[Int(index)].parent }
        return names.reversed().reduce(scope.root) { Self.join($0, $1) }
    }
    private func summary(at index: Int32) -> DiskNodeSummary {
        let node = nodes[Int(index)]
        let shown: DiskNodeState
        switch node.own {
        case .unreadable: shown = .unreadable
        case .cloudOnly: shown = .cloudOnly
        case .otherVolume: shown = .otherVolume
        case .counted: shown = .counted
        case .notScanned: shown = .notScanned
        case .pending: shown = .incomplete
        case .complete: shown = node.unknownInside > 0 ? .incomplete : .complete
        }
        var summary = DiskNodeSummary(id: DiskNodeID(index: index, version: node.version, scan: generation), name: node.name,
                                      kind: node.kind, state: shown, allocated: node.allocated, logical: node.logical,
                                      files: Int(node.files), folders: Int(node.folders))
        summary.identity = node.identity
        return summary
    }

    // MARK: - Stopping

    public func stop() { end(.stopped) }
    /// The disk went away: stop and mark the result as no longer trustworthy.
    public func disconnect() { end(.disconnected) }

    private func end(_ final: DiskScanState) {
        condition.lock(); defer { condition.unlock() }
        if final == .disconnected, state != .disconnected, !isFailed {
            if state == .scanning { abandonPending() }
            state = .disconnected
            ended = ended ?? clock()
        } else if state == .scanning {
            abandonPending()
            state = final
            ended = clock()
        }
        whenRead = nil
        whenFailed = nil
        condition.broadcast()
    }
    private var isFailed: Bool { if case .failed = state { return true }; return false }
    /// Starts a new run: folders still waiting or being read become not scanned,
    /// and every reading of the old run is refused when it arrives.
    private func abandonPending() {
        newRun()
        for index in pending where !nodes[Int(index)].detached { nodes[Int(index)].own = .notScanned }
        pending.removeAll()
    }
    private func newRun() {
        run &+= 1
        active = 0
        queue.removeAll(); queueHead = 0
    }

    /// Waits until the scan is no longer scanning; for tests and shutdown.
    @discardableResult public func wait(timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock(); defer { condition.unlock() }
        while state == .scanning {
            if !condition.wait(until: deadline) { return state != .scanning }
        }
        return true
    }

    // MARK: - Rescanning one folder

    /// Read one folder again, replacing what was known about it. Only a folder
    /// that was read or tried, only while nothing is scanning, and only while
    /// the disk is still there.
    @discardableResult public func rescan(_ id: DiskNodeID) -> Bool {
        condition.lock()
        guard state == .finished || state == .stopped, let index = live(id) else { condition.unlock(); return false }
        let node = nodes[Int(index)]
        guard node.kind == .directory, [.complete, .unreadable, .notScanned].contains(node.own) else {
            condition.unlock(); return false
        }
        newRun()
        structure &+= 1
        // Take the folder's contents out of its own and every parent's totals.
        apply(Delta(allocated: node.allocated - node.ownAllocated, logical: node.logical - node.ownLogical,
                    files: node.files, folders: node.folders, unreadable: node.unreadableInside, unknown: node.unknownInside),
              negative: true, from: index, includingSelf: true)
        // The folder itself becomes "being read" again.
        let selfUnreadable: Int32 = node.own == .unreadable ? 1 : 0
        let selfUnknown: Int32 = node.own == .complete ? 1 : 0
        apply(Delta(unreadable: selfUnreadable, unknown: -selfUnknown), negative: true, from: index, includingSelf: false)
        files -= Int(node.files); folders -= Int(node.folders)
        unreadable -= Int(node.unreadableInside + selfUnreadable)
        release(childrenOf: index)
        nodes[Int(index)].own = .pending
        pending.insert(index)
        state = .scanning
        started = clock(); ended = nil
        let path = pathLocked(index)
        condition.unlock()
        launch(index, path: path)
        return true
    }

    /// Frees a folder's contents for reuse. A hard-linked file whose counted name
    /// goes away hands its size to a remaining name outside the folder.
    private func release(childrenOf index: Int32) {
        var gone: [Int32] = []
        var stack = nodes[Int(index)].children
        nodes[Int(index)].children = []
        while let child = stack.popLast() {
            gone.append(child)
            nodes[Int(child)].detached = true
            stack += nodes[Int(child)].children
        }
        for child in gone {
            let node = nodes[Int(child)]
            pending.remove(child)
            if node.kind == .directory, node.own != .counted, node.own != .otherVolume { enteredFolders.remove(node.identity) }
            if node.kind == .file, node.links > 1, var names = aliases[node.identity] {
                names.removeAll { $0 == child }
                aliases[node.identity] = names.isEmpty ? nil : names
                if owners[node.identity] == child {
                    owners.removeValue(forKey: node.identity)
                    if let heir = names.first(where: { !nodes[Int($0)].detached }) { promote(heir) }
                }
            }
        }
        for child in gone {
            nodes[Int(child)].version &+= 1
            nodes[Int(child)].name = ""
            nodes[Int(child)].children = []
            freeSlots.append(child)
        }
    }
    private func promote(_ index: Int32) {
        owners[nodes[Int(index)].identity] = index
        nodes[Int(index)].own = .complete
        let added = Delta(allocated: nodes[Int(index)].entryAllocated, logical: nodes[Int(index)].entryLogical)
        nodes[Int(index)].ownAllocated = added.allocated
        nodes[Int(index)].ownLogical = added.logical
        apply(added, negative: false, from: index, includingSelf: true)
    }
    /// Adds (or removes) a change to a node's parents, and to the node itself if asked.
    private func apply(_ delta: Delta, negative: Bool, from index: Int32, includingSelf: Bool) {
        var cursor = includingSelf ? index : nodes[Int(index)].parent
        while cursor >= 0 {
            let i = Int(cursor)
            if negative {
                nodes[i].allocated -= delta.allocated; nodes[i].logical -= delta.logical
                nodes[i].files -= delta.files; nodes[i].folders -= delta.folders
                nodes[i].unreadableInside -= delta.unreadable; nodes[i].unknownInside -= delta.unknown
            } else {
                nodes[i].allocated += delta.allocated; nodes[i].logical += delta.logical
                nodes[i].files += delta.files; nodes[i].folders += delta.folders
                nodes[i].unreadableInside += delta.unreadable; nodes[i].unknownInside += delta.unknown
            }
            cursor = nodes[i].parent
        }
    }

    // MARK: - Workers

    private func launch(_ index: Int32, path: String) {
        condition.lock()
        let node = nodes[Int(index)]
        queue.append(Work(node: index, version: node.version, path: path, identity: node.identity, run: run))
        let current = run
        liveWorkers += workerCount
        lastWorkerEnded = nil
        condition.unlock()
        for _ in 0..<workerCount {
            let thread = Thread { [self] in work(run: current) }
            thread.name = "Haris disk scan"
            thread.qualityOfService = quality
            thread.start()
        }
    }

    private func work(run myRun: UInt64) {
        while true {
            condition.lock()
            while state == .scanning && run == myRun && queueHead == queue.count && active > 0 { condition.wait() }
            guard state == .scanning, run == myRun, queueHead < queue.count else {
                liveWorkers -= 1
                if liveWorkers == 0 { lastWorkerEnded = DispatchTime.now().uptimeNanoseconds }
                condition.broadcast()
                condition.unlock()
                return
            }
            let item = queue[queueHead]
            queueHead += 1
            if queueHead > 4096 && queueHead * 2 > queue.count { queue.removeFirst(queueHead); queueHead = 0 }
            active += 1
            condition.unlock()

            let result = Result { try listing.children(of: item.path, expecting: item.identity) }

            condition.lock()
            var read: ((DiskScan, [DiskNodeSummary]) -> Void)?
            var items: [DiskNodeSummary] = []
            var failed: ((DiskScan) -> Void)?
            if current(item) {
                merge(result, item)
                if isFailed { failed = whenFailed; whenFailed = nil; whenRead = nil }
                // A run that ended during the merge already reset its count.
                if item.run == run {
                    active -= 1
                    if state == .scanning && queueHead == queue.count && active == 0 {
                        state = .finished; ended = clock()
                        if readRevision == nil { readRevision = structure }
                        read = whenRead; whenRead = nil
                        // Taken in the same lock hold, so no later rescan can change it.
                        if read != nil { items = nodes[0].children.map(summary(at:)).sorted(by: Self.largestFirst) }
                    }
                }
            }
            condition.broadcast()
            condition.unlock()
            read?(self, items)
            failed?(self)
        }
    }
    /// The reading still belongs to the running scan and its folder is still there.
    private func current(_ item: Work) -> Bool {
        let node = nodes[Int(item.node)]
        return state == .scanning && item.run == run && !node.detached && node.version == item.version
    }

    private func allocate(_ node: Node) -> Int32 {
        if let slot = freeSlots.popLast() {
            var reused = node
            reused.version = nodes[Int(slot)].version
            nodes[Int(slot)] = reused
            return slot
        }
        nodes.append(node)
        return Int32(nodes.count - 1)
    }

    /// Adds one folder's reading to the tree in steps of `mergeChunk` entries,
    /// releasing the lock between steps. Runs with the lock held.
    private func merge(_ result: Result<[DiskEntry], Error>, _ item: Work) {
        let index = item.node
        let entries: [DiskEntry]
        switch result {
        case .success(let read): entries = read
        case .failure(let error):
            let failure = error as? DiskListingFailure ?? .failed(-1)
            pending.remove(index)
            if index == 0 && !rootRead {
                state = .failed(failure)
                nodes[0].own = .unreadable
                ended = clock()
                return
            }
            nodes[Int(index)].own = failure == .cloudOnly ? .cloudOnly : .unreadable
            if failure != .cloudOnly {
                unreadable += 1
                apply(Delta(unreadable: 1), negative: false, from: index, includingSelf: false)
            }
            return
        }
        var start = 0
        while start < entries.count {
            let end = min(entries.count, start + Self.mergeChunk)
            mergeStep(entries[start..<end], item)
            start = end
            guard start < entries.count else { break }
            condition.unlock()
            afterMergeChunk?()
            condition.lock()
            guard current(item) else { return }
        }
        pending.remove(index)
        nodes[Int(index)].own = .complete
        if index == 0 { rootRead = true }
        apply(Delta(unknown: 1), negative: true, from: index, includingSelf: false)
    }

    /// One step of a folder's reading; totals reach the folder and its parents once per step.
    private func mergeStep(_ entries: ArraySlice<DiskEntry>, _ item: Work) {
        let index = item.node
        var total = Delta()
        for entry in entries {
            var own = Own.complete
            var counts = (entry.allocated, entry.logical)
            var enqueue: String?
            if !entry.readable {
                own = .unreadable
                counts = (0, 0)
            } else if entry.kind == .directory {
                let childPath = Self.join(item.path, entry.name)
                if scope.skips(childPath) { own = .counted; counts = (0, 0) }
                else if !scope.devices.contains(entry.identity.device) { own = .otherVolume; counts = (0, 0) }
                else if entry.dataless { own = .cloudOnly }
                else if !enteredFolders.insert(entry.identity).inserted { own = .counted; counts = (0, 0) }
                else { own = .pending; enqueue = childPath }
            } else if entry.dataless {
                own = .cloudOnly
            } else if entry.kind == .file && entry.links > 1 && owners[entry.identity] != nil {
                own = .counted; counts = (0, 0)
            }
            let child = allocate(Node(name: entry.name, parent: index, kind: entry.kind, own: own, identity: entry.identity,
                                      links: entry.links, entryAllocated: entry.allocated, entryLogical: entry.logical,
                                      ownAllocated: counts.0, ownLogical: counts.1, allocated: counts.0, logical: counts.1))
            nodes[Int(index)].children.append(child)
            if entry.kind == .file && entry.links > 1 && entry.readable && !entry.dataless {
                aliases[entry.identity, default: []].append(child)
                if own == .complete { owners[entry.identity] = child }
            }
            total.allocated += counts.0; total.logical += counts.1
            if entry.kind == .directory { folders += 1; total.folders += 1 } else { files += 1; total.files += 1 }
            switch own {
            case .unreadable:
                unreadable += 1; total.unreadable += 1; total.unknown += 1
            case .pending:
                total.unknown += 1
                pending.insert(child)
                queue.append(Work(node: child, version: nodes[Int(child)].version, path: enqueue!,
                                  identity: entry.identity, run: run))
            case .cloudOnly where entry.kind == .directory:
                total.unknown += 1
            default: break
            }
        }
        apply(total, negative: false, from: index, includingSelf: true)
    }
}

import Foundation
import BatteryBarPlatform
import DiskScanCore

/// How one scheduled refresh ended: done for now, or to be tried again soon.
enum DiskRefreshOutcome: Equatable { case finished, deferred }

/// Every native effect of the automatic refresh, injected so tests never read
/// the owner's disk, power state or scheduler.
struct DiskRefreshEnvironment {
    var listing: DiskListing
    var workers: Int
    var clock: () -> Double
    var homePath: () -> String
    /// Whether the Mac runs on its charger now.
    var onCharger: () -> Bool
    /// Runs the work about every `DiskAutoRefresh.interval` on the main thread,
    /// which reports how it ended; returns a function that stops the schedule.
    var schedule: (@escaping (@escaping (DiskRefreshOutcome) -> Void) -> Void) -> (() -> Void)
    var onMain: (@escaping () -> Void) -> Void = { $0() }
    /// Where the finished scan's last reference is dropped, so its memory is freed off the main thread.
    var inBackground: (@escaping () -> Void) -> Void = { $0() }
    var now: () -> Date = { Date() }
    /// Whether Haris has Full Disk Access now; without it, protected places are skipped (1.1.1 T1).
    var fullDiskAccess: () -> Bool = { false }

    /// The macOS scheduler for the refresh: repeating, energy-aware.
    static func scheduler() -> NSBackgroundActivityScheduler {
        let scheduler = NSBackgroundActivityScheduler(identifier: "com.bysamra.Haris.disk-breakdown")
        scheduler.repeats = true
        scheduler.interval = DiskAutoRefresh.interval
        scheduler.tolerance = 3_600
        scheduler.qualityOfService = .utility
        return scheduler
    }

    static func live() -> DiskRefreshEnvironment {
        DiskRefreshEnvironment(
            listing: PosixDiskListing(), workers: DiskScanner.defaultWorkers,
            clock: { ProcessInfo.processInfo.systemUptime },
            homePath: { FileManager.default.homeDirectoryForCurrentUser.path },
            onCharger: { PowerSourceObserver.providingType() == "AC Power" },
            schedule: { work in
                let activity = scheduler()
                activity.schedule { completion in
                    DispatchQueue.main.async {
                        work { completion($0 == .deferred ? .deferred : .finished) }
                    }
                }
                return { activity.invalidate() }
            },
            onMain: { DispatchQueue.main.async(execute: $0) },
            inBackground: { DispatchQueue.global(qos: .utility).async(execute: $0) },
            fullDiskAccess: FullDiskAccess.live)
    }
}

/// Keeps the Overview's Disk breakdown up to date (Issue #216): about every six
/// hours, while the Mac is charging, it rescans the startup disk at low priority
/// (B8, Issue #508) and records its categories. Only after a first Home or
/// Startup Disk scan on the Disk page, never beside a Disk page scan. Confined to the main thread.
final class DiskAutoRefresh {
    static let interval: TimeInterval = 6 * 3_600
    /// A breakdown this young is left alone, so a run soon after the owner's own scan does nothing.
    static let freshFor: TimeInterval = 5 * 3_600
    static let quality = QualityOfService.utility
    /// The refresh scan while it reads; let go as soon as it ends.
    private(set) var running: DiskScan?
    /// The priority its scans run at.
    var scannerQuality: QualityOfService { scanner.qualityOfService }
    private let store: DiskBreakdownStore
    private let environment: DiskRefreshEnvironment
    private lazy var scanner = DiskScanner(listing: environment.listing, workers: environment.workers,
                                           clock: environment.clock, qualityOfService: Self.quality)
    /// How the running refresh reports its end to the scheduler.
    private var done: ((DiskRefreshOutcome) -> Void)?
    private var cancelSchedule: (() -> Void)?
    private var storeObserver: UInt64?
    private var stopped = false
    /// Counts runs; a report from a scan that is no longer the running one is ignored.
    /// A number, not the scan, so a late report never keeps the scan alive on the main thread.
    private var runID: UInt64 = 0

    init(store: DiskBreakdownStore, environment: DiskRefreshEnvironment) {
        self.store = store
        self.environment = environment
    }

    /// Starts the schedule; once only.
    func start() {
        guard !stopped, cancelSchedule == nil else { return }
        // The owner's own scan on the Disk page comes first; the next run tries again.
        store.onPageScan = { [weak self] in self?.end(.deferred) }
        storeObserver = store.observe { [weak self] in
            guard let self, !self.store.keepUpToDate else { return }
            self.end(.finished)
        }
        cancelSchedule = environment.schedule { [weak self] done in
            guard let self else { return done(.finished) }
            self.run(done)
        }
    }
    /// The charger was plugged in or out: a refresh stops on the battery.
    func powerChanged() {
        guard running != nil, !environment.onCharger() else { return }
        end(.deferred)
    }
    /// Stops the schedule and any refresh; nothing is recorded after.
    func shutdown() {
        guard !stopped else { return }
        stopped = true
        cancelSchedule?()
        cancelSchedule = nil
        if let storeObserver { store.removeObserver(storeObserver) }
        storeObserver = nil
        store.onPageScan = nil
        end(.finished)
    }

    /// One scheduled run. Nothing to do: finished; only the moment is wrong
    /// (on the battery, the Disk page scanning): deferred, so macOS tries again soon.
    private func run(_ done: @escaping (DiskRefreshOutcome) -> Void) {
        guard !stopped, running == nil else { return done(.finished) }
        guard store.keepUpToDate, let last = store.current else { return done(.finished) }
        let age = environment.now().timeIntervalSince(last.date)
        guard age < 0 || age >= Self.freshFor else { return done(.finished) }
        guard environment.onCharger(), !store.pageScanning else { return done(.deferred) }
        let listing = environment.listing
        // The whole startup disk, which the Overview measures, as the Disk page scans it.
        guard let startup = try? DiskScope.startupDisk(listing: listing) else { return done(.finished) }
        // Home as the scan sees it, for its categories and its protected places.
        let resolved = try? listing.canonicalPath(environment.homePath())
        let access = environment.fullDiskAccess()
        // Without access the protected places are named from Home's real path: none, no scan.
        guard access || resolved != nil else { return done(.finished) }
        let homePath = resolved ?? environment.homePath()
        var skipped = startup.skipped
        // 1.1.1 T1: without Full Disk Access the places that would ask are never entered,
        // so no prompt appears in the background; their last measured sizes are kept.
        if !access { skipped.formUnion(ProtectedPlaces.skipped(under: homePath)) }
        // Matched whatever their case where either disk ignores case, as in a Home scan.
        let scope = DiskScope(root: startup.root, devices: startup.devices, skipped: skipped,
                              ignoresCase: listing.ignoresCase(at: startup.root) || listing.ignoresCase(at: homePath))
        let home = homePath.split(separator: "/").map(String.init)
        self.done = done
        runID &+= 1
        let id = runID
        let report = environment.onMain
        running = scanner.start(scope, whenRead: { [weak self] scan, largest in
            self?.read(scan, largest, home: home, previous: last, run: id)
        },
            // The startup disk itself turned out unreadable: this run ends, and the next one tries again.
            whenFailed: { _ in report { [weak self] in self?.failed(run: id) } })
        if case .failed = running?.progress.state { end(.finished) }
    }
    private func failed(run id: UInt64) {
        guard !stopped, running != nil, runID == id else { return }
        end(.finished)
    }

    /// The whole startup disk was read, on a scan worker: its record is kept on
    /// the main thread, only while this refresh still runs. The switch is asked
    /// again: it may have changed while it read. `home` is Home's
    /// path parts; `previous` is the record the run started from, read on the
    /// main thread before the scan.
    private func read(_ scan: DiskScan, _ largest: [DiskNodeSummary], home: [String], previous: DiskBreakdown, run id: UInt64) {
        let breakdown = DiskBreakdown.make(scan, largest: largest, scope: "Startup Disk", home: home, date: environment.now(),
                                           previous: previous, automatic: true)
        environment.onMain { [weak self] in
            guard let self, !self.stopped, self.running != nil, self.runID == id else { return }
            if let breakdown, self.store.keepUpToDate { self.store.record(breakdown) }
            self.end(.finished)
        }
    }

    /// Ends the running refresh, if any: its scan stops and is let go in the
    /// background, where its memory is freed, and the scheduler hears how it ended.
    private func end(_ outcome: DiskRefreshOutcome) {
        guard running != nil else { return }
        let parting = Parting(running)
        running = nil
        parting.stop()
        environment.inBackground { parting.drop() }
        let report = done
        done = nil
        report?(outcome)
    }
    /// Carries the last reference to the background, so the main thread never holds it to the end.
    private final class Parting {
        private var scan: DiskScan?
        init(_ scan: DiskScan?) { self.scan = scan }
        func stop() { scan?.stop() }
        func drop() { scan = nil }
    }
}

import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Task 7: memory and storage unit choices (Issue137). Decimal counts 1 GB as
/// 1,000 MB, like Finder; binary as 1,024 MB, like Activity Monitor. Both are
/// written "GB", as macOS does (owner's choice A). Synthetic sizes and storage only.
final class MemoryStorageUnitsTests: XCTestCase {
    private final class Fixture {
        var now: Double = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        let port: FakePreferencesStorage
        var controllers: [ModuleController] = []
        var uis: [String: ModuleUIRecorder] = [:]
        var app: AppDelegate!
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        init(_ schema: PreferencesSchema = PreferencesSchema(), port existing: FakePreferencesStorage? = nil) {
            port = existing ?? { let p = FakePreferencesStorage(schema); p.emptyRestoreIsNil = false; return p }()
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            let modules = AppDelegate.makeModules(driver: runtime, identify: nil)
            controllers = modules.map { module in
                let ui = ModuleUIRecorder(); uis[module.title] = ui
                return ModuleController(module: module, runtime: runtime, ui: ui.hooks)
            }
            app = AppDelegate(preferences: PreferencesStore(persistence: port), runtime: runtime, controllers: controllers)
            XCTAssertNoThrow(try app.startMonitoring())
        }
        var owner: any TopbarCommands { app.topbarCommands! }
        var schema: PreferencesSchema { owner.snapshot.schema }
        var savedSchema: PreferencesSchema? { port.bytes.flatMap { try? JSONDecoder().decode(PreferencesSchema.self, from: $0) } }
        var reads: [Int] { sources.map(\.requests.count) }
        func rows(_ title: String) -> [String] { uis[title]?.snapshots.last?.menuRows ?? [] }
        func row(_ title: String, _ name: String) -> String? {
            rows(title).first { $0.hasPrefix(name + "\t") }.map { String($0.dropFirst(name.count + 1)) }
        }
        /// Every pending read finishes with the fixed sizes below.
        func deliver(at time: Double) {
            now = time; runtime.pulse()
            // Disk capacity is asked for once the first reads arrive, so finish twice.
            for _ in 0..<2 { sources.forEach { $0.finishWithSizes() }; runtime.pulse() }
        }
        func choose(memory: ByteUnit? = nil, storage: ByteUnit? = nil, file: StaticString = #filePath, line: UInt = #line) {
            guard let general = owner as? GeneralSettingsCommands else { return XCTFail("No settings owner", file: file, line: line) }
            if let memory { XCTAssertNoThrow(try general.setMemoryUnit(memory, expectedRevision: owner.snapshot.revision), file: file, line: line) }
            if let storage { XCTAssertNoThrow(try general.setStorageUnit(storage, expectedRevision: owner.snapshot.revision), file: file, line: line) }
        }
        func cleanup() {
            (owner as? TopbarController)?.shutdown()
            controllers.forEach { $0.shutdown() }; runtime.shutdown()
        }
    }

    // MARK: - Criterion 1: today's display is the default

    func testTheDefaultsKeepTodaysDisplay() {
        let f = Fixture(); defer { f.cleanup() }
        XCTAssertEqual(f.owner.snapshot.byteUnits, ByteUnits(memory: .binary, storage: .decimal))
        XCTAssertEqual(PreferencesSchema().memoryUnit, "binary")
        XCTAssertEqual(PreferencesSchema().capacityUnit, "decimal")
        f.deliver(at: 0)
        XCTAssertEqual(f.row("RAM", "Used / Total"), "12 GB of 24 GB", "Memory counts 1 GB as 1,024 MB, as before")
        XCTAssertEqual(f.row("GPU", "Memory in use"), "1 GB")
        XCTAssertEqual(f.row("Disk", "Used / Total"), "200 GB of 2 TB", "Storage counts 1 GB as 1,000 MB, as before")
        XCTAssertEqual(f.row("Disk", "Free"), "1.8 TB")
    }

    // MARK: - Criterion 2: the choice applies at once, with no new reads

    func testChoosingReformatsEveryMenuAtOnceWithoutNewReads() {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(at: 0)
        let totals = [f.row("Network", "Total in (since launch)"), f.row("Network", "Total out (since launch)")]
        XCTAssertEqual(totals.first, "1.5 GB")
        let before = f.reads

        f.choose(memory: .decimal)
        XCTAssertEqual(f.row("RAM", "Used / Total"), "12.88 GB of 25.77 GB")
        XCTAssertEqual(f.row("RAM", "App memory"), "9.66 GB")
        XCTAssertEqual(f.row("GPU", "Memory in use"), "1.07 GB", "GPU memory follows the memory choice")
        XCTAssertEqual(f.row("Disk", "Used / Total"), "200 GB of 2 TB", "Storage is a separate choice")

        f.choose(storage: .binary)
        XCTAssertEqual(f.row("Disk", "Used / Total"), "186.26 GB of 1.82 TB")
        XCTAssertEqual(f.row("RAM", "Used / Total"), "12.88 GB of 25.77 GB", "Memory keeps its own choice")

        XCTAssertEqual([f.row("Network", "Total in (since launch)"), f.row("Network", "Total out (since launch)")], totals, "Network totals stay as they are")
        XCTAssertEqual(f.reads, before, "A unit change starts no new reads")
    }

    // MARK: - Criterion 3: saved, kept after a restart, and restored to the defaults

    func testTheChoiceIsSavedAndKeptAfterARestart() {
        let f = Fixture()
        f.choose(memory: .decimal, storage: .binary)
        XCTAssertEqual(f.savedSchema?.memoryUnit, "decimal")
        XCTAssertEqual(f.savedSchema?.capacityUnit, "binary")
        let port = f.port
        f.cleanup()

        let again = Fixture(port: port); defer { again.cleanup() }
        XCTAssertEqual(again.owner.snapshot.byteUnits, ByteUnits(memory: .decimal, storage: .binary))
        again.deliver(at: 0)
        XCTAssertEqual(again.row("RAM", "Used / Total"), "12.88 GB of 25.77 GB")
        XCTAssertEqual(again.row("Disk", "Used / Total"), "186.26 GB of 1.82 TB")
    }

    func testRestoreDefaultsBringsBackTodaysUnits() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.deliver(at: 0)
        f.choose(memory: .decimal, storage: .binary)
        let general = try XCTUnwrap(f.owner as? GeneralSettingsCommands)
        try general.restoreGeneralDefaults(expectedRevision: f.owner.snapshot.revision)
        XCTAssertEqual(f.schema.memoryUnit, "binary")
        XCTAssertEqual(f.schema.capacityUnit, "decimal")
        XCTAssertEqual(f.row("RAM", "Used / Total"), "12 GB of 24 GB")
        XCTAssertEqual(f.row("Disk", "Used / Total"), "200 GB of 2 TB")
    }

    // MARK: - The Overview: the specs line and the Disk card

    func testTheOverviewSpecsAndDiskCardFollowTheChoice() {
        let f = Fixture(); defer { f.cleanup() }
        var specs = DeviceSpecs()
        specs.modelName = "MacBook Pro"
        specs.memoryBytes = 24 << 30
        specs.diskBytes = 2_000_000_000_000
        var queued: [() -> Void] = []
        let overview = OverviewController(runtime: f.runtime, clock: { f.now }, deliverOnMain: { queued.append($0) },
                                          temperatureCommands: { f.owner }, specs: { specs })
        defer { overview.detach() }
        func flush() { while !queued.isEmpty { let work = queued; queued.removeAll(); work.forEach { $0() } } }
        overview.view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
        overview.attach()
        f.deliver(at: 1); flush()
        func chips() -> [String] {
            ovAll(overview.view).compactMap { $0 as? NSTextField }
                .filter { $0.accessibilityIdentifier().hasPrefix("overview.specs.chip.") && ovShown($0) }
                .sorted { ovTopFrame($0, in: overview.view).minX < ovTopFrame($1, in: overview.view).minX }
                .map(\.stringValue)
        }
        func disk() -> String? { ovText(overview.view, "overview.disk.summary") }
        XCTAssertEqual(chips(), ["MacBook Pro", "24 GB", "2 TB"])
        XCTAssertEqual(disk(), "200 GB used of 2 TB")

        f.choose(memory: .decimal, storage: .binary); flush()
        XCTAssertEqual(chips(), ["MacBook Pro", "25.77 GB", "1.82 TB"])
        XCTAssertEqual(disk(), "186 GB used of 1.8 TB")
        XCTAssertEqual(ovText(overview.view, "overview.disk.available"), "1.6 TB available")
    }

    // MARK: - The Disk page

    func testTheDiskPageSizesFollowTheStorageChoice() {
        let f = Fixture(); defer { f.cleanup() }
        let listing = DiskFakeListing()
        listing.root("/Home")
        listing.folder("/Home", [listing.file("movie", 1_500_000_000)])
        var ticks: [() -> Void] = []
        let environment = DiskEnvironment(
            listing: listing, workers: 1, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
            chooseFolder: { nil }, volumeUsage: { _ in nil },
            startTicker: { _, tick in ticks.append(tick); return {} },
            observeUnmount: { _ in {} }, inBackground: { $0() }, onMain: { $0() })
        let disk = DiskController(environment: environment, commands: { f.owner })
        defer { disk.shutdown() }
        disk.attach()
        disk.view.onRequest(.scanOrStop)
        XCTAssertTrue(disk.scan?.wait(timeout: 5) ?? false)
        ticks.last?()
        guard let scan = disk.scan, let movie = scan.children(of: scan.root).first else { return XCTFail("No scan") }
        disk.view.onRequest(.select(column: 0, id: movie.id))
        func selection() -> String? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return (all(disk.view).first { $0.accessibilityIdentifier() == "disk.selection" } as? NSTextField)?.stringValue
        }
        XCTAssertEqual(selection(), "/Home/movie — 1.5 GB on disk, 1.5 GB in size")
        f.choose(storage: .binary)
        XCTAssertEqual(selection(), "/Home/movie — 1.4 GB on disk, 1.4 GB in size")
        f.choose(memory: .decimal)
        XCTAssertEqual(selection(), "/Home/movie — 1.4 GB on disk, 1.4 GB in size", "Memory is not storage")
    }

    /// Codex r1 P2: a page prepared with the old unit before the page was hidden
    /// is dropped when the page comes back with a new unit.
    func testComingBackToTheDiskPageDropsAPagePreparedWithTheOldUnit() {
        let f = Fixture(); defer { f.cleanup() }
        let listing = DiskFakeListing()
        listing.root("/Home")
        listing.folder("/Home", [listing.file("movie", 1_500_000_000), listing.file("song", 1_500_000_000)])
        var ticks: [() -> Void] = []
        var deferred: [() -> Void]?
        let environment = DiskEnvironment(
            listing: listing, workers: 1, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
            chooseFolder: { nil }, volumeUsage: { _ in nil },
            startTicker: { _, tick in ticks.append(tick); return {} },
            observeUnmount: { _ in {} }, inBackground: { work in if deferred != nil { deferred!.append(work) } else { work() } },
            onMain: { $0() })
        let disk = DiskController(environment: environment, commands: { f.owner })
        defer { disk.shutdown() }
        disk.attach()
        disk.view.onRequest(.scanOrStop)
        XCTAssertTrue(disk.scan?.wait(timeout: 5) ?? false)
        ticks.last?()
        guard let scan = disk.scan else { return XCTFail("No scan") }
        let items = scan.children(of: scan.root)
        guard let movie = items.first(where: { $0.name == "movie" }), let song = items.first(where: { $0.name == "song" }) else {
            return XCTFail("No files")
        }
        disk.view.onRequest(.select(column: 0, id: movie.id))
        func selection() -> String? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return (all(disk.view).first { $0.accessibilityIdentifier() == "disk.selection" } as? NSTextField)?.stringValue
        }
        XCTAssertEqual(selection(), "/Home/movie — 1.5 GB on disk, 1.5 GB in size")

        deferred = []
        disk.view.onRequest(.select(column: 0, id: song.id))   // prepared with Decimal, not drawn yet
        disk.detach()
        f.choose(storage: .binary)
        disk.attach()
        let old = deferred!.removeFirst(); old()
        XCTAssertNotEqual(selection(), "/Home/song — 1.5 GB on disk, 1.5 GB in size", "The page prepared with the old unit is dropped")
        while let next = deferred?.first { deferred!.removeFirst(); next() }
        XCTAssertEqual(selection(), "/Home/song — 1.4 GB on disk, 1.4 GB in size")
    }
}

extension FakeSource {
    /// Finishes every pending read with fixed sizes: 24 GiB of memory with 12 GiB
    /// used, 1 GiB of GPU memory, and a 2 TB disk with 200 GB used.
    func finishWithSizes() {
        for index in requests.indices where !finished.contains(index) {
            finished.insert(index)
            let request = requests[index], time = now(), wall = Date(timeIntervalSince1970: 1234)
            let gib: UInt64 = 1 << 30
            let sizes: [String: Double] = ["memory.used": Double(12 * gib), "memory.total": Double(24 * gib), "disk.used": 200_000_000_000]
            let samples = request.metrics.map {
                MetricSample(id: $0, unit: Self.unit($0), state: .available(FiniteNumber(sizes[$0.rawValue] ?? 25)!),
                             capturedAt: time, displayTime: wall)!
            }
            let details = request.details.map { kind -> DetailSample in
                let state: DetailState<ModuleDetail>
                switch kind {
                case .memory:
                    state = .available(.memory(MemoryDetail(total: 24 * gib, app: 9 * gib, wired: 2 * gib, compressed: gib,
                        cached: 4 * gib, used: 12 * gib, swap: MemorySwap(used: 0, total: 0)!, pressureLevel: 1,
                        freePercent: FiniteNumber(50))!))
                case .gpu:
                    state = .available(.gpu(GPUDetail(model: "GPU", cores: 10, devicePercent: FiniteNumber(5), rendererPercent: nil,
                        tilerPercent: nil, memoryBytes: gib)!))
                case .diskCapacity:
                    state = .available(.diskCapacity(DiskCapacityDetail(used: 200_000_000_000, total: 2_000_000_000_000,
                        free: 1_800_000_000_000)!))
                case .networkTraffic:
                    state = .available(.networkTraffic(NetworkTrafficDetail(downRate: FiniteNumber(1000), upRate: FiniteNumber(1000),
                        totalIn: 1_500_000_000, totalOut: 2_000_000, coverage: .complete)!))
                default: state = .unavailable(.failed)
                }
                return DetailSample(kind: kind, state: state, capturedAt: time, displayTime: wall, completeness: .complete)!
            }
            _ = terminals[index](MonitoringResult(samples: samples, details: details)!)
        }
    }
}

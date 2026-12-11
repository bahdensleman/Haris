import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 4 (Issue #353): the disk menu-bar popover in the approved layout.
/// Readings, drive details and scans are synthetic; nothing here reads the owner's disks,
/// runs diskutil, or touches files or preferences.
final class DiskPopoverTests: XCTestCase {
    typealias Item = DiskPopoverContent.Item

    static let gb: UInt64 = 1_000_000_000
    static let tb: UInt64 = 1_000_000_000_000
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    static let scanDate = Date(timeIntervalSince1970: 1_800_000_000 - 3 * 3_600)

    // MARK: - Fixtures

    /// 1 TB startup volume, 620 GB used, 380 GB free.
    static func capacity(used: UInt64 = 620 * gb, total: UInt64 = tb, name: String? = "Macintosh HD") -> ModuleDetail {
        .diskCapacity(DiskCapacityDetail(used: used, total: total, free: total - used, volumeName: name)!)
    }
    static func activity(read: Double? = 123.4, write: Double? = 45, errors: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)) -> ModuleDetail {
        .diskActivity(DiskActivityDetail(readOps: read.flatMap(FiniteNumber.init), writeOps: write.flatMap(FiniteNumber.init),
                                         readErrors: errors.0, writeErrors: errors.1, readRetries: errors.2, writeRetries: errors.3)!)
    }
    static func device(model: String? = "APPLE SSD AP2048Z", size: UInt64? = 2 * tb, internalDrive: Bool? = true,
                       busProtocol: String? = "Apple Fabric") -> DiskHealthDevice {
        DiskHealthDevice(model: model, size: size, internalDrive: internalDrive, busProtocol: busProtocol, solidState: true)
    }
    static func snapshot(_ state: DiskHealthState = .verified, device: DiskHealthDevice? = DiskPopoverTests.device(),
                         capturedAt: Double = 10) -> DiskHealthSnapshot {
        DiskHealthSnapshot(result: DiskHealthResult(state: state, device: device), capturedAt: capturedAt, checkedAt: wall)
    }
    static func home(_ items: [(String, UInt64)] = [("Library", 120 * gb), ("Documents", 40 * gb), ("Movies", 20 * gb)],
                     scope: String = "Home") -> DiskBreakdown {
        DiskBreakdown(scope: scope, date: scanDate, items: items.map { DiskBreakdown.Item(name: $0.0, bytes: $0.1) })
    }
    /// B8: six categories, 208 GB in all; the five largest add up to 205 GB.
    static let categories: [(DiskCategoryKind, UInt64)] = [(.appData, 120 * gb), (.documents, 40 * gb), (.photosAndMedia, 20 * gb),
                                                            (.applications, 15 * gb), (.developer, 10 * gb), (.trash, 3 * gb)]
    static let shownNames = ["App data & caches", "Documents", "Photos & Media", "Applications", "Developer"]
    /// A record as finished scans write it since B8. Its raw items ("Library", "private") must never show.
    static func scan(_ categories: [(DiskCategoryKind, UInt64)] = DiskPopoverTests.categories, scope: String = "Home",
                     since: [DiskCategoryKind: Date] = [:]) -> DiskBreakdown {
        DiskBreakdown(scope: scope, date: scanDate, items: [DiskBreakdown.Item(name: "Library", bytes: 120 * gb),
                                                            DiskBreakdown.Item(name: "private", bytes: 40 * gb)],
                      categories: categories.map { DiskCategory(kind: $0.0, bytes: $0.1, since: since[$0.0]) })
    }

    private static func rate(_ name: String, _ state: SampleState) -> MetricSample {
        MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: .bytesPerSecond, state: state, capturedAt: 10,
                     displayTime: Date(timeIntervalSince1970: 1_000))!
    }
    private func frame(_ source: SourceID, samples: [MetricSample] = [], _ kind: DetailKind? = nil,
                       _ state: DetailState<ModuleDetail>? = nil) -> MonitoringDelivery? {
        let details = kind.flatMap { kind in state.map { [DetailSample(kind: kind, state: $0, capturedAt: 10,
                                                                       displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!] } } ?? []
        return MonitoringDelivery(source: source, acquisitionID: 1, generation: 1, samples: samples, details: details)
    }

    private static let mbps = SampleState.available(FiniteNumber(2_500_000)!)
    private func content(space: DetailState<ModuleDetail>? = .available(DiskPopoverTests.capacity()),
                         read: SampleState? = DiskPopoverTests.mbps, write: SampleState? = .available(FiniteNumber(800_000)!),
                         activity: DetailState<ModuleDetail>? = .available(DiskPopoverTests.activity()),
                         history: (up: [HistoryObservation], down: [HistoryObservation]) = ([], []), now: Double = 1_000,
                         unit: ByteUnit = .decimal, device: DiskHealthSnapshot? = DiskPopoverTests.snapshot(),
                         breakdown: DiskBreakdown? = DiskPopoverTests.scan()) -> DiskPopoverContent {
        let rates = [read.map { Self.rate("disk.read-rate", $0) }, write.map { Self.rate("disk.write-rate", $0) }].compactMap { $0 }
        let frames = [frame(.diskCapacity, .diskCapacity, space), frame(.diskFast, samples: rates, .diskActivity, activity)].compactMap { $0 }
        return DiskPopoverContent.make(disk: frames, history: history, now: now, unit: unit, device: device, breakdown: breakdown, wall: Self.wall)
    }
    private static func size(_ bytes: UInt64, _ unit: ByteUnit = .decimal) -> String { Fmt.bytes(bytes, unit: unit) }

    // MARK: - Content: space

    func testTheSpaceHeaderShowsTheUsedPercentVolumeAndFreeSpace() {
        let c = content()
        XCTAssertEqual(c.percent, "62%")
        XCTAssertEqual(c.word, "used")
        XCTAssertEqual(c.volume, "Macintosh HD", "The startup volume's name")
        XCTAssertEqual(c.fraction, 0.62, accuracy: 0.000_1)
        XCTAssertEqual(c.freeOfTotal, "380 GB free of 1 TB", "Decimal, like Finder, is the default storage unit")
        let binary = content(unit: .binary).freeOfTotal
        XCTAssertEqual(binary, "\(Self.size(380 * Self.gb, .binary)) free of \(Self.size(Self.tb, .binary))")
        XCTAssertNotEqual(binary, c.freeOfTotal, "The sizes follow the chosen storage unit")
        XCTAssertEqual(content(space: .available(Self.capacity(name: nil))).volume, "Startup disk", "No name from macOS: a plain label")
        XCTAssertEqual(content(space: .available(Self.capacity(name: "Macintosh\n HD\u{0}\u{202E}"))).volume, "Macintosh HD",
                       "Control and format characters in the volume name are dropped")
        XCTAssertEqual(content(space: .available(Self.capacity(name: "\n\u{0}"))).volume, "Startup disk",
                       "A name with nothing printable left: a plain label")
    }

    func testTheLevelFollowsTheUsedShare() {
        let cases: [(UInt64, DiskPopoverContent.Level)] = [(0, .fine), (79, .fine), (80, .high), (89, .high), (90, .full), (100, .full)]
        for (percent, level) in cases {
            let c = content(space: .available(Self.capacity(used: percent * 10 * Self.gb)))
            XCTAssertEqual(c.level, level, "\(percent)% used")
            XCTAssertEqual(c.percent, "\(percent)%")
        }
        XCTAssertEqual(content(space: nil).level, .unknown, "No reading, no level")
    }

    func testTheHeaderSaysWhenTheReadingIsOldAwaitedOrNotAvailable() {
        let old = content(space: .stale(Self.capacity()))
        XCTAssertEqual(old.word, "used · out of date", "An old reading is never shown as current")
        XCTAssertEqual(old.percent, "62%")
        XCTAssertEqual(old.freeOfTotal, "380 GB free of 1 TB")
        for (state, word) in [(nil, "Measuring…"), (.measuring, "Measuring…"), (.unavailable(.failed), "Not available")] as [(DetailState<ModuleDetail>?, String)] {
            let c = content(space: state)
            XCTAssertEqual(c.word, word, String(describing: state))
            XCTAssertEqual(c.percent, "–")
            XCTAssertEqual(c.level, .unknown)
            XCTAssertEqual(c.freeOfTotal, "")
            XCTAssertEqual(c.volume, "")
            XCTAssertEqual(c.fraction, 0)
        }
        XCTAssertEqual(content().word, "used", "An accepted reading is unchanged")
    }

    // MARK: - Content: activity

    func testReadAndWriteRatesComeFromTheLiveReadings() {
        let c = content()
        XCTAssertEqual(c.read, Fmt.rate(2_500_000))
        XCTAssertEqual(c.read, "2.5 MB/s")
        XCTAssertEqual(c.write, Fmt.rate(800_000))
        XCTAssertEqual(content(read: .stale(FiniteNumber(2_500_000)!)).read, "2.5 MB/s", "An old rate still shows its value")
        for missing in [nil, .measuring, .unavailable(.failed)] as [SampleState?] {
            XCTAssertEqual(content(read: missing).read, "–", String(describing: missing))
            XCTAssertEqual(content(write: missing).write, "–", String(describing: missing))
        }
    }

    private static func observation(_ name: String, at: Double, segment: UInt64, _ value: Double, stale: Bool = false) -> HistoryObservation {
        let state: SampleState = stale ? .stale(FiniteNumber(value)!) : .available(FiniteNumber(value)!)
        return HistoryObservation(at: at, segment: segment, content: .value(MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: .bytesPerSecond,
                                                                                         state: state, capturedAt: at, displayTime: Date(timeIntervalSince1970: at))!))
    }

    func testTheChartMirrorsReadsAndWritesOnOneScaleOverFiveMinutes() {
        let reads = [Self.observation("disk.read-rate", at: 600, segment: 0, 9_000_000), Self.observation("disk.read-rate", at: 760, segment: 0, 1_000_000),
                     Self.observation("disk.read-rate", at: 880, segment: 0, 4_000_000), HistoryObservation(at: 900, segment: 1, content: .gap(.missing)),
                     Self.observation("disk.read-rate", at: 940, segment: 1, 2_000_000)]
        let writes = [Self.observation("disk.write-rate", at: 760, segment: 0, 500_000),
                      Self.observation("disk.write-rate", at: 1_000, segment: 1, 8_000_000, stale: true)]
        let c = content(history: (reads, writes), now: 1_000)
        XCTAssertEqual(c.chart.peak, 8_000_000, "The peak is the largest rate in either series inside the window")
        XCTAssertEqual(c.chart.up.map(\.minutesAgo), [4, 2, 1], "Older than 5 minutes is left out")
        XCTAssertEqual(c.chart.up.map(\.percent), [12.5, 50, 25], "Each point is its share of the one shared peak")
        XCTAssertEqual(c.chart.down.map(\.minutesAgo), [4, 0])
        XCTAssertEqual(c.chart.down.map(\.percent), [6.25, 100])
        if c.chart.up.count == 3 {
            XCTAssertEqual(c.chart.up[0].segment, c.chart.up[1].segment)
            XCTAssertNotEqual(c.chart.up[1].segment, c.chart.up[2].segment, "A gap breaks the line")
        }
        XCTAssertEqual(c.peak, "Last 5 minutes · peak \(Fmt.rate(8_000_000))")
        XCTAssertEqual(c.peak, "Last 5 minutes · peak 8.0 MB/s")
        XCTAssertEqual(DiskPopoverContent.chartMinutes, 5)
        let empty = content(history: ([], []))
        XCTAssertEqual(empty.chart, PopoverMirroredChart(up: [], down: [], peak: 0))
        XCTAssertEqual(empty.peak, "Last 5 minutes", "No history yet: no peak to name")
        let idle = content(history: ([Self.observation("disk.read-rate", at: 990, segment: 0, 0)], []))
        XCTAssertEqual(idle.chart.up.map(\.percent), [0], "An idle disk sits on the midline")
        XCTAssertEqual(idle.peak, "Last 5 minutes · peak 0 B/s")
    }

    func testIOPSNeedTwoReads() {
        XCTAssertEqual(content().iops, "IOPS: 123 read · 45 write", "Operations per second, rounded")
        XCTAssertEqual(content(activity: .available(Self.activity(read: 1_499.6, write: 0))).iops, "IOPS: 1500 read · 0 write")
        XCTAssertEqual(content(activity: .available(Self.activity(read: 1_499.6, write: 0.4))).iops, "IOPS: 1500 read · 0 write",
                       "Fractions round to the nearest whole operation")
        XCTAssertEqual(content(activity: .available(Self.activity(read: nil, write: nil))).iops, "IOPS: –", "The first read has no operations rate yet")
        XCTAssertEqual(content(activity: .available(Self.activity(read: nil, write: 45))).iops, "IOPS: – read · 45 write",
                       "A side whose counter was reset waits for its next read")
        for missing in [nil, .measuring, .unavailable(.failed)] as [DetailState<ModuleDetail>?] {
            XCTAssertEqual(content(activity: missing).iops, "IOPS: –", String(describing: missing))
        }
        XCTAssertEqual(content(activity: .stale(Self.activity())).iops, "IOPS: 123 read · 45 write")
    }

    // MARK: - Content: device

    func testTheDeviceLineNamesTheDrive() {
        XCTAssertEqual(content().device, "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric")
        XCTAssertEqual(content(device: Self.snapshot(device: Self.device(internalDrive: false, busProtocol: "USB"))).device,
                       "APPLE SSD AP2048Z · 2 TB · External · USB")
        XCTAssertEqual(content(device: Self.snapshot(device: Self.device(size: nil, internalDrive: nil, busProtocol: nil))).device,
                       "APPLE SSD AP2048Z", "Missing pieces are left out")
        XCTAssertEqual(content(device: Self.snapshot(device: Self.device(model: nil))).device, "Startup disk · 2 TB · Internal · Apple Fabric",
                       "No model: a plain label")
        XCTAssertEqual(content(unit: .binary).device, "APPLE SSD AP2048Z · \(Self.size(2 * Self.tb, .binary)) · Internal · Apple Fabric",
                       "The size follows the chosen storage unit")
        XCTAssertEqual(content(device: Self.snapshot(.failing)).device, "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric",
                       "The line describes the drive whatever its health")
    }

    func testTheDeviceLineSaysWhenTheDriveIsNotCheckedYetOrCannotBeRead() {
        XCTAssertEqual(content(device: nil).device, "Checking the drive…", "No drive check finished yet")
        XCTAssertEqual(content(device: Self.snapshot(.readError, device: nil)).device, "Drive details not available")
        XCTAssertEqual(content(device: Self.snapshot(.verified, device: nil)).device, "Drive details not available",
                       "A check without the whole disk's details")
        XCTAssertEqual(content().device, "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric")
    }

    func testTheErrorsBadgeCountsErrorsAndRetries() {
        let clean = content()
        XCTAssertEqual(clean.errors, "No errors")
        XCTAssertEqual(clean.errorsLevel, .none)
        let some = content(activity: .available(Self.activity(errors: (2, 1, 1, 2))))
        XCTAssertEqual(some.errors, "2 read errors · 1 write error · 3 retries", "Read and write retries are counted together")
        XCTAssertEqual(some.errorsLevel, .some)
        let cases: [((UInt64, UInt64, UInt64, UInt64), String)] = [((1, 0, 0, 0), "1 read error"), ((0, 3, 0, 0), "3 write errors"),
                                                                  ((0, 0, 1, 0), "1 retry"), ((0, 0, 0, 2), "2 retries")]
        for (counts, text) in cases {
            XCTAssertEqual(content(activity: .available(Self.activity(errors: counts))).errors, text, "Only the counters above zero, singular or plural")
        }
        XCTAssertEqual(content(activity: .available(Self.activity(read: nil, write: nil, errors: (1, 0, 0, 0)))).errors, "1 read error",
                       "The counters need only one read")
        for missing in [nil, .measuring, .unavailable(.failed)] as [DetailState<ModuleDetail>?] {
            let c = content(activity: missing)
            XCTAssertEqual(c.errors, "", "No counters, no badge")
            XCTAssertEqual(c.errorsLevel, .unknown)
        }
        // A driver that leaves the counters out: unknown, never "No errors".
        let unknown = DiskActivityDetail(readOps: FiniteNumber(123.4), writeOps: FiniteNumber(45), readErrors: nil, writeErrors: nil,
                                         readRetries: nil, writeRetries: nil)!
        let hidden = content(activity: .available(.diskActivity(unknown)))
        XCTAssertEqual(hidden.errors, "", "Unknown counters: the badge is hidden")
        XCTAssertEqual(hidden.errorsLevel, .unknown)
        XCTAssertEqual(hidden.iops, "IOPS: 123 read · 45 write", "The operations still show")
    }

    // MARK: - Content: largest

    /// B8 step 5 (Issue #505): the five largest categories, then Other, under one title.
    func testWhatUsesSpaceListsTheLargestCategoriesThenOther() {
        let c = content()
        XCTAssertEqual(c.largestTitle, "What uses space")
        XCTAssertEqual(c.largest, [Item(name: "App data & caches", value: "120 GB"), Item(name: "Documents", value: "40 GB"),
                                   Item(name: "Photos & Media", value: "20 GB"), Item(name: "Applications", value: "15 GB"),
                                   Item(name: "Developer", value: "10 GB"), Item(name: "Other", value: "415 GB")],
                       "The five largest, then the rest of the 620 GB used")
        XCTAssertFalse(c.largest.contains { ["Library", "private"].contains($0.name) }, "Raw folder names never show")
        XCTAssertEqual(c.asOf, "As of \(DiskBreakdown.when(Self.scanDate, now: Self.wall))")
        XCTAssertEqual(content(unit: .binary).largest.map(\.value), [120, 40, 20, 15, 10, 415].map { Self.size($0 * Self.gb, .binary) },
                       "Sizes in the chosen storage unit")
        let startup = content(breakdown: Self.scan([(.applications, 20 * Self.gb), (.system, 300 * Self.gb)], scope: "Startup Disk"))
        XCTAssertEqual(startup.largestTitle, "What uses space", "One title for both scopes")
        XCTAssertEqual(startup.largest, [Item(name: "macOS & system files", value: "300 GB"), Item(name: "Applications", value: "20 GB"),
                                         Item(name: "Other", value: "300 GB")], "Largest first, whatever the record's order")
        let none = content(breakdown: nil)
        XCTAssertEqual(none.largestTitle, "What uses space")
        XCTAssertEqual(none.largest, [])
        XCTAssertEqual(none.largestStatus, "No disk scan yet")
        XCTAssertEqual(none.asOf, "")
    }

    func testWithoutACapacityReadingOrWhenFilesShareStorageOtherIsLeftOut() {
        for space in [nil, .measuring, .unavailable(.unsupported)] as [DetailState<ModuleDetail>?] {
            XCTAssertEqual(content(space: space).largest.map(\.name), Self.shownNames, "No capacity reading: the named rows only")
        }
        XCTAssertEqual(content(space: .stale(Self.capacity())).largest.last, Item(name: "Other", value: "415 GB"),
                       "An old reading still gives the used space")
        let shared = content(space: .available(Self.capacity(used: 200 * Self.gb)))
        XCTAssertEqual(shared.largest.map(\.name), Self.shownNames, "205 GB named over 200 GB used: no Other")
        let exact = content(space: .available(Self.capacity(used: 205 * Self.gb)))
        XCTAssertEqual(exact.largest.map(\.name), Self.shownNames, "Nothing left over: no empty Other")
    }

    func testARecordWithoutCategoriesAsksForANewScan() {
        let legacy = content(breakdown: Self.home())
        XCTAssertEqual(legacy.largestTitle, "What uses space")
        XCTAssertEqual(legacy.largest, [], "No folder names from a record written before categories")
        XCTAssertEqual(legacy.largestStatus, "Scan your disk again to see what uses space.")
        XCTAssertEqual(legacy.asOf, "")
    }

    /// The Overview's Disk card for the same reading and record, as the app builds it.
    private static func card(used: UInt64, record: DiskBreakdown) -> OverviewView {
        let t = Date(timeIntervalSince1970: 1_000)
        func value(_ x: Double) -> OverviewReading { .value(x, displayTime: t, isStale: false) }
        let display = OverviewDisplay(
            liveStatus: .live, cpu: value(18), gpu: value(9), memory: value(55), temperature: value(47), fanRPM: value(1850),
            download: value(2_400_000), upload: value(184_000), batteryCharge: value(86), batteryHealth: value(98),
            batteryCycles: value(42), batteryTemperature: value(31),
            disk: .capacity(used: used, total: tb, free: tb - used, displayTime: t, isStale: false,
                            categories: OverviewController.diskCategories(record), source: OverviewController.diskSource(record)),
            batteryMaximumCapacity: .value("98%", displayTime: t, isStale: false), returnRefresh: .idle)
        let view = OverviewView(display: display)
        view.frame = NSRect(x: 0, y: 0, width: 1096, height: 860)
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// SC-004: the popover lists the card's rows minus Available, name for name and byte for byte.
    func testTheListMatchesTheOverviewCardWithoutAvailable() {
        let ties: [(DiskCategoryKind, UInt64)] = [(.trash, 10 * Self.gb), (.developer, 10 * Self.gb), (.otherUsers, 10 * Self.gb),
                                                  (.documents, 40 * Self.gb), (.cloudFiles, 10 * Self.gb), (.system, 90 * Self.gb),
                                                  (.applications, 5 * Self.gb)]
        let cases: [(String, DiskBreakdown, UInt64)] = [
            ("six categories", Self.scan(), 620 * Self.gb), ("files share storage", Self.scan(), 200 * Self.gb),
            ("nothing left over", Self.scan(), 205 * Self.gb), ("one category", Self.scan([(.documents, 40 * Self.gb)]), 620 * Self.gb),
            ("equal sizes in any order", Self.scan(ties), 500 * Self.gb), ("startup disk", Self.scan(ties, scope: "Startup Disk"), 500 * Self.gb),
            // Sizes that are not whole gigabytes, so a slip of a few megabytes shows in the popover's text.
            ("uneven sizes", Self.scan([(.appData, 123_456_789_012), (.documents, 45_678_901_234), (.developer, 7_891_234_567)]),
             617_345_678_901)]
        for (label, record, used) in cases {
            let popover = content(space: .available(Self.capacity(used: used)), breakdown: record).largest
            let view = Self.card(used: used, record: record)
            let rows = (0..<OverviewDiskCard.slotCount).compactMap { index -> Item? in
                let name = descendants(view).first { $0.accessibilityIdentifier() == "overview.disk.legend.\(index).name" } as? NSTextField
                let value = descendants(view).first { $0.accessibilityIdentifier() == "overview.disk.legend.\(index).value" } as? NSTextField
                guard let name, let value, visible(name) else { return nil }
                return Item(name: name.stringValue, value: value.stringValue)
            }
            // The same bytes in both places, each written in its own style ("123 GB" on the card, "123.46 GB" here).
            let shown = DiskCategoryList.rows(categories: record.categories ?? [], used: used, limit: DiskCategories.shownCount)
            let bytes = shown.named.map { ($0.kind.name, $0.bytes) } + (shown.other.map { [("Other", $0)] } ?? [])
            XCTAssertFalse(bytes.isEmpty, label)
            XCTAssertEqual(popover, bytes.map { Item(name: $0.0, value: Self.size($0.1)) }, "\(label): the popover's rows")
            XCTAssertEqual(Array(rows.dropLast()), bytes.map { Item(name: $0.0, value: OverviewFormat().bytesText($0.1)) },
                           "\(label): the card's rows without Available")
            XCTAssertEqual(rows.last?.name, "Available", label)
        }
    }

    // MARK: - Review r1 (Issue #353): old activity, an old drive check, older measured sizes

    /// Read and write rates, the activity detail, and a 5-minute history whose peak is 8 MB/s.
    private func staleActivity(errors: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)) -> DiskPopoverContent {
        content(read: .stale(FiniteNumber(2_500_000)!), write: .stale(FiniteNumber(800_000)!),
                activity: .stale(Self.activity(errors: errors)),
                history: ([Self.observation("disk.read-rate", at: 990, segment: 0, 8_000_000, stale: true)], []), now: 1_000)
    }

    func testOldActivityIsMarkedOutOfDateAndNeverClaimsNoErrors() {
        let old = staleActivity()
        XCTAssertTrue(old.activityStale, "Old rates and an old activity detail are an old reading")
        XCTAssertEqual(old.peak, "Last 5 minutes · peak 8.0 MB/s · out of date", "The chart caption says the activity is old")
        XCTAssertEqual(old.read, "2.5 MB/s", "An old rate keeps its value")
        XCTAssertEqual(old.write, Fmt.rate(800_000))
        XCTAssertEqual(old.iops, "IOPS: 123 read · 45 write", "Old operations keep their values")
        XCTAssertEqual(old.errorsLevel, .unknown, "An old reading never claims No errors")
        XCTAssertEqual(old.errors, "", "An old all-zero reading: no badge")
        XCTAssertEqual(old.word, "used", "The space reading is fresh, so the header is unchanged")

        let marked = staleActivity(errors: (2, 0, 0, 0))
        XCTAssertTrue(marked.activityStale)
        XCTAssertEqual(marked.errors, "2 read errors", "Errors that happened are still errors, however old the reading")
        XCTAssertEqual(marked.errorsLevel, .some)

        let emptyHistory = content(read: .stale(FiniteNumber(2_500_000)!), write: .stale(FiniteNumber(800_000)!),
                                   activity: .stale(Self.activity()), history: ([], []))
        XCTAssertEqual(emptyHistory.peak, "Last 5 minutes · out of date", "No peak to name, still out of date")

        XCTAssertTrue(content(read: .stale(FiniteNumber(2_500_000)!)).activityStale, "An old read rate alone is enough")
        XCTAssertTrue(content(write: .stale(FiniteNumber(800_000)!)).activityStale, "An old write rate alone is enough")
        XCTAssertTrue(content(activity: .stale(Self.activity())).activityStale, "An old activity detail alone is enough")
        XCTAssertTrue(content(activity: .stale(Self.activity())).peak.hasSuffix(" · out of date"))

        let fresh = content(history: ([Self.observation("disk.read-rate", at: 990, segment: 0, 8_000_000)], []), now: 1_000)
        XCTAssertFalse(fresh.activityStale)
        XCTAssertEqual(fresh.peak, "Last 5 minutes · peak 8.0 MB/s", "A live reading has no suffix")
        XCTAssertEqual(fresh.errors, "No errors")
        XCTAssertEqual(fresh.errorsLevel, .none)
        let oldSpace = content(space: .stale(Self.capacity()))
        XCTAssertFalse(oldSpace.activityStale, "An old space reading alone does not make the activity old")
        XCTAssertEqual(oldSpace.errors, "No errors")
    }

    func testTheDeviceLineSaysHowOldAnOldDriveCheckIs() {
        let now = 7 * 3_600 + 10.0
        let old = Self.snapshot(capturedAt: 10)
        XCTAssertFalse(old.isFresh(at: now), "Precondition: older than the 6-hour cache")
        let suffix = " · checked \(DiskHealthText.checkedAge(old, now: now))"
        XCTAssertEqual(suffix, " · checked 7 h ago")
        XCTAssertEqual(content(now: now, device: old).device, "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric · checked 7 h ago",
                       "Like the Extensions tool: an old check says its age")
        let recent = Self.snapshot(capturedAt: now - 3_600)
        XCTAssertTrue(recent.isFresh(at: now))
        XCTAssertEqual(content(now: now, device: recent).device, "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric",
                       "A check from the last 6 hours has no suffix")
    }

    /// The Overview card's date for sizes kept from an earlier scan: "Oct 20", in the Mac's time zone.
    private static func overviewDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }

    func testAsOfNamesTheCategoriesThatKeepAnOlderMeasuredSize() {
        let threeDays = Self.wall.addingTimeInterval(-3 * 86_400), fiveDays = Self.wall.addingTimeInterval(-5 * 86_400)
        let today = DiskBreakdown.when(Self.scanDate, now: Self.wall)
        XCTAssertEqual(content(breakdown: Self.scan(since: [.documents: threeDays])).asOf,
                       "As of \(today) · Documents as of \(Self.overviewDay(threeDays))",
                       "Like the Overview card: the category that keeps an older size is named with its date")
        XCTAssertEqual(content(breakdown: Self.scan(since: [.appData: threeDays, .documents: fiveDays])).asOf,
                       "As of \(today) · App data & caches and Documents as of \(Self.overviewDay(fiveDays))",
                       "Several categories: named in the list's order, with the oldest date")
        XCTAssertEqual(content().asOf, "As of \(today)", "Without older sizes, only the record's date")
    }

    // MARK: - View

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        let found = descendants(root).first { $0.accessibilityIdentifier() == id }
        if found == nil { XCTFail("No view \(id)", file: file, line: line) }
        return found
    }
    private func text(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        (find(root, id, file: file, line: line) as? NSTextField)?.stringValue ?? ""
    }
    private func visible(_ view: NSView?) -> Bool {
        var current = view
        while let v = current { if v.isHidden { return false }; current = v.superview }
        return view != nil
    }

    /// Hand-built content, so the view tests do not depend on `make`.
    private func full() -> DiskPopoverContent {
        var c = DiskPopoverContent()
        c.percent = "62%"; c.word = "used"; c.level = .fine; c.volume = "Macintosh HD"; c.fraction = 0.62
        c.freeOfTotal = "380 GB free of 1 TB"; c.read = "2.5 MB/s"; c.write = "800 KB/s"
        c.chart = PopoverMirroredChart(up: [.init(minutesAgo: 2, percent: 40, segment: 0), .init(minutesAgo: 0, percent: 100, segment: 0)],
                                       down: [.init(minutesAgo: 1, percent: 30, segment: 0)], peak: 2_500_000)
        c.peak = "Last 5 minutes · peak 2.5 MB/s"
        c.iops = "IOPS: 123 read · 45 write"
        c.device = "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric"
        c.errors = "No errors"; c.errorsLevel = .none
        c.largest = [Item(name: "Library", value: "120 GB"), Item(name: "Documents", value: "40 GB"), Item(name: "Movies", value: "20 GB")]
        c.asOf = "As of today at 9:41 AM"
        return c
    }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = DiskPopoverView(version: "1.2.0")
        let c = full()
        view.render(c)
        XCTAssertNotNil((find(view, "disk.popover.icon") as? NSImageView)?.image)
        XCTAssertEqual(text(view, "disk.popover.percent"), "62%")
        XCTAssertEqual(text(view, "disk.popover.word"), "used")
        XCTAssertEqual(text(view, "disk.popover.volume"), "Macintosh HD")
        XCTAssertEqual((find(view, "disk.popover.capacity") as? PopoverParts.BarView)?.fraction, 0.62)
        XCTAssertEqual(text(view, "disk.popover.free"), "380 GB free of 1 TB")
        XCTAssertEqual(text(view, "disk.popover.read"), "2.5 MB/s")
        XCTAssertEqual(text(view, "disk.popover.write"), "800 KB/s")
        let chart = find(view, "disk.popover.chart") as? PopoverMirroredChartView
        XCTAssertEqual(chart?.chart, c.chart)
        XCTAssertEqual(chart?.minutes, DiskPopoverContent.chartMinutes)
        XCTAssertEqual(text(view, "disk.popover.chart.caption"), "Last 5 minutes · peak 2.5 MB/s")
        XCTAssertEqual(text(view, "disk.popover.iops"), "IOPS: 123 read · 45 write")
        XCTAssertEqual(text(view, "disk.popover.device"), "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric")
        XCTAssertEqual(text(view, "disk.popover.errors"), "No errors")
        XCTAssertEqual(text(view, "disk.popover.largest.title"), "What uses space")
        XCTAssertEqual((0..<3).map { text(view, "disk.popover.largest.\($0).name") }, ["Library", "Documents", "Movies"])
        XCTAssertEqual((0..<3).map { text(view, "disk.popover.largest.\($0).value") }, ["120 GB", "40 GB", "20 GB"])
        XCTAssertEqual(text(view, "disk.popover.largest.asof"), "As of today at 9:41 AM")
        XCTAssertEqual(text(view, "disk.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "disk.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Disk", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: space, activity, chart, IOPS, device, largest, actions, version.
        view.layoutSubtreeIfNeeded()
        let order = ["disk.popover.percent", "disk.popover.capacity", "disk.popover.free", "disk.popover.read", "disk.popover.chart",
                     "disk.popover.chart.caption", "disk.popover.iops", "disk.popover.device", "disk.popover.largest.title",
                     "disk.popover.largest.0.name", "disk.popover.largest.2.name", "disk.popover.action.open", "disk.popover.version"]
        let tops = order.compactMap { id in find(view, id).map { $0.convert($0.bounds, to: view).minY } }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
    }

    func testColoursFollowTheLevelTheRatesAndTheErrors() {
        let view = DiskPopoverView(version: "1.2.0")
        let word = find(view, "disk.popover.word") as? NSTextField
        let bar = find(view, "disk.popover.capacity") as? PopoverParts.BarView
        let cases: [(DiskPopoverContent.Level, NSColor)] = [(.fine, .systemGreen), (.high, .systemOrange), (.full, .systemRed), (.unknown, .secondaryLabelColor)]
        for (level, color) in cases {
            var c = full(); c.level = level
            view.render(c)
            XCTAssertEqual(bar?.color, color, "\(level): capacity bar colour")
            XCTAssertEqual(word?.textColor, color, "\(level): word colour")
        }
        view.render(full())
        XCTAssertEqual((find(view, "disk.popover.read") as? NSTextField)?.textColor, .systemGreen, "Read is green")
        XCTAssertEqual((find(view, "disk.popover.write") as? NSTextField)?.textColor, .systemOrange, "Write is orange")
        let chart = find(view, "disk.popover.chart") as? PopoverMirroredChartView
        XCTAssertEqual(chart?.upColor, .systemGreen, "Reads above the line, in the read colour")
        XCTAssertEqual(chart?.downColor, .systemOrange, "Writes below it, in the write colour")
        let errors = find(view, "disk.popover.errors") as? NSTextField
        XCTAssertEqual(errors?.textColor, .systemGreen, "No errors: a green badge")
        var marked = full(); marked.errors = "2 read errors"; marked.errorsLevel = .some
        view.render(marked)
        XCTAssertEqual(errors?.textColor, .systemRed, "Errors or retries: a red mark")
    }

    func testTheViewHasARowForEachShownCategoryAndOther() {
        let view = DiskPopoverView(version: "1.2.0")
        let count = DiskCategories.shownCount + 1
        var c = full()
        c.largest = (0..<count).map { Item(name: "Row \($0)", value: "\($0) GB") }
        view.render(c)
        XCTAssertEqual((0..<count).map { text(view, "disk.popover.largest.\($0).name") }, c.largest.map(\.name))
        XCTAssertEqual((0..<count).map { text(view, "disk.popover.largest.\($0).value") }, c.largest.map(\.value))
        XCTAssertTrue((0..<count).allSatisfy { visible(find(view, "disk.popover.largest.\($0).name")) }, "Five categories and Other")
        XCTAssertFalse(descendants(view).contains { $0.accessibilityIdentifier() == "disk.popover.largest.\(count).name" },
                       "No more rows than that")
        view.layoutSubtreeIfNeeded()
        let tops = (0..<count).compactMap { find(view, "disk.popover.largest.\($0).name").map { $0.convert($0.bounds, to: view).minY } }
        XCTAssertEqual(tops, tops.sorted(), "In the list's order")
        XCTAssertLessThan(tops.last ?? .infinity, find(view, "disk.popover.action.open").map { $0.convert($0.bounds, to: view).minY } ?? 0,
                          "Above the actions")
        c.largest = Array(c.largest.prefix(2))
        view.render(c)
        XCTAssertFalse(visible(find(view, "disk.popover.largest.2.name")), "Unused rows are hidden")
    }

    func testEmptyPartsAreHiddenOrSayWhy() {
        let view = DiskPopoverView(version: "1.2.0")
        var c = full(); c.errors = ""; c.errorsLevel = .unknown; c.largest = []; c.asOf = ""
        view.render(c)
        XCTAssertFalse(visible(find(view, "disk.popover.errors")), "No counters: no badge")
        XCTAssertFalse(visible(find(view, "disk.popover.largest.0.name")), "No scan: no rows")
        XCTAssertFalse(visible(find(view, "disk.popover.largest.asof")))
        XCTAssertEqual(text(view, "disk.popover.largest.empty"), "No disk scan yet")
        XCTAssertTrue(visible(find(view, "disk.popover.largest.empty")))
        var two = full(); two.largest = Array(two.largest.prefix(2))
        view.render(two)
        XCTAssertTrue(visible(find(view, "disk.popover.largest.1.name")))
        XCTAssertFalse(visible(find(view, "disk.popover.largest.2.name")), "Only the items there are")
        XCTAssertFalse(visible(find(view, "disk.popover.largest.empty")), "With rows, the status line is hidden")
        XCTAssertTrue(visible(find(view, "disk.popover.errors")))
        var waiting = DiskPopoverContent(); waiting.word = "Measuring…"
        view.render(waiting)
        XCTAssertEqual(text(view, "disk.popover.percent"), "–")
        XCTAssertEqual(text(view, "disk.popover.word"), "Measuring…")
        XCTAssertFalse(visible(find(view, "disk.popover.free")), "No reading: no free line")
        XCTAssertFalse(visible(find(view, "disk.popover.capacity")), "No reading: no capacity bar")
        XCTAssertFalse(visible(find(view, "disk.popover.volume")))
        XCTAssertEqual(text(view, "disk.popover.device"), "Checking the drive…")
        XCTAssertEqual(text(view, "disk.popover.iops"), "IOPS: –")
        XCTAssertTrue(visible(find(view, "disk.popover.action.quit")), "The actions stay without a reading")
    }

    func testTheViewShowsOldActivityAsOutOfDateWithoutANoErrorsBadge() {
        let view = DiskPopoverView(version: "1.2.0")
        view.render(content())
        XCTAssertTrue(visible(find(view, "disk.popover.errors")), "Precondition: a live all-zero reading shows No errors")
        view.render(staleActivity())
        XCTAssertEqual(text(view, "disk.popover.chart.caption"), "Last 5 minutes · peak 8.0 MB/s · out of date")
        XCTAssertFalse(visible(find(view, "disk.popover.errors")), "An old all-zero reading: no No errors badge")
        view.render(staleActivity(errors: (2, 0, 0, 0)))
        XCTAssertTrue(visible(find(view, "disk.popover.errors")), "Old errors still show")
        XCTAssertEqual(text(view, "disk.popover.errors"), "2 read errors")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = DiskPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = PopoverActions(openPage: { done.append("page \($0)") }, openSettings: { done.append("settings") },
                                      quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "disk.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "page disk", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "disk.popover.summary") as? PopoverParts.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "page disk"], "The space, activity, device and largest parts open the Disk page")
    }

    func testTheUpdateRowFollowsTheUpdater() {
        let view = DiskPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        view.actions.updates = { updates }
        let row = find(view, "disk.popover.action.updates") as? NSButton
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual(row?.title, "Update Available…")
        updates.canCheck = false
        view.refreshUpdateRow()
        XCTAssertEqual(row?.isEnabled, false, "Waits while a check is under way")
    }

    // MARK: - Controller

    /// A settings owner with only the storage unit set; it never touches real preferences.
    private final class UnitCommands: TopbarCommands {
        var snapshot: TopbarSnapshot
        init(storage: ByteUnit) {
            var schema = PreferencesSchema(); schema.capacityUnit = storage.rawValue
            snapshot = TopbarSnapshot(schema: schema, revision: 0, rates: [:])
        }
        func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64? { 1 }
        func removeObserver(_ token: UInt64) {}
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {}
    }

    /// In-memory breakdown record: no file is read or written.
    private final class MemoryFile: DiskBreakdownPersistence {
        var data: Data?
        func load() throws -> Data? { data }
        func save(_ data: Data) throws { self.data = data }
    }

    private final class Fixture {
        var now: Double = 30
        let wall = DiskPopoverTests.wall
        var commands: (any TopbarCommands)?
        /// The runtime pulses only while something is subscribed, so these count its subscribers' lifetime.
        var pulsesStarted = 0, pulsesStopped = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { [unowned self] _ in self.pulsesStarted += 1; return { self.pulsesStopped += 1 } },
                                                 clock: { self.now })
        /// Drive checks queue here and finish only when a test says so; nothing runs diskutil.
        var work: [() -> Void] = [], main: [() -> Void] = []
        var nextHealth = DiskHealthResult(state: .verified, device: DiskPopoverTests.device())
        lazy var health = DiskHealthController(read: { [unowned self] in self.nextHealth }, clock: { [unowned self] in self.now },
                                               now: { [unowned self] in self.wall },
                                               inBackground: { [unowned self] in self.work.append($0) },
                                               onMain: { [unowned self] in self.main.append($0) }, every: { _, _ in {} })
        let file = MemoryFile()
        lazy var breakdown = DiskBreakdownStore(persistence: file)
        var popover: DiskPopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = DiskPopoverController(runtime: runtime, commands: { [unowned self] in self.commands }, health: health,
                                            breakdown: breakdown, version: "1.2.0", now: { [unowned self] in self.wall })
        }
        func shutdown() { popover.detach(); health.shutdown(); runtime.shutdown() }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func pending(_ id: SourceID) -> Int { source(id).requests.indices.filter { !source(id).finished.contains($0) }.count }
        /// Finishes every pending read of `id`; each requested number is 50.
        func complete(_ id: SourceID, _ detail: ModuleDetail?) {
            let fake = source(id)
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                }
                let details = request.details.map { kind in
                    DetailSample(kind: kind, state: detail.map { .available($0) } ?? .unavailable(.unsupported),
                                 capturedAt: now, displayTime: wall, completeness: .complete)!
                }
                _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
            }
            runtime.pulse()
        }
        /// Runs the queued drive check and delivers its result on the "main" queue.
        func finishHealth() {
            while !work.isEmpty { work.removeFirst()() }
            let delivered = main; main.removeAll(); delivered.forEach { $0() }
        }
        func view(_ id: String) -> NSView? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(popover.view).first { $0.accessibilityIdentifier() == id }
        }
        func text(_ id: String) -> String? { (view(id) as? NSTextField)?.stringValue }
    }

    func testOpenReadsTheDiskActivityAndSpaceAndShowsThem() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.diskFast), 0, "The disk activity is read")
        XCTAssertEqual(f.source(.diskFast).requests.last?.details, [.diskActivity], "The IOPS and the error counters are asked for")
        f.complete(.diskFast, Self.activity())
        XCTAssertGreaterThan(f.pending(.diskCapacity), 0, "The space is read")
        f.complete(.diskCapacity, Self.capacity())
        XCTAssertEqual(f.text("disk.popover.percent"), "62%")
        XCTAssertEqual(f.text("disk.popover.word"), "used")
        XCTAssertEqual(f.text("disk.popover.volume"), "Macintosh HD")
        XCTAssertEqual(f.text("disk.popover.free"), "380 GB free of 1 TB")
        XCTAssertEqual(f.text("disk.popover.read"), Fmt.rate(50))
        XCTAssertEqual(f.text("disk.popover.write"), Fmt.rate(50))
        XCTAssertEqual(f.text("disk.popover.iops"), "IOPS: 123 read · 45 write")
        XCTAssertEqual(f.text("disk.popover.errors"), "No errors")
    }

    func testTheHeaderSaysMeasuringUntilTheFirstReadingAndNotAvailableWhenItFails() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertEqual(f.text("disk.popover.word"), "Measuring…", "Before the space is read, the header says it is measuring")
        f.complete(.diskFast, Self.activity())
        XCTAssertGreaterThan(f.pending(.diskCapacity), 0)
        f.complete(.diskCapacity, nil)
        XCTAssertEqual(f.text("disk.popover.word"), "Not available", "A failed reading says so")
        XCTAssertEqual(f.text("disk.popover.percent"), "–")
    }

    func testTheChartComesFromTheLiveRateHistory() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.diskFast, Self.activity())
        let chart = f.view("disk.popover.chart") as? PopoverMirroredChartView
        XCTAssertEqual(chart?.chart.peak, 50, "The disk.read-rate and disk.write-rate readings the runtime keeps")
        XCTAssertEqual(chart?.chart.up.map(\.percent), [100])
        XCTAssertEqual(chart?.chart.down.map(\.percent), [100])
        XCTAssertEqual(chart?.chart.up.map(\.minutesAgo), [0], "Measured on the history's own clock")
        XCTAssertEqual(f.text("disk.popover.chart.caption"), "Last 5 minutes · peak \(Fmt.rate(50))")
    }

    func testTheStorageUnitComesFromTheSettings() {
        let f = Fixture(); defer { f.shutdown() }
        f.commands = UnitCommands(storage: .binary)
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.diskFast, Self.activity())
        f.complete(.diskCapacity, Self.capacity())
        XCTAssertEqual(f.text("disk.popover.free"), "\(Self.size(380 * Self.gb, .binary)) free of \(Self.size(Self.tb, .binary))")
    }

    func testReadingsStopWhenItClosesAndNoSubscriptionIsLeftBehind() {
        let f = Fixture(); defer { f.shutdown() }
        let breakdownObservers = f.breakdown.observerCount, healthObservers = f.health.changeObserverCount
        for open in 1...3 {
            f.popover.attach()
            XCTAssertEqual(f.breakdown.observerCount, breakdownObservers + 1, "Open: the popover follows the scans")
            XCTAssertEqual(f.health.changeObserverCount, healthObservers + 1, "Open: the popover follows the drive check")
            XCTAssertEqual(f.pulsesStarted, open, "The popover is the only subscriber, so opening starts the runtime's pulse")
            f.runtime.pulse()
            XCTAssertGreaterThan(f.pending(.diskFast), 0, "The activity is read while it is open")
            f.complete(.diskFast, Self.activity())
            f.complete(.diskCapacity, Self.capacity())
            f.popover.detach()
            XCTAssertEqual(f.pulsesStopped, open, "Closing leaves no subscription behind, so the pulse stops")
            let before = (f.source(.diskFast).requests.count, f.source(.diskCapacity).requests.count)
            f.now += 600
            f.runtime.pulse()
            XCTAssertEqual(before.0, f.source(.diskFast).requests.count, "Closed: no more activity reads for the popover")
            XCTAssertEqual(before.1, f.source(.diskCapacity).requests.count, "Closed: no more space reads")
            XCTAssertEqual(f.breakdown.observerCount, breakdownObservers, "Closing removes the popover's scan observer")
            XCTAssertEqual(f.health.changeObserverCount, healthObservers, "Closing removes the popover's drive-check observer")
        }
    }

    func testTheDriveCheckRunsOnlyWhileOpenAndFillsTheDeviceLine() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        XCTAssertEqual(f.work.count, 1, "Opening asks for the drive check")
        XCTAssertEqual(f.text("disk.popover.device"), "Checking the drive…")
        f.finishHealth()
        XCTAssertEqual(f.text("disk.popover.device"), "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric",
                       "The finished check fills the device line while open")
        f.popover.detach()
        f.popover.attach()
        XCTAssertEqual(f.work.count, 0, "A check from the last 6 hours is reused")
        XCTAssertEqual(f.text("disk.popover.device"), "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric")
        f.popover.detach()
        f.now += DiskHealthSnapshot.cacheLifetime + 1
        f.health.wake()
        XCTAssertEqual(f.work.count, 0, "Closed: the popover no longer asks for drive checks")
        f.popover.attach()
        XCTAssertEqual(f.work.count, 1, "Reopened after 6 hours: the drive is checked again")
    }

    func testAFailedRefreshKeepsTheDriveAndShowsTheCheckAge() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.finishHealth()
        let line = "APPLE SSD AP2048Z · 2 TB · Internal · Apple Fabric"
        XCTAssertEqual(f.text("disk.popover.device"), line, "Precondition: a fresh check, no suffix")
        f.now += 7 * 3_600
        f.nextHealth = DiskHealthResult(state: .readError, device: nil)
        f.health.wake()
        XCTAssertEqual(f.work.count, 1, "The old check is refreshed while open")
        f.finishHealth()
        guard let kept = f.health.snapshot else { return XCTFail("The earlier check is kept") }
        XCTAssertEqual(kept.result.state, .verified, "Precondition: a failed refresh keeps the earlier evidence")
        XCTAssertFalse(kept.isFresh(at: f.now))
        XCTAssertEqual(f.text("disk.popover.device"), line + " · checked \(DiskHealthText.checkedAge(kept, now: f.now))",
                       "The kept drive details say how old they are")
        XCTAssertEqual(f.text("disk.popover.device"), line + " · checked 7 h ago")
    }

    func testTheLargestListFollowsTheBreakdownWhileOpen() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        XCTAssertEqual(f.text("disk.popover.largest.empty"), "No disk scan yet")
        f.breakdown.record(Self.scan())
        // No capacity reading has arrived, so the named rows only.
        XCTAssertEqual((0..<5).map { f.text("disk.popover.largest.\($0).name") }, Self.shownNames,
                       "A scan finished while open shows at once")
        XCTAssertEqual(f.text("disk.popover.largest.0.value"), "120 GB")
        XCTAssertEqual(f.text("disk.popover.largest.title"), "What uses space")
        XCTAssertEqual(f.text("disk.popover.largest.asof"), "As of \(DiskBreakdown.when(Self.scanDate, now: f.wall))")
        f.popover.detach()
        f.breakdown.record(Self.scan([(.system, 300 * Self.gb)], scope: "Startup Disk"))
        XCTAssertEqual(f.text("disk.popover.largest.0.name"), "App data & caches", "Closed: it no longer follows the store")
        f.popover.attach()
        XCTAssertEqual(f.text("disk.popover.largest.0.name"), "macOS & system files", "Reopening shows the last record")
        f.breakdown.record(Self.home())
        XCTAssertEqual(f.text("disk.popover.largest.empty"), "Scan your disk again to see what uses space.",
                       "A record without categories asks for a new scan")
    }

    private final class CountingUpdates: AppUpdates {
        var automaticallyChecks = true, canCheck = true, updateFound = false
        var live: Set<UInt64> = [], next: UInt64 = 0
        func checkNow() {}
        func observe(_ changed: @escaping () -> Void) -> UInt64 { next += 1; live.insert(next); return next }
        func removeObserver(_ token: UInt64) { live.remove(token) }
    }

    func testClosingStopsFollowingTheUpdater() {
        let f = Fixture(); defer { f.shutdown() }
        let updates = CountingUpdates()
        f.popover.view.actions.updates = { updates }
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1)
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1, "Reopening never adds a second observer")
        f.popover.detach()
        XCTAssertEqual(updates.live, [], "Closing removes the observer")
    }

    func testTheUpdateRowFollowsTheUpdaterWhileOpen() {
        let f = Fixture(); defer { f.shutdown() }
        let updates = UpdatesTests.FakeUpdates()
        f.popover.view.actions.updates = { updates }
        updates.canCheck = false
        f.popover.attach()
        let row = f.view("disk.popover.action.updates") as? NSButton
        XCTAssertEqual(row?.isEnabled, false)
        updates.canCheck = true; updates.updateFound = true
        updates.changed()
        XCTAssertEqual(row?.title, "Update Available…")
    }

    func testALeftClickOnTheDiskItemOpensThePopoverAndARightClickTheMenu() {
        let f = Fixture(); defer { f.shutdown() }
        var shown: [NSView] = [], menus: [NSMenu] = []
        var ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
        ui.popover = StatusPopoverHost(show: { shown.append($0) }, close: {}, showMenu: { menus.append($0) })
        let item = ModuleController(module: DiskModule(driver: f.runtime), runtime: f.runtime, ui: ui, popover: f.popover)
        defer { item.shutdown() }
        item.statusClicked(rightClick: false)
        XCTAssertTrue(shown.last === f.popover.view)
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.diskFast), 0, "Opening starts the popover's disk reading")
        f.complete(.diskFast, Self.activity())
        f.complete(.diskCapacity, Self.capacity())
        XCTAssertEqual(f.text("disk.popover.percent"), "62%", "The drawn popover, not the text menu")
        item.statusClicked(rightClick: true)
        XCTAssertEqual(menus.count, 1, "A right-click still opens the menu")
        XCTAssertFalse(item.isPopoverShown)
    }
}

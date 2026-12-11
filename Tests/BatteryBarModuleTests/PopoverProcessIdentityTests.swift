import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// B7 step 6 (Issue #472): the CPU, memory and battery popovers and the CPU text menu show
/// what the identity source says. Records and identities are synthetic; nothing here reads
/// the owner's processes or apps.
final class PopoverProcessIdentityTests: XCTestCase {
    private static let appIcon = NSImage(size: NSSize(width: 16, height: 16))
    private static let gear = NSImage(size: NSSize(width: 16, height: 16))
    private static let globe = NSImage(size: NSSize(width: 16, height: 16))
    private static let terminal = NSImage(size: NSSize(width: 16, height: 16))

    private static let claude = ProcessIdentity(key: "/Applications/Claude.app", name: "Claude", mark: nil, icon: appIcon,
                                                kind: .app, isRunningApp: true)
    private static let screen = ProcessIdentity(key: "system:windowserver", name: "Screen display", mark: "System", icon: gear,
                                                kind: .system, isRunningApp: false)
    private static let web = ProcessIdentity(key: "system:webcontent", name: "Web pages", mark: nil, icon: globe,
                                             kind: .webContent, isRunningApp: false)
    private static let tool = ProcessIdentity(key: "process:/usr/local/bin/yes", name: "yes", mark: "Tool", icon: terminal,
                                              kind: .tool, isRunningApp: false)

    /// Looks a record up by its group key; anything else keeps its raw name.
    private final class FakeIdentities {
        var known: [String: ProcessIdentity] = [:]
        init(_ list: [ProcessIdentity]) { for identity in list { known[identity.key] = identity } }
        func identify(_ record: ProcessRecord) -> ProcessIdentity {
            record.groupKey.flatMap { known[$0] } ?? PopoverParts.rawIdentity(record)
        }
    }

    private static func record(_ raw: String, _ cpu: Double, rss: UInt64? = nil, pid: Int32? = nil, key: String? = nil,
                               kind: ProcessKind? = nil, count: Int = 1) -> ProcessRecord {
        ProcessRecord(rawExecutableName: raw, cpuPercent: FiniteNumber(cpu)!, rssBytes: rss, pid: pid, groupKey: key, kind: kind,
                      processCount: count)!
    }

    /// One row per identity kind, plus an ungrouped record (a process list holds at most five).
    private static func records() -> [ProcessRecord] {
        [record("Claude Helper (Renderer)", 40, rss: 900 << 20, pid: 10, key: claude.key, kind: .app, count: 4),
         record("WindowServer", 30, rss: 800 << 20, pid: 11, key: screen.key, kind: .system),
         record("com.apple.WebKit.WebContent", 20, rss: 700 << 20, pid: 12, key: web.key, kind: .webContent, count: 3),
         record("yes", 10, rss: 600 << 20, pid: 13, key: tool.key, kind: .tool),
         record("mystery", 5, rss: 500 << 20, pid: 14)]
    }

    private func frame(_ source: SourceID, _ kind: DetailKind, _ state: DetailState<ModuleDetail>) -> MonitoringDelivery {
        let sample = DetailSample(kind: kind, state: state, capturedAt: 10, displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!
        return MonitoringDelivery(source: source, acquisitionID: 1, generation: 1, samples: [], details: [sample])!
    }
    private func processes(_ records: [ProcessRecord]) -> MonitoringDelivery {
        frame(.processDetail, .processes, .available(Self.detail(records)))
    }
    /// The memory ranking macOS would give: known sizes only, largest first, at most five.
    private static func detail(_ records: [ProcessRecord]) -> ModuleDetail {
        let memory = records.filter { $0.rssBytes != nil }.sorted { $0.rssBytes! > $1.rssBytes! }.prefix(5)
        return .processes(ProcessDetail(records: records, memoryRecords: Array(memory))!)
    }

    private func cpu(_ frames: [MonitoringDelivery], trails: [String: [Double]] = [:],
                     identify: ((ProcessRecord) -> ProcessIdentity)?) -> CPUPopoverContent {
        let all = [frame(.cpuFast, .cpu, .available(CPUPopoverTests.cpu()))] + frames
        guard let identify else { return CPUPopoverContent.make(cpu: all, history: [], now: 1_000, chip: nil, trails: trails) }
        return CPUPopoverContent.make(cpu: all, history: [], now: 1_000, chip: nil, trails: trails, identify: identify)
    }
    private func memory(_ frames: [MonitoringDelivery], trails: [String: [Double]] = [:],
                        identify: ((ProcessRecord) -> ProcessIdentity)?) -> MemoryPopoverContent {
        guard let identify else { return MemoryPopoverContent.make(memory: frames, history: [], now: 1_000, unit: .binary, trails: trails) }
        return MemoryPopoverContent.make(memory: frames, history: [], now: 1_000, unit: .binary, trails: trails, identify: identify)
    }
    private func battery(_ frames: [MonitoringDelivery], identify: ((ProcessRecord) -> ProcessIdentity)?) -> BatteryPopoverContent {
        guard let identify else {
            return BatteryPopoverContent.make(battery: [], sensors: [], processes: frames, history: [], now: Date(), unit: .celsius)
        }
        return BatteryPopoverContent.make(battery: [], sensors: [], processes: frames, history: [], now: Date(), unit: .celsius,
                                          identify: identify)
    }

    private var fake: FakeIdentities { FakeIdentities([Self.claude, Self.screen, Self.web, Self.tool]) }

    // MARK: - Content

    func testTheCPUPopoverRowsShowTheResolvedNamesKeysAndMarks() {
        let apps = cpu([processes(Self.records())], identify: fake.identify).apps
        XCTAssertEqual(apps.map(\.name), ["Claude", "Screen display", "Web pages", "yes", "mystery"], "Busiest five, display names")
        XCTAssertEqual(apps.map(\.key), [Self.claude.key, Self.screen.key, Self.web.key, Self.tool.key, "process:mystery"])
        XCTAssertEqual(apps.map(\.mark), [nil, "System", nil, "Tool", nil])
        XCTAssertEqual(apps.map(\.value), ["40%", "30%", "20%", "10%", "5.0%"], "Values are unchanged")
        XCTAssertTrue(apps[0].icon === Self.appIcon && apps[1].icon === Self.gear && apps[2].icon === Self.globe
                      && apps[3].icon === Self.terminal, "Each row carries its identity's icon")
        XCTAssertNil(apps[4].icon, "An ungrouped record without an identity has no icon of its own")
    }

    func testTheMemoryPopoverRowsShowTheResolvedNamesKeysAndMarks() {
        let apps = memory([processes(Self.records())], identify: fake.identify).apps
        XCTAssertEqual(apps.map(\.name), ["Claude", "Screen display", "Web pages", "yes", "mystery"], "Largest five, display names")
        XCTAssertEqual(apps.map(\.key), [Self.claude.key, Self.screen.key, Self.web.key, Self.tool.key, "process:mystery"])
        XCTAssertEqual(apps.map(\.mark), [nil, "System", nil, "Tool", nil])
        XCTAssertEqual(apps.first?.value, SystemInfo.format(900 << 20, style: ByteUnit.binary.countStyle))
        XCTAssertTrue(apps[1].icon === Self.gear)
    }

    func testTheBatteryPopoverRowsShowTheResolvedNamesKeysAndMarks() {
        let apps = battery([processes(Self.records())], identify: fake.identify).apps
        XCTAssertEqual(apps.map(\.name), ["Claude", "Screen display", "Web pages"], "Busiest three, display names")
        XCTAssertEqual(apps.map(\.key), [Self.claude.key, Self.screen.key, Self.web.key])
        XCTAssertEqual(apps.map(\.mark), [nil, "System", nil])
        XCTAssertEqual(apps.map(\.value), ["40%", "30%", "20%"])
        XCTAssertEqual(apps.map(\.fraction), [1, 0.75, 0.5])
        XCTAssertTrue(apps[0].icon === Self.appIcon)
    }

    func testWithoutAnIdentitySourceRowsKeepTheirRawNames() {
        let records = Self.records()
        XCTAssertEqual(cpu([processes(records)], identify: nil).apps.map(\.name),
                       ["Claude Helper (Renderer)", "WindowServer", "com.apple.WebKit.WebContent", "yes", "mystery"])
        XCTAssertEqual(memory([processes(records)], identify: nil).apps.map(\.mark), [nil, nil, nil, nil, nil])
        XCTAssertEqual(battery([processes(records)], identify: nil).apps.map(\.name),
                       ["Claude Helper (Renderer)", "WindowServer", "com.apple.WebKit.WebContent"])
        XCTAssertEqual(cpu([processes(records)], identify: nil).apps.first?.key, Self.claude.key, "The group key is still the row's key")
    }

    func testANamelessRecordIsStillLeftOutWhenItHasAnIdentity() {
        let records = [Self.record(" \n", 50, rss: 1 << 30, pid: 1, key: Self.screen.key, kind: .system), Self.record("Mail", 1, rss: 1 << 20, pid: 2)]
        XCTAssertEqual(cpu([processes(records)], identify: fake.identify).apps.map(\.name), ["Mail"])
        XCTAssertEqual(memory([processes(records)], identify: fake.identify).apps.map(\.name), ["Mail"])
        XCTAssertEqual(battery([processes(records)], identify: fake.identify).apps.map(\.name), ["Mail"])
    }

    func testTheWaitingWordsAreUnchangedWithAnIdentitySource() {
        let failed = frame(.processDetail, .processes, .unavailable(.failed))
        XCTAssertEqual(cpu([], identify: fake.identify).appsStatus, "Measuring…")
        XCTAssertEqual(cpu([failed], identify: fake.identify).appsStatus, "Not available")
        XCTAssertEqual(memory([], identify: fake.identify).appsStatus, "Measuring…")
        XCTAssertEqual(memory([failed], identify: fake.identify).appsStatus, "Not available")
        let none = frame(.processDetail, .processes, .available(.processes(ProcessDetail(records: [])!)))
        XCTAssertEqual(cpu([none], identify: fake.identify).appsStatus, "No processes reported")
        XCTAssertEqual(memory([none], identify: fake.identify).appsStatus, "No processes reported")
        XCTAssertEqual(battery([failed], identify: fake.identify).apps, [])
    }

    func testAGroupedAppKeepsItsTrailWhenOneOfItsPidsChanges() {
        let before = [Self.record("Claude Helper", 10, rss: 1 << 30, pid: 10, key: Self.claude.key, kind: .app, count: 3)]
        let after = [Self.record("Claude", 12, rss: 2 << 30, pid: 99, key: Self.claude.key, kind: .app, count: 2)]
        let cpuTrails = CPUPopoverContent.trails(CPUPopoverContent.trails([:], records: before), records: after)
        XCTAssertEqual(cpuTrails, [Self.claude.key: [10, 12]], "The trail is keyed by the group key")
        XCTAssertEqual(cpu([processes(after)], trails: cpuTrails, identify: fake.identify).apps.first?.trail, [10, 12])
        let memoryTrails = MemoryPopoverContent.trails(MemoryPopoverContent.trails([:], records: before), records: after)
        XCTAssertEqual(memoryTrails, [Self.claude.key: [Double(1 << 30), Double(2 << 30)]])
        XCTAssertEqual(memory([processes(after)], trails: memoryTrails, identify: fake.identify).apps.first?.trail,
                       [Double(1 << 30), Double(2 << 30)])
        // Ungrouped records keep the pid-and-name keys, so a reused pid still starts over.
        let plain = CPUPopoverContent.trails(CPUPopoverContent.trails([:], records: [Self.record("Safari", 5, pid: 1)]),
                                             records: [Self.record("Mail", 2, pid: 1)])
        XCTAssertEqual(plain, ["1 Mail": [2]])
    }

    // MARK: - Views

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        let found = descendants(root).first { $0.accessibilityIdentifier() == id }
        if found == nil { XCTFail("No view \(id)", file: file, line: line) }
        return found
    }
    private func text(_ root: NSView, _ id: String) -> String? { (find(root, id) as? NSTextField)?.stringValue }
    private func visible(_ view: NSView?) -> Bool {
        var current = view
        while let v = current { if v.isHidden { return false }; current = v.superview }
        return view != nil
    }
    private func image(_ root: NSView, _ id: String) -> NSImage? { (find(root, id) as? NSImageView)?.image }

    /// The views of the three popovers, each with its id prefix, row count and a way to show rows.
    private func popovers(_ records: [ProcessRecord], identify: @escaping (ProcessRecord) -> ProcessIdentity)
        -> [(prefix: String, view: NSView, rows: Int)] {
        let cpuView = CPUPopoverView(version: "1")
        cpuView.render(cpu([processes(records)], identify: identify))
        let memoryView = MemoryPopoverView(version: "1")
        memoryView.render(memory([processes(records)], identify: identify))
        let batteryView = BatteryPopoverView(version: "1")
        var content = battery([processes(records)], identify: identify)
        content.percent = "80%"
        batteryView.render(content)
        return [("cpu.popover", cpuView, 5), ("memory.popover", memoryView, 5), ("battery.popover", batteryView, 3)]
    }

    func testEachPopoverRowShowsTheNameTheBadgeAndTheIcon() {
        for (prefix, view, rows) in popovers(Self.records(), identify: fake.identify) {
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(text(view, "\(prefix).app.0.name"), "Claude", prefix)
            XCTAssertEqual(text(view, "\(prefix).app.1.name"), "Screen display", prefix)
            XCTAssertEqual(text(view, "\(prefix).app.1.mark"), "System", prefix)
            XCTAssertTrue(visible(find(view, "\(prefix).app.1.mark")), "\(prefix): a system row shows its badge")
            XCTAssertFalse(visible(find(view, "\(prefix).app.0.mark")), "\(prefix): an app row shows no badge")
            XCTAssertFalse(visible(find(view, "\(prefix).app.2.mark")), "\(prefix): Web pages shows no badge")
            XCTAssertTrue(image(view, "\(prefix).app.0.icon") === Self.appIcon, "\(prefix): the app's own icon")
            XCTAssertTrue(image(view, "\(prefix).app.1.icon") === Self.gear, "\(prefix): the system row's symbol")
            XCTAssertTrue(image(view, "\(prefix).app.2.icon") === Self.globe, "\(prefix): the Web pages symbol")
            if rows == 5 {
                XCTAssertEqual(text(view, "\(prefix).app.3.mark"), "Tool", prefix)
                XCTAssertTrue(visible(find(view, "\(prefix).app.3.mark")), "\(prefix): a tool row shows its badge")
                XCTAssertNotNil(image(view, "\(prefix).app.4.icon"), "\(prefix): a row without an identity icon keeps a placeholder")
            }
        }
    }

    func testAShorterListLeavesNoBadgeOrIconBehind() {
        let identify = fake.identify
        let cpuView = CPUPopoverView(version: "1")
        cpuView.render(cpu([processes(Self.records())], identify: identify))
        cpuView.render(cpu([processes([Self.record("Mail", 1, pid: 2)])], identify: identify))
        XCTAssertEqual(text(cpuView, "cpu.popover.app.0.name"), "Mail")
        XCTAssertFalse(visible(find(cpuView, "cpu.popover.app.0.mark")), "The new row has no badge")
        XCTAssertFalse(image(cpuView, "cpu.popover.app.0.icon") === Self.appIcon, "The old icon is gone")
        XCTAssertFalse(visible(find(cpuView, "cpu.popover.app.1.mark")), "A hidden row hides its badge")
        XCTAssertNil(image(cpuView, "cpu.popover.app.1.icon"), "A hidden row keeps no icon")
    }

    /// Review r1 rule of step 5: the badge shows only beside the whole name.
    func testANameIsNeverCutShortForItsBadge() {
        var shown: [String: Set<Bool>] = [:]
        let room = ["cpu.popover": CPUPopoverView.nameRoom, "memory.popover": MemoryPopoverView.nameRoom,
                    "battery.popover": BatteryPopoverView.nameRoom]
        for length in stride(from: 2, through: 60, by: 2) {
            let name = String(repeating: "Wm", count: length / 2)
            let long = ProcessIdentity(key: Self.screen.key, name: name, mark: "System", icon: Self.gear, kind: .system, isRunningApp: false)
            let identify = { (record: ProcessRecord) in record.groupKey == long.key ? long : PopoverParts.rawIdentity(record) }
            let records = [Self.record("WindowServer", 30, rss: 1 << 30, pid: 1, key: long.key, kind: .system)]
            for (prefix, view, _) in popovers(records, identify: identify) {
                view.layoutSubtreeIfNeeded()
                guard let field = find(view, "\(prefix).app.0.name") as? NSTextField else { continue }
                let badge = visible(find(view, "\(prefix).app.0.mark"))
                shown[prefix, default: []].insert(badge)
                if badge, let mark = find(view, "\(prefix).app.0.mark")?.superview {
                    XCTAssertGreaterThanOrEqual(field.frame.width + 0.5, field.intrinsicContentSize.width,
                                                "\(prefix): \"\(name)\" is cut short while its badge shows")
                    // Stack spacing is between alignment rects; a label's frame reaches past its text.
                    XCTAssertEqual(mark.alignmentRect(forFrame: mark.frame).minX - field.alignmentRect(forFrame: field.frame).maxX, 4,
                                   accuracy: 0.5, "\(prefix): the badge sits right after the name")
                }
                XCTAssertEqual(field.superview?.frame.width ?? 0, room[prefix] ?? -1, accuracy: 0.5,
                               "\(prefix): the room the view counts is the width its name and badge get")
            }
        }
        for prefix in ["cpu.popover", "memory.popover", "battery.popover"] {
            XCTAssertEqual(shown[prefix], [true, false], "\(prefix): a short name keeps its badge and a long one drops it")
        }
    }

    // MARK: - CPU text menu

    private func menuRows(_ module: CPUModule, _ records: [ProcessRecord]) -> [String] {
        let rows = module.render([frame(.cpuFast, .cpu, .available(CPUPopoverTests.cpu())), processes(records)]).menuRows
        guard let start = rows.firstIndex(of: "Top processes:") else { return [] }
        return Array(rows[(start + 1)...]).filter { $0.contains("\t") }
    }

    func testTheTextMenuShowsTheSameNamesAsTheCPUPopover() {
        let records = Self.records()
        let identify = fake.identify
        let rows = menuRows(CPUModule(driver: NoReads(), identify: identify), records)
        XCTAssertEqual(rows, ["Claude\t40.0%", "Screen display\t30.0%", "Web pages\t20.0%", "yes\t10.0%", "mystery\t5.0%"])
        let names = rows.map { String($0.split(separator: "\t")[0]) }
        XCTAssertEqual(Array(names.map { Array($0.utf8) }), cpu([processes(records)], identify: identify).apps.map { Array($0.name.utf8) },
                       "The text menu and the popover name each row the same, byte for byte")
        XCTAssertEqual(menuRows(CPUModule(driver: NoReads()), records).first, "Claude Helper (Renderer)\t40.0%",
                       "Without an identity source the raw names stay")
    }

    func testTheTextMenuStillCutsALongDisplayNameAt28Characters() {
        let long = ProcessIdentity(key: Self.claude.key, name: "A Remarkably Long Application Name", mark: nil, icon: nil, kind: .app,
                                   isRunningApp: true)
        let identify = { (record: ProcessRecord) in record.groupKey == long.key ? long : PopoverParts.rawIdentity(record) }
        let rows = menuRows(CPUModule(driver: NoReads(), identify: identify), [Self.record("Claude", 40, pid: 1, key: long.key, kind: .app)])
        XCTAssertEqual(rows, ["A Remarkably Long Applicati…\t40.0%"])
    }

    // MARK: - Wiring

    private final class NoReads: ModuleDriving {
        func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] { [] }
        func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] { [] }
    }

    func testTheModulesPassTheIdentitySourceToTheCPUTextMenu() {
        let identify = fake.identify
        let modules = AppDelegate.makeModules(driver: NoReads(), identify: identify)
        guard let cpu = modules.first as? CPUModule else { return XCTFail("The CPU module comes first") }
        XCTAssertEqual(menuRows(cpu, Self.records()).first, "Claude\t40.0%")
    }

    /// The three popovers made by `AppDelegate`, fed by a runtime of fake sources.
    private final class Fixture {
        var now: Double = 30
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        init() { for source in sources { source.now = { [weak self] in self?.now ?? 0 } } }
        /// Answers every pending read: the process list with `records`, anything else as unsupported.
        func drain(_ records: [ProcessRecord]) {
            for _ in 0..<4 {
                runtime.pulse()
                for fake in sources {
                    for index in fake.requests.indices where !fake.finished.contains(index) {
                        fake.finished.insert(index)
                        let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                        let samples = request.metrics.map {
                            MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                        }
                        let details = request.details.map { kind in
                            DetailSample(kind: kind, state: kind == .processes ? .available(PopoverProcessIdentityTests.detail(records))
                                            : .unavailable(.unsupported),
                                         capturedAt: now, displayTime: wall, completeness: .complete)!
                        }
                        _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
                    }
                }
            }
            runtime.pulse()
        }
    }

    func testTheAppDelegatePopoversUseTheIdentitySource() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let identify = fake.identify
        let made = AppDelegate.makeModules(driver: f.runtime, identify: nil).compactMap {
            AppDelegate.popover(for: $0, runtime: f.runtime, commands: { nil }, history: { [] }, actions: PopoverActions(),
                                version: "1", naming: ProcessNaming(record: identify, pid: PopoverParts.rawIdentity(pid:name:),
                                                                    showing: { _, _ in }))
        }
        let checked: [(ModulePopover, String)] = made.compactMap { popover in
            switch popover {
            case is CPUPopoverController: return (popover, "cpu.popover")
            case is MemoryPopoverController: return (popover, "memory.popover")
            case is BatteryPopoverController: return (popover, "battery.popover")
            default: return nil
            }
        }
        XCTAssertEqual(checked.count, 3)
        for (popover, prefix) in checked {
            f.now += 10 // Issue #429: the process list is read every 10 s
            popover.attach()
            f.drain(Self.records())
            XCTAssertEqual(text(popover.contentView, "\(prefix).app.1.name"), "Screen display", prefix)
            XCTAssertEqual(text(popover.contentView, "\(prefix).app.1.mark"), "System", prefix)
            popover.detach()
        }
    }
}

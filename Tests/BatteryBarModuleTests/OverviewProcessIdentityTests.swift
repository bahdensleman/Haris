import AppKit
import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// B7 step 5 (Issue #469): the Overview process cards show the resolver's names, marks and icons.
/// Synthetic deliveries and a fake identity source only: never the Mac's real processes or apps.
final class OverviewProcessIdentityTests: XCTestCase {
    private static let wall = Date(timeIntervalSince1970: 1_000)

    private final class FakeIdentities {
        let zoom = NSImage(size: NSSize(width: 16, height: 16))
        let gear = NSImage(size: NSSize(width: 16, height: 16))
        let globe = NSImage(size: NSSize(width: 16, height: 16))
        let terminal = NSImage(size: NSSize(width: 16, height: 16))
        let other = NSImage(size: NSSize(width: 16, height: 16))
        var calls = 0
        var received: [ProcessRecord] = []

        func identity(_ record: ProcessRecord) -> ProcessIdentity {
            calls += 1
            received.append(record)
            let key = record.groupKey ?? "process:" + record.rawExecutableName
            switch key {
            case "/Applications/zoom.us.app":
                return ProcessIdentity(key: key, name: "Zoom Workplace", mark: nil, icon: zoom, kind: .app, isRunningApp: true)
            case "system:web-pages":
                return ProcessIdentity(key: key, name: "Web pages", mark: nil, icon: globe, kind: .webContent, isRunningApp: false)
            case "system:window-server":
                return ProcessIdentity(key: key, name: "Screen display", mark: "System", icon: gear, kind: .system, isRunningApp: false)
            case "process:/usr/local/bin/yes":
                return ProcessIdentity(key: key, name: "yes", mark: "Tool", icon: terminal, kind: .tool, isRunningApp: false)
            default:
                return ProcessIdentity(key: key, name: "Other " + record.rawExecutableName, mark: nil, icon: other, kind: .other,
                                       isRunningApp: false)
            }
        }
    }

    private final class Fixture {
        var now = 10.0
        var queued: [() -> Void] = []
        let identities = FakeIdentities()
        let sources = SourceID.allCases.map(FakeSource.init)
        let history = HistoryBuffer()
        let identified: Bool
        init(identified: Bool = true) { self.identified = identified }
        lazy var service = MonitoringService(sources: sources, clock: { [unowned self] in now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in {} },
                                                 clock: { [unowned self] in now }, history: history)
        lazy var controller = OverviewController(runtime: runtime, clock: { [unowned self] in now },
            deliverOnMain: { [unowned self] in queued.append($0) },
            identify: identified ? { [unowned self] in identities.identity($0) } : nil)
        func start() {
            // Wide enough that every badge fits beside its full name.
            controller.view.frame = NSRect(x: 0, y: 0, width: 1096, height: 860)
            controller.attach(); flush()
        }
        func flush() { while !queued.isEmpty { let work = queued; queued.removeAll(); work.forEach { $0() } } }
        func cleanup() { controller.detach(); runtime.shutdown(); flush() }
    }

    private struct Row: Equatable {
        let name: String
        let value: String
        let mark: String?
        let icon: NSImage?
    }

    /// A view by its plain identifier (rows carry no accessibility identifiers).
    private func view(_ root: NSView, _ id: String) -> NSView? { ovAll(root).first { $0.identifier?.rawValue == id } }

    /// The visible rows of one card, read from their own name, value, badge and icon views.
    private func rows(_ root: NSView, _ kind: String) -> [Row] {
        (0..<5).compactMap { index in
            guard let row = view(root, "overview.\(kind).row.\(index)"), ovShown(row) else { return nil }
            func text(_ id: String) -> String? {
                (view(row, id).flatMap { ovShown($0) ? $0 : nil } as? NSTextField)?.stringValue
            }
            let icon = view(row, "overview.process.icon").flatMap { ovShown($0) ? $0 : nil } as? NSImageView
            return Row(name: text("overview.process.name") ?? "", value: text("overview.process.value") ?? "",
                       mark: text("overview.process.mark"), icon: icon?.image)
        }
    }

    private func record(_ hint: String, cpu: Double, rss: UInt64, pid: Int32, key: String?, kind: ProcessKind?,
                        count: Int = 1) -> ProcessRecord {
        ProcessRecord(rawExecutableName: hint, cpuPercent: FiniteNumber(cpu)!, rssBytes: rss, pid: pid, groupKey: key,
                      kind: kind, processCount: count)!
    }

    private lazy var records: [ProcessRecord] = [
        record("zoom.us", cpu: 82, rss: 900 << 20, pid: 11, key: "/Applications/zoom.us.app", kind: .app, count: 3),
        record("WebKit", cpu: 31, rss: 700 << 20, pid: 21, key: "system:web-pages", kind: .webContent, count: 2),
        record("WindowServer", cpu: 22, rss: 300 << 20, pid: 31, key: "system:window-server", kind: .system),
        record("yes", cpu: 9, rss: 1 << 20, pid: 41, key: "process:/usr/local/bin/yes", kind: .tool),
        record("Idle", cpu: 1, rss: 2 << 20, pid: 51, key: nil, kind: nil),
    ]

    private func cpu(at: Double) -> MonitoringDelivery {
        let sample = MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
            state: .available(FiniteNumber(25)!), capturedAt: at, displayTime: Self.wall)!
        return MonitoringDelivery(source: .cpuFast, acquisitionID: UInt64(at), generation: 0, samples: [sample], details: [])!
    }
    private func processes(at: Double) -> MonitoringDelivery {
        let detail = ProcessDetail(records: records, memoryRecords: records.filter { $0.rawExecutableName != "Idle" })!
        let sample = DetailSample(kind: .processes, state: .available(.processes(detail)), capturedAt: at,
                                  displayTime: Self.wall, completeness: .complete)!
        return MonitoringDelivery(source: .processDetail, acquisitionID: UInt64(at), generation: 0, samples: [], details: [sample])!
    }
    private func deliver(_ f: Fixture, at: Double = 10) {
        f.now = at
        f.controller.receive(category: .cpu, frames: [cpu(at: at), processes(at: at)]); f.flush()
        f.controller.view.layoutSubtreeIfNeeded()
    }
    private func pressShowAll(_ root: NSView) {
        guard let card = ovFind(root, "overview.card.cpu"),
              let button = ovAll(card).compactMap({ $0 as? NSButton }).first(where: { ovShown($0) && $0.title == "Show all 5" }),
              let action = button.action, let target = button.target as? NSObject else { return XCTFail("Missing Show all 5") }
        _ = target.perform(action, with: button)
    }

    func testCPURowsShowTheResolvedNamesMarksAndIcons() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); deliver(f)
        let ids = f.identities
        XCTAssertEqual(rows(f.controller.view, "cpu"), [
            Row(name: "Zoom Workplace", value: "82%", mark: nil, icon: ids.zoom),
            Row(name: "Web pages", value: "31%", mark: nil, icon: ids.globe),
            Row(name: "Screen display", value: "22%", mark: "System", icon: ids.gear),
        ], "three rows by default, in CPU order, with display names, badges and icons")
        pressShowAll(f.controller.view)
        let all = rows(f.controller.view, "cpu")
        XCTAssertEqual(all.map(\.name), ["Zoom Workplace", "Web pages", "Screen display", "yes", "Other Idle"])
        XCTAssertEqual(all.map(\.value), ["82%", "31%", "22%", "9%", "1%"])
        XCTAssertEqual(all.map(\.mark), [nil, nil, "System", "Tool", nil])
        XCTAssertTrue(zip(all.compactMap(\.icon), [ids.zoom, ids.globe, ids.gear, ids.terminal, ids.other]).allSatisfy { $0 === $1 },
                      "each row draws its own identity's icon object")
        XCTAssertEqual(all.compactMap(\.icon).count, 5)
    }

    func testMemoryRowsShowTheResolvedNamesMarksAndIcons() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); deliver(f)
        let memory = rows(f.controller.view, "memory")
        XCTAssertEqual(memory.map(\.name), ["Zoom Workplace", "Web pages", "Screen display"], "RSS order, display names")
        XCTAssertEqual(memory.map(\.mark), [nil, nil, "System"])
        XCTAssertEqual(memory.map(\.value), [Fmt.bytes(900 << 20, unit: .binary), Fmt.bytes(700 << 20, unit: .binary),
                                             Fmt.bytes(300 << 20, unit: .binary)], "values unchanged")
        XCTAssertTrue(memory.first?.icon === f.identities.zoom)
        XCTAssertTrue(memory.last?.icon === f.identities.gear)
    }

    func testTheControllerKeepsTheGroupFieldsWhenItCleansNames() throws {
        let f = Fixture(); defer { f.cleanup() }; f.start(); deliver(f)
        let zoom = try XCTUnwrap(f.identities.received.first { $0.rawExecutableName == "zoom.us" })
        XCTAssertEqual(zoom.pid, 11)
        XCTAssertEqual(zoom.groupKey, "/Applications/zoom.us.app")
        XCTAssertEqual(zoom.kind, .app)
        XCTAssertEqual(zoom.processCount, 3)
        XCTAssertEqual(zoom.rssBytes, 900 << 20)
    }

    func testIdentitiesAreAskedOncePerDeliveryNotOnSilentRenders() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); deliver(f)
        let first = f.identities.calls
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThanOrEqual(first, 5, "one question per row key, shared by both cards")
        f.controller.selectWindow(.fiveMinutes)
        f.controller.selectWindow(.oneMinute)
        pressShowAll(f.controller.view)
        XCTAssertEqual(f.identities.calls, first, "re-rendering the same list asks nothing again")
        deliver(f, at: 11)
        XCTAssertGreaterThan(f.identities.calls, first, "a new list is named afresh")
        XCTAssertEqual(rows(f.controller.view, "cpu").first?.name, "Zoom Workplace")
    }

    func testAShorterListLeavesNoIconBehind() {
        let f = Fixture(); defer { f.cleanup() }; f.start(); deliver(f)
        pressShowAll(f.controller.view)
        XCTAssertEqual(rows(f.controller.view, "cpu").count, 5)
        records = Array(records.prefix(2))
        deliver(f, at: 11)
        XCTAssertEqual(rows(f.controller.view, "cpu").map(\.name), ["Zoom Workplace", "Web pages"])
        for index in 2..<5 {
            let row = view(f.controller.view, "overview.cpu.row.\(index)")
            XCTAssertFalse(row.map(ovShown) ?? false, "row \(index) is hidden with its icon")
            let icon = row.flatMap { view($0, "overview.process.icon") } as? NSImageView
            XCTAssertNil(icon?.image, "row \(index) keeps no old icon")
            XCTAssertEqual(icon?.isHidden, true)
        }
    }

    func testWithoutAnIdentitySourceRowsShowTheirOwnNamesAsBefore() {
        let f = Fixture(identified: false); defer { f.cleanup() }; f.start(); deliver(f)
        let shown = rows(f.controller.view, "cpu")
        XCTAssertEqual(shown.map(\.name), ["zoom.us", "WebKit", "WindowServer"])
        XCTAssertEqual(shown.map(\.mark), [nil, nil, nil])
        XCTAssertEqual(shown.compactMap(\.icon).count, 0)
        XCTAssertEqual(f.identities.calls, 0)
    }

    func testANameIsNeverCutShortForItsBadge() throws {
        let ids = FakeIdentities()
        var badges = 0
        for width in [756.0, 856, 1096] {
            let page = OverviewView()
            page.frame = NSRect(x: 0, y: 0, width: width, height: 760)
            page.identify = { ids.identity($0) }
            let detail = try XCTUnwrap(ProcessDetail(records: records, memoryRecords: records.filter { $0.rawExecutableName != "Idle" }))
            page.setCPUProcesses(detail)
            page.setMemoryDetails(nil, processes: detail)
            page.layoutSubtreeIfNeeded()
            for kind in ["cpu", "memory"] {
                for index in 0..<3 {
                    let row = try XCTUnwrap(view(page, "overview.\(kind).row.\(index)"))
                    let name = try XCTUnwrap(view(row, "overview.process.name") as? NSTextField)
                    let value = try XCTUnwrap(view(row, "overview.process.value") as? NSTextField)
                    let badge = try XCTUnwrap(view(row, "overview.process.mark")?.superview)
                    let full = OverviewMetrics.width(name.stringValue, name.font)
                    let tag = "\(Int(width)) \(kind) \(name.stringValue)"
                    if full <= value.frame.minX - 8 - name.frame.minX {
                        XCTAssertGreaterThanOrEqual(name.frame.width, full, "\(tag): a name with room is shown whole, badge or not")
                    }
                    if ovShown(badge) {
                        badges += 1
                        XCTAssertGreaterThanOrEqual(name.frame.width, full, "\(tag): a badge never cuts the name")
                        XCTAssertLessThanOrEqual(badge.frame.maxX, value.frame.minX, "\(tag): the badge stays clear of the value")
                    }
                }
            }
        }
        XCTAssertGreaterThan(badges, 0, "wide cards still show the System badge")
    }

    func testTheWindowPassesItsIdentitySourceToTheOverview() throws {
        let ids = FakeIdentities()
        let service = MonitoringService(sources: SourceID.allCases.map(FakeSource.init), clock: { 10 })
        let runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in {} }, clock: { 10 }, history: HistoryBuffer())
        var root: NSView?
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 10 }, deliverOnMain: { $0() },
            identify: { ids.identity($0) })
        defer { window.shutdown(); runtime.shutdown() }
        window.open()
        let page = try XCTUnwrap(ovAll(try XCTUnwrap(root)).first { $0 is OverviewView } as? OverviewView)
        XCTAssertEqual(page.identify?(records[0]).name, "Zoom Workplace", "the window's source reaches the Overview cards")
        XCTAssertEqual(ids.calls, 1)
    }
}

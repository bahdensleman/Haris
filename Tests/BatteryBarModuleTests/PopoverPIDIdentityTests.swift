import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// B7 step 7 (Issue #475): the GPU and network popovers know only a pid and a kernel name per
/// row; they group an app's helpers before the top-three cut and show what the identity source
/// says. Rates and identities are synthetic; nothing here reads the owner's processes or apps.
final class PopoverPIDIdentityTests: XCTestCase {
    private static let claudeIcon = NSImage(size: NSSize(width: 16, height: 16))
    private static let safariIcon = NSImage(size: NSSize(width: 16, height: 16))
    private static let gear = NSImage(size: NSSize(width: 16, height: 16))
    private static let terminal = NSImage(size: NSSize(width: 16, height: 16))

    private static let claude = ProcessIdentity(key: "/Applications/Claude.app", name: "Claude", mark: nil, icon: claudeIcon,
                                                kind: .app, isRunningApp: true)
    private static let safari = ProcessIdentity(key: "/Applications/Safari.app", name: "Safari", mark: nil, icon: safariIcon,
                                                kind: .app, isRunningApp: true)
    private static let screen = ProcessIdentity(key: "system:windowserver", name: "Screen display", mark: "System", icon: gear,
                                                kind: .system, isRunningApp: false)
    private static let tool = ProcessIdentity(key: "process:/usr/local/bin/yes", name: "yes", mark: "Tool", icon: terminal,
                                              kind: .tool, isRunningApp: false)

    /// Pids 10 and 11 are two processes of Claude; 20 is WindowServer, 30 a tool, 40 Safari; 50 is unknown.
    private final class FakeNaming {
        var calls: [String] = []
        var shown: [(list: String, pids: Set<Int32>)] = []
        let known: [Int32: ProcessIdentity] = [10: claude, 11: claude, 20: screen, 30: tool, 40: safari]
        func identify(_ pid: Int32, _ name: String) -> ProcessIdentity {
            calls.append("\(pid) \(name)")
            return known[pid] ?? PopoverParts.rawIdentity(pid: pid, name: name)
        }
        var naming: ProcessNaming {
            ProcessNaming(record: PopoverParts.rawIdentity, pid: { self.identify($0, $1) }, showing: { self.shown.append(($0, $1)) })
        }
    }

    private static func gpuRates() -> [GPUAppRate] {
        [GPUAppRate(pid: 10, name: "Claude Helper (GPU)", percent: 30), GPUAppRate(pid: 40, name: "Safari", percent: 50),
         GPUAppRate(pid: 11, name: "Claude", percent: 25), GPUAppRate(pid: 30, name: "yes", percent: 40),
         GPUAppRate(pid: 20, name: "WindowServer", percent: 10), GPUAppRate(pid: 50, name: "mystery", percent: 5)]
    }
    private static func networkRates() -> [NetworkAppRate] {
        [NetworkAppRate(pid: 10, name: "Claude Helper", downRate: 3_000, upRate: 1_000), NetworkAppRate(pid: 40, name: "Safari", downRate: 5_000, upRate: 0),
         NetworkAppRate(pid: 11, name: "Claude", downRate: 2_000, upRate: 500), NetworkAppRate(pid: 30, name: "yes", downRate: 0, upRate: 4_000),
         NetworkAppRate(pid: 20, name: "WindowServer", downRate: 100, upRate: 0)]
    }

    private func gpu(_ apps: GPUAppsSample?, identify: ((Int32, String) -> ProcessIdentity)?) -> GPUPopoverContent {
        guard let identify else { return GPUPopoverContent.make(gpu: [], history: [], now: 1_000, unit: .binary, apps: apps) }
        return GPUPopoverContent.make(gpu: [], history: [], now: 1_000, unit: .binary, apps: apps, identify: identify)
    }
    private func network(_ apps: NetworkAppsSample, identify: ((Int32, String) -> ProcessIdentity)?) -> NetworkPopoverContent {
        guard let identify else {
            return NetworkPopoverContent.make(network: [], history: ([], []), now: 1_000, unit: .bytes, latency: nil, router: nil, apps: apps)
        }
        return NetworkPopoverContent.make(network: [], history: ([], []), now: 1_000, unit: .bytes, latency: nil, router: nil, apps: apps,
                                          identify: identify)
    }

    // MARK: - Content

    func testTheGPUListGroupsAnAppsProcessesBeforeTheCut() {
        let fake = FakeNaming()
        let apps = gpu(.rates(Self.gpuRates()), identify: fake.identify).apps
        XCTAssertEqual(apps.map(\.name), ["Claude", "Safari", "yes"], "Claude's two processes (30 + 25) outrank Safari")
        XCTAssertEqual(apps.map(\.value), ["55%", "50%", "40%"], "The row's share is the sum")
        XCTAssertEqual(apps.map(\.key), [Self.claude.key, Self.safari.key, Self.tool.key])
        XCTAssertEqual(apps.map(\.mark), [nil, nil, "Tool"])
        XCTAssertTrue(apps[0].icon === Self.claudeIcon && apps[2].icon === Self.terminal)
        XCTAssertEqual(apps.first?.pid, 10, "The busiest member's pid")
        let later = gpu(.rates([GPUAppRate(pid: 10, name: "Claude Helper (GPU)", percent: 5), GPUAppRate(pid: 11, name: "Claude", percent: 35)]),
                        identify: FakeNaming().identify).apps
        XCTAssertEqual(later.first?.pid, 11, "A later member that is busier gives the row its pid")
        XCTAssertEqual(Set(fake.calls).count, fake.calls.count, "Each (pid, name) is asked once")
    }

    func testTheNetworkListGroupsAnAppsProcessesBeforeTheCut() {
        let fake = FakeNaming()
        let apps = network(.rates(Self.networkRates()), identify: fake.identify).apps
        XCTAssertEqual(apps.map(\.name), ["Claude", "Safari", "yes"], "Claude's two processes (4000 + 2500) outrank Safari")
        XCTAssertEqual(apps.map(\.down), [Fmt.rate(5_000, unit: .bytes), Fmt.rate(5_000, unit: .bytes), Fmt.rate(0, unit: .bytes)])
        XCTAssertEqual(apps.map(\.up), [Fmt.rate(1_500, unit: .bytes), Fmt.rate(0, unit: .bytes), Fmt.rate(4_000, unit: .bytes)])
        XCTAssertEqual(apps.map(\.fraction), [1, 5_000.0 / 6_500, 4_000.0 / 6_500])
        XCTAssertEqual(apps.map(\.key), [Self.claude.key, Self.safari.key, Self.tool.key])
        XCTAssertEqual(apps.map(\.mark), [nil, nil, "Tool"])
        XCTAssertTrue(apps[0].icon === Self.claudeIcon)
    }

    func testASystemRowCarriesItsMark() {
        let fake = FakeNaming()
        let gpuApps = gpu(.rates([GPUAppRate(pid: 20, name: "WindowServer", percent: 10)]), identify: fake.identify).apps
        XCTAssertEqual(gpuApps.map(\.name), ["Screen display"])
        XCTAssertEqual(gpuApps.map(\.mark), ["System"])
        let networkApps = network(.rates([NetworkAppRate(pid: 20, name: "WindowServer", downRate: 10, upRate: 0)]), identify: fake.identify).apps
        XCTAssertEqual(networkApps.map(\.mark), ["System"])
        XCTAssertTrue(networkApps.first?.icon === Self.gear)
    }

    func testWithoutAnIdentitySourceEachProcessKeepsItsRow() {
        XCTAssertEqual(gpu(.rates(Self.gpuRates()), identify: nil).apps.map(\.name), ["Safari", "yes", "Claude Helper (GPU)"])
        XCTAssertEqual(network(.rates(Self.networkRates()), identify: nil).apps.map(\.name), ["Safari", "Claude Helper", "yes"],
                       "Ties keep nettop's order")
        XCTAssertEqual(gpu(.rates(Self.gpuRates()), identify: nil).apps.map(\.mark), [nil, nil, nil])
    }

    func testTheWaitingWordsAreUnchangedWithAnIdentitySource() {
        let identify = FakeNaming().identify
        XCTAssertEqual(gpu(nil, identify: identify).appsStatus, "Measuring…")
        XCTAssertEqual(gpu(.measuring, identify: identify).appsStatus, "Measuring…")
        XCTAssertEqual(gpu(.unavailable, identify: identify).appsStatus, "Not available")
        XCTAssertEqual(gpu(.rates([GPUAppRate(pid: 10, name: "Claude", percent: 0)]), identify: identify).appsStatus, "No GPU activity")
        XCTAssertEqual(network(.measuring, identify: identify).appsStatus, "Measuring…")
        XCTAssertEqual(network(.unavailable, identify: identify).appsStatus, "Not available")
        XCTAssertEqual(network(.rates([NetworkAppRate(pid: 10, name: "Claude", downRate: 0, upRate: 0)]), identify: identify).appsStatus,
                       "No traffic")
    }

    func testANamelessGPUProcessIsStillLeftOut() {
        let apps = gpu(.rates([GPUAppRate(pid: 20, name: " \n", percent: 90), GPUAppRate(pid: 50, name: "Mail", percent: 1)]),
                       identify: FakeNaming().identify).apps
        XCTAssertEqual(apps.map(\.name), ["Mail"])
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

    /// Both views showing the same rows, with the room each counts for a name and its badge.
    private func views(gpu gpuRates: [GPUAppRate], network networkRates: [NetworkAppRate],
                       identify: @escaping (Int32, String) -> ProcessIdentity) -> [(prefix: String, view: NSView, room: CGFloat)] {
        let gpuView = GPUPopoverView(version: "1")
        gpuView.render(gpu(.rates(gpuRates), identify: identify))
        let networkView = NetworkPopoverView(version: "1")
        networkView.render(network(.rates(networkRates), identify: identify))
        return [("gpu.popover", gpuView, gpuView.nameRoom), ("network.popover", networkView, NetworkPopoverView.nameRoom)]
    }

    func testEachRowShowsTheNameTheBadgeAndTheIcon() {
        let fake = FakeNaming()
        // A short system name, so the badge fits beside it even in the network popover's narrow row.
        let kernel = ProcessIdentity(key: "system:kernel", name: "macOS", mark: "System", icon: Self.gear, kind: .system, isRunningApp: false)
        let identify = { (pid: Int32, name: String) in pid == 20 ? kernel : fake.identify(pid, name) }
        let rates = [GPUAppRate(pid: 20, name: "WindowServer", percent: 60), GPUAppRate(pid: 40, name: "Safari", percent: 30),
                     GPUAppRate(pid: 50, name: "mystery", percent: 10)]
        let traffic = [NetworkAppRate(pid: 20, name: "WindowServer", downRate: 600, upRate: 0),
                       NetworkAppRate(pid: 40, name: "Safari", downRate: 300, upRate: 0), NetworkAppRate(pid: 50, name: "mystery", downRate: 100, upRate: 0)]
        for (prefix, view, _) in views(gpu: rates, network: traffic, identify: identify) {
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(text(view, "\(prefix).apps.0.name"), "macOS", prefix)
            XCTAssertEqual(text(view, "\(prefix).apps.0.mark"), "System", prefix)
            XCTAssertTrue(visible(find(view, "\(prefix).apps.0.mark")), "\(prefix): a system row shows its badge")
            XCTAssertFalse(visible(find(view, "\(prefix).apps.1.mark")), "\(prefix): an app row shows none")
            XCTAssertTrue(image(view, "\(prefix).apps.0.icon") === Self.gear, "\(prefix): the system row's symbol")
            XCTAssertTrue(image(view, "\(prefix).apps.1.icon") === Self.safariIcon, "\(prefix): the app's own icon")
            XCTAssertEqual(text(view, "\(prefix).apps.2.name"), "mystery", prefix)
            XCTAssertNotNil(image(view, "\(prefix).apps.2.icon"), "\(prefix): a row without an identity icon keeps a placeholder")
        }
    }

    func testTheGPURowsKeepTheirMetalBadge() {
        let view = GPUPopoverView(version: "1")
        view.render(gpu(.rates([GPUAppRate(pid: 20, name: "WindowServer", percent: 60)]), identify: FakeNaming().identify))
        XCTAssertEqual(text(view, "gpu.popover.apps.0.badge"), "Metal")
        XCTAssertTrue(visible(find(view, "gpu.popover.apps.0.badge")))
    }

    func testAShorterListLeavesNoBadgeOrIconBehind() {
        let identify = FakeNaming().identify
        let gpuView = GPUPopoverView(version: "1")
        gpuView.render(gpu(.rates([GPUAppRate(pid: 20, name: "WindowServer", percent: 60), GPUAppRate(pid: 30, name: "yes", percent: 30)]),
                           identify: identify))
        gpuView.render(gpu(.rates([GPUAppRate(pid: 50, name: "Mail", percent: 1)]), identify: identify))
        XCTAssertFalse(visible(find(gpuView, "gpu.popover.apps.0.mark")), "The new row has no badge")
        XCTAssertNil(image(gpuView, "gpu.popover.apps.1.icon"), "A hidden row keeps no icon")
        let networkView = NetworkPopoverView(version: "1")
        networkView.render(network(.rates([NetworkAppRate(pid: 20, name: "WindowServer", downRate: 9, upRate: 0),
                                           NetworkAppRate(pid: 30, name: "yes", downRate: 5, upRate: 0)]), identify: identify))
        networkView.render(network(.rates([NetworkAppRate(pid: 50, name: "Mail", downRate: 1, upRate: 0)]), identify: identify))
        XCTAssertFalse(visible(find(networkView, "network.popover.apps.0.mark")))
        XCTAssertNil(image(networkView, "network.popover.apps.1.icon"), "A hidden row keeps no icon")
    }

    /// Step 5's rule: the badge shows only beside the whole name.
    func testANameIsNeverCutShortForItsBadge() {
        var shown: [String: Set<Bool>] = [:]
        for length in stride(from: 2, through: 60, by: 2) {
            let name = String(repeating: "Wm", count: length / 2)
            let long = ProcessIdentity(key: Self.screen.key, name: name, mark: "System", icon: Self.gear, kind: .system, isRunningApp: false)
            let identify = { (pid: Int32, raw: String) in pid == 20 ? long : PopoverParts.rawIdentity(pid: pid, name: raw) }
            for (prefix, view, room) in views(gpu: [GPUAppRate(pid: 20, name: "WindowServer", percent: 60)],
                                              network: [NetworkAppRate(pid: 20, name: "WindowServer", downRate: 9, upRate: 0)], identify: identify) {
                view.layoutSubtreeIfNeeded()
                guard let field = find(view, "\(prefix).apps.0.name") as? NSTextField else { continue }
                let badge = visible(find(view, "\(prefix).apps.0.mark"))
                shown[prefix, default: []].insert(badge)
                if badge, let mark = find(view, "\(prefix).apps.0.mark")?.superview {
                    XCTAssertGreaterThanOrEqual(field.frame.width + 0.5, field.intrinsicContentSize.width,
                                                "\(prefix): \"\(name)\" is cut short while its badge shows")
                    // Stack spacing is between alignment rects; a label's frame reaches past its text.
                    XCTAssertEqual(mark.alignmentRect(forFrame: mark.frame).minX - field.alignmentRect(forFrame: field.frame).maxX, 4,
                                   accuracy: 0.5, "\(prefix): the badge sits right after the name")
                }
                XCTAssertEqual(field.superview?.frame.width ?? 0, room, accuracy: 0.5,
                               "\(prefix): the room the view counts is the width its name and badge get")
            }
        }
        for prefix in ["gpu.popover", "network.popover"] {
            XCTAssertEqual(shown[prefix], [true, false], "\(prefix): a short name keeps its badge and a long one drops it")
        }
    }

    // MARK: - Controllers

    private final class FakeGPUApps: GPUAppsSampling {
        private(set) var deliver: ((GPUAppsSample) -> Void)?
        func start(deliver: @escaping (GPUAppsSample) -> Void) { self.deliver = deliver }
        func stop() { deliver = nil }
    }
    private final class FakeNetworkApps: NetworkAppsSampling {
        private(set) var deliver: ((NetworkAppsSample) -> Void)?
        func start(deliver: @escaping (NetworkAppsSample) -> Void) { self.deliver = deliver }
        func stop() { deliver = nil }
    }

    /// A runtime of fake sources; nothing reads the IORegistry, nettop or the router.
    private final class Fixture {
        var now: Double = 30
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { _ in {} }, clock: { self.now })
        init() { for source in sources { source.now = { [weak self] in self?.now ?? 0 } } }
        /// Finishes every pending read: each requested number is 50, each detail unsupported.
        func completeAll() {
            runtime.pulse()
            for fake in sources {
                for index in fake.requests.indices where !fake.finished.contains(index) {
                    fake.finished.insert(index)
                    let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                    let samples = request.metrics.map {
                        MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                    }
                    let details = request.details.map {
                        DetailSample(kind: $0, state: .unavailable(.unsupported), capturedAt: now, displayTime: wall, completeness: .complete)!
                    }
                    _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
                }
            }
            runtime.pulse()
        }
    }

    func testTheGPUPopoverAsksOncePerProcessPerSampleAndSaysWhichPidsItShows() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let fake = FakeNaming(), apps = FakeGPUApps()
        let popover = GPUPopoverController(runtime: f.runtime, apps: apps, version: "1", identify: fake.identify,
                                           showing: { fake.shown.append(("gpu", $0)) })
        popover.attach()
        let rates = Array(Self.gpuRates().prefix(3))
        apps.deliver?(.rates(rates))
        XCTAssertEqual(fake.calls.count, 3, "One question per process of the sample")
        XCTAssertEqual(fake.shown.last?.pids, [10, 40, 11], "The resolver learns which pids are shown")
        let word = text(popover.view, "gpu.popover.word")
        f.completeAll()
        XCTAssertNotEqual(text(popover.view, "gpu.popover.word"), word, "A GPU reading redrew the popover")
        XCTAssertEqual(fake.calls.count, 3, "A redraw without a new sample asks nothing")
        apps.deliver?(.rates(rates))
        XCTAssertEqual(fake.calls.count, 6, "A new sample asks again")
        apps.deliver?(.unavailable)
        XCTAssertEqual(fake.shown.last?.pids, [], "A sample without rates shows no pids")
        apps.deliver?(.rates(rates))
        popover.detach()
        XCTAssertEqual(fake.shown.last?.pids, [], "A closed popover shows no pids")
    }

    func testTheNetworkPopoverAsksOncePerProcessPerSampleAndSaysWhichPidsItShows() {
        let f = Fixture(); defer { f.runtime.shutdown() }
        let fake = FakeNaming(), apps = FakeNetworkApps()
        let popover = NetworkPopoverController(runtime: f.runtime, apps: apps, version: "1", identify: fake.identify,
                                               showing: { fake.shown.append(("network", $0)) })
        popover.attach()
        let rates = Array(Self.networkRates().prefix(3))
        apps.deliver?(.rates(rates))
        XCTAssertEqual(fake.calls.count, 3, "One question per process of the sample")
        XCTAssertEqual(fake.shown.last?.pids, [10, 40, 11])
        let down = text(popover.view, "network.popover.down")
        f.completeAll()
        XCTAssertNotEqual(text(popover.view, "network.popover.down"), down, "A traffic reading redrew the popover")
        XCTAssertEqual(fake.calls.count, 3, "A redraw without a new sample asks nothing")
        apps.deliver?(.rates(rates))
        XCTAssertEqual(fake.calls.count, 6, "A new sample asks again")
        apps.deliver?(.measuring)
        XCTAssertEqual(fake.shown.last?.pids, [], "A sample without rates shows no pids")
        apps.deliver?(.rates(rates))
        popover.detach()
        XCTAssertEqual(fake.shown.last?.pids, [], "A closed popover shows no pids")
    }

    func testTheAppDelegatePopoversUseTheNamingTheyAreGiven() {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let fake = FakeNaming()
        let made = AppDelegate.makeModules(driver: runtime, identify: nil).compactMap {
            AppDelegate.popover(for: $0, runtime: runtime, commands: { nil }, history: { [] }, actions: PopoverActions(), version: "1",
                                naming: fake.naming)
        }
        guard let gpu = made.compactMap({ $0 as? GPUPopoverController }).first,
              let network = made.compactMap({ $0 as? NetworkPopoverController }).first else { return XCTFail("Both popovers are made") }
        XCTAssertEqual(gpu.identify(10, "Claude").key, Self.claude.key)
        XCTAssertEqual(network.identify(20, "WindowServer").key, Self.screen.key)
        gpu.showing([10]); network.showing([20])
        XCTAssertEqual(fake.shown.map(\.list), ["gpu", "network"], "Each list names itself, so the resolver keeps both")
        XCTAssertEqual(fake.shown.map(\.pids), [[10], [20]])
    }

    // MARK: - Resolver

    func testTheResolverKeepsThePathsOfEveryListThatShowsThem() {
        var lookups: [Int32] = []
        let resolver = ProcessIdentityResolver(environment: ProcessIdentityEnvironment(
            runningApps: { [] }, pathForPID: { lookups.append($0); return "/usr/local/bin/tool\($0)" },
            observeRunningApps: { _ in {} }, now: { 0 }, home: "/Users/fixture"))
        // Each popover says which pids it shows before it names them, as the controllers do.
        resolver.showing([1], in: "gpu")
        resolver.showing([2], in: "network")
        _ = resolver.identity(pid: 1, name: "a"); _ = resolver.identity(pid: 2, name: "b")
        resolver.showing([1], in: "gpu")
        _ = resolver.identity(pid: 1, name: "a"); _ = resolver.identity(pid: 2, name: "b")
        XCTAssertEqual(lookups, [1, 2], "Pruning for one list keeps the other's paths")
        resolver.showing([], in: "gpu")
        _ = resolver.identity(pid: 1, name: "a"); _ = resolver.identity(pid: 2, name: "b")
        XCTAssertEqual(lookups, [1, 2, 1], "A pid no list shows is looked up again")
    }

    func testTheLiveNamingTalksToOneResolver() {
        var lookups: [Int32] = []
        let resolver = ProcessIdentityResolver(environment: ProcessIdentityEnvironment(
            runningApps: { [] }, pathForPID: { lookups.append($0); return "/usr/local/bin/yes" },
            observeRunningApps: { _ in {} }, now: { 0 }, home: "/Users/fixture"))
        let naming = ProcessNaming.live(resolver)
        XCTAssertEqual(naming.pid(7, "yes").mark, "Tool")
        naming.showing("gpu", [7])
        _ = naming.pid(7, "yes")
        XCTAssertEqual(lookups, [7], "The path is kept while a list shows the pid")
        naming.showing("gpu", [])
        _ = naming.pid(7, "yes")
        XCTAssertEqual(lookups, [7, 7])
    }
}

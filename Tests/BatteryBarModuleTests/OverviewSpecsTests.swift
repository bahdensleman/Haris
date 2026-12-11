import AppKit
import XCTest
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// The Overview header's specs line (owner decision, Issue108: written under the
/// title, no card and no uptime), with synthetic specs and sources. Live hardware
/// is read only by the Platform adapter test.
final class OverviewSpecsTests: XCTestCase {
    private var full: DeviceSpecs {
        var specs = DeviceSpecs()
        specs.modelName = "MacBook Pro (16-inch, M5 Pro)"
        specs.modelIdentifier = "Mac17,8"
        specs.chip = "Apple M5 Pro"
        specs.cpuCores = [.init(name: "Super", count: 6), .init(name: "Performance", count: 12)]
        specs.gpuCores = 20
        specs.memoryBytes = 64 << 30
        specs.diskBytes = 2_000_000_000_000
        specs.systemVersion = "27.0.1"
        specs.systemBuild = "26A434"
        specs.display = "Built-in Liquid Retina XDR Display, 3456 × 2234"
        specs.batteryDesignCapacity = 8579
        return specs
    }
    private let fullLine = "MacBook Pro (16-inch, M5 Pro) · Apple M5 Pro (18-core CPU, 20-core GPU) · 64 GB · 2 TB · macOS 27.0.1"
    private let fullChips = ["MacBook Pro (16-inch, M5 Pro)", "Apple M5 Pro · 18-core CPU · 20-core GPU", "64 GB", "2 TB", "macOS 27.0.1"]

    private final class Fixture {
        var now: Double = 10
        var specs: DeviceSpecs
        var reads = 0
        var queued: [() -> Void] = []
        let sources = SourceID.allCases.map(FakeSource.init)
        lazy var service = MonitoringService(sources: sources, clock: { self.now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in {} }, clock: { self.now })
        lazy var controller = OverviewController(runtime: runtime, clock: { self.now }, deliverOnMain: { self.queued.append($0) },
            specs: { self.reads += 1; return self.specs })
        init(_ specs: DeviceSpecs) { self.specs = specs }
        func flush() { let work = queued; queued.removeAll(); work.forEach { $0() } }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func show(width: CGFloat = 856, height: CGFloat = 640) {
            controller.view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            controller.attach()
            controller.view.layoutSubtreeIfNeeded()
        }
        var subtitle: NSTextField? { ovFind(controller.view, "overview.header.subtitle") as? NSTextField }
        var row: NSView? { ovFind(controller.view, "overview.header.specs") }
        /// The chips shown, left to right.
        var chips: [NSTextField] {
            ovAll(controller.view).compactMap { $0 as? NSTextField }
                .filter { $0.accessibilityIdentifier().hasPrefix("overview.specs.chip.") && ovShown($0) }
                .sorted { ovTopFrame($0, in: controller.view).minX < ovTopFrame($1, in: controller.view).minX }
        }
        var texts: [String] { chips.map(\.stringValue) }
    }

    /// One CPU reading reaches the page, so the Overview renders again.
    private func renderAgain(_ f: Fixture) {
        f.now += 1
        f.runtime.pulse()
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        let id = MetricCatalog.standard.resolve("cpu.usage")!
        let sample = MetricSample(id: id, unit: .percent, state: .available(FiniteNumber(30)!), capturedAt: f.now, displayTime: wall)!
        let cpu = CPUDetail(userPercent: FiniteNumber(30)!, systemPercent: FiniteNumber(0)!, idlePercent: FiniteNumber(70)!,
                            loadAverages: [nil, nil, nil], topologyVerified: false, levels: [])!
        let detail = DetailSample(kind: .cpu, state: .available(.cpu(cpu)), capturedAt: f.now, displayTime: wall, completeness: .complete)!
        _ = f.source(.cpuFast).terminals.last?(MonitoringResult(samples: [sample], details: [detail])!)
        for terminal in f.source(.processDetail).terminals {
            let missing = DetailSample(kind: .processes, state: .unavailable(.unsupported), capturedAt: f.now, displayTime: wall, completeness: .complete)!
            _ = terminal(MonitoringResult(samples: [], details: [missing])!)
        }
        f.runtime.pulse(); f.flush()
    }

    // MARK: - Criterion 1: chips under the title, model highlighted

    func testTheSpecsAreChipsUnderTheTitleWithTheModelHighlighted() {
        let f = Fixture(full); defer { f.controller.detach() }
        f.show()
        XCTAssertEqual(f.texts, fullChips)
        XCTAssertFalse(f.subtitle.map(ovShown) ?? false, "The chips replace the subtitle")
        let backgrounds = f.chips.compactMap { ($0.superview as? OverviewSpecsChip)?.highlighted }
        XCTAssertEqual(backgrounds, [true, false, false, false, false], "Only the model chip is highlighted")
        XCTAssertNil(ovFind(f.controller.view, "overview.card.specs"), "Still no card at the bottom")
    }

    func testChipsStayInTheHeaderAndTheOnesThatDontFitAreLeftOutWhole() {
        for (width, height) in [(856, 640), (756, 620), (1200, 800)] as [(CGFloat, CGFloat)] {
            let f = Fixture(full); defer { f.controller.detach() }
            f.show(width: width, height: height)
            let id = "\(Int(width))x\(Int(height))"
            guard let title = ovFrame(f.controller.view, "overview.header.title"),
                  let duration = ovFrame(f.controller.view, "overview.duration") else { return XCTFail("\(id): header missing") }
            let frames = f.chips.compactMap { $0.superview.map { ovTopFrame($0, in: f.controller.view) } }
            XCTAssertEqual(f.texts.first, fullChips[0], "\(id): the model chip always shows")
            XCTAssertEqual(f.texts, Array(fullChips.prefix(f.texts.count)), "\(id): chips are left out from the end, whole")
            for (chip, label) in zip(frames, f.chips) {
                XCTAssertGreaterThan(chip.minY, title.maxY - 1, "\(id): under the title")
                XCTAssertLessThanOrEqual(chip.maxY, 109, "\(id): above the cards")
                XCTAssertLessThan(chip.maxX, duration.minX, "\(id): stops before the 1m/5m control")
                XCTAssertGreaterThanOrEqual(chip.width + 0.5, ovMeasure(label.stringValue, label.font), "\(id): \(label.stringValue) is shown whole")
            }
            for (left, right) in zip(frames, frames.dropFirst()) { XCTAssertLessThan(left.maxX, right.minX, "\(id): chips don't overlap") }
            if width >= 856 { XCTAssertEqual(f.texts, fullChips, "\(id): everything fits") }
            if width == 756 { XCTAssertLessThan(f.texts.count, fullChips.count, "\(id): the narrow window drops the last chips") }
        }
    }

    func testAChipAfterOneThatDoesntFitIsLeftOutToo() {
        var specs = DeviceSpecs()
        specs.modelIdentifier = "Mac"
        specs.chip = "A chip with a very long marketing name that cannot fit"
        specs.memoryBytes = 16 << 30
        let row = OverviewSpecsRow()
        row.frame = NSRect(x: 0, y: 0, width: 200, height: OverviewSpecsChip.height)
        row.show(OverviewSpecsText(specs))
        XCTAssertEqual(row.chips.filter { !$0.isHidden }.map(\.label.stringValue), ["Mac"],
                       "The small memory chip doesn't jump ahead of the long one it follows")
    }

    func testCoresWithoutAChipNameAreShownAndSpoken() {
        var specs = DeviceSpecs()
        specs.cpuCores = [.init(name: "", count: 8)]
        specs.gpuCores = 10
        let f = Fixture(specs); defer { f.controller.detach() }
        f.show()
        XCTAssertEqual(f.texts, ["8-core CPU · 10-core GPU"])
        XCTAssertEqual(f.row?.accessibilityValue() as? String, "8-core CPU, 10-core GPU", "VoiceOver reads what the chips show")
        XCTAssertTrue(f.row.map(ovShown) ?? false)
    }

    func testWithoutAModelNoChipIsHighlightedOrCutShort() {
        var specs = DeviceSpecs()
        specs.chip = "A chip with a very long marketing name that cannot fit"
        specs.memoryBytes = 16 << 30
        let row = OverviewSpecsRow()
        row.frame = NSRect(x: 0, y: 0, width: 200, height: OverviewSpecsChip.height)
        row.show(OverviewSpecsText(specs))
        XCTAssertFalse(row.chips.contains { $0.highlighted }, "Only a model chip is highlighted")
        for chip in row.chips where !chip.isHidden {
            XCTAssertGreaterThanOrEqual(chip.frame.width + 0.5, chip.fittingWidth, "\(chip.label.stringValue) is shown whole or not at all")
        }
    }

    // MARK: - Criterion 1: honest readings, read once

    func testSpecsAreReadOnceAndUnknownPartsAreLeftOut() {
        let f = Fixture(full); defer { f.controller.detach() }
        f.show()
        f.controller.detach(); f.controller.attach(); renderAgain(f)
        XCTAssertEqual(f.reads, 1, "Specs are read once, not on every render or return")
        XCTAssertEqual(f.texts, fullChips)

        var intel = DeviceSpecs()
        intel.modelIdentifier = "MacBookPro16,1"
        intel.chip = "Intel Core i9"
        intel.cpuCores = [.init(name: "", count: 8)]
        intel.memoryBytes = 16 << 30
        intel.systemVersion = "15.7"
        let g = Fixture(intel); defer { g.controller.detach() }
        g.show()
        XCTAssertEqual(g.texts, ["MacBookPro16,1", "Intel Core i9 · 8-core CPU", "16 GB", "macOS 15.7"],
                       "No GPU, disk or battery is made up")

        let h = Fixture(DeviceSpecs()); defer { h.controller.detach() }
        h.show()
        XCTAssertEqual(h.texts, [], "No chips when nothing is known")
        XCTAssertEqual(h.subtitle?.stringValue, "Your Mac at a glance")
        XCTAssertTrue(h.subtitle.map(ovShown) ?? false, "The original subtitle stays")
    }

    func testNoIdentifyingNumberIsPartOfTheSpecs() {
        let names = Mirror(reflecting: DeviceSpecs()).children.compactMap { $0.label?.lowercased() }
        XCTAssertFalse(names.contains { $0.contains("serial") || $0.contains("uuid") }, "The serial number is never read: \(names)")
    }

    func testOnlyTheNamedRegistryValuesAreRead() {
        var asked: [String] = []
        let registry = DeviceSpecsRegistry(
            pathProperty: { path, key in asked.append("\(path) \(key)"); return key == "product-name" ? Data("MacBook Pro (Test)\0".utf8) : nil },
            serviceProperty: { service, key in
                asked.append("\(service) \(key)")
                switch key {
                case "gpu-core-count": return NSNumber(value: 10)
                case "BatteryData": return ["DesignCapacity": NSNumber(value: 5000), "Serial": "not-to-be-read"]
                default: return nil
                }
            },
            serviceSubproperty: { service, parent, key in
                asked.append("\(service) \(parent)/\(key)")
                return parent == "BatteryData" && key == "DesignCapacity" ? NSNumber(value: 5000) : nil
            })
        let specs = DeviceSpecsReader.live(registry: registry)
        XCTAssertEqual(Set(asked), ["IODeviceTree:/product product-name", "AGXAccelerator gpu-core-count", "AppleSmartBattery DesignCapacity",
                                    "AppleSmartBattery BatteryData/DesignCapacity"],
                       "Only these single values are read; never a dictionary that can hold a serial number")
        XCTAssertEqual(specs.modelName, "MacBook Pro (Test)")
        XCTAssertEqual(specs.gpuCores, 10)
        XCTAssertEqual(specs.batteryDesignCapacity, 5000, "macOS 27 keeps the design capacity only under BatteryData")
    }

    func testTopLevelDesignCapacityWinsAndBatteryDataIsNotAsked() {
        var asked: [String] = []
        let registry = DeviceSpecsRegistry(
            pathProperty: { _, _ in nil },
            serviceProperty: { _, key in key == "DesignCapacity" ? NSNumber(value: 4800) : nil },
            serviceSubproperty: { service, parent, key in asked.append("\(service) \(parent)/\(key)"); return NSNumber(value: 5000) })
        XCTAssertEqual(DeviceSpecsReader.live(registry: registry).batteryDesignCapacity, 4800, "Older macOS: the top-level value wins")
        XCTAssertEqual(asked, [], "BatteryData is read only when the top level lacks the value")
    }

    func testTheLiveSingleValueAccessorReturnsOnlyThatValue() {
        let battery: NSDictionary = ["DesignCapacity": NSNumber(value: 5000), "Serial": "not-to-be-read"]
        XCTAssertEqual(DeviceSpecsRegistry.single(battery, key: "DesignCapacity") as? NSNumber, NSNumber(value: 5000))
        XCTAssertFalse(DeviceSpecsRegistry.single(battery, key: "DesignCapacity") is NSDictionary, "Never the dictionary itself")
        XCTAssertNil(DeviceSpecsRegistry.single("not a dictionary" as NSString, key: "DesignCapacity"))
        XCTAssertNil(DeviceSpecsRegistry.single(battery, key: "Missing"))
    }

    func testNoBatteryLeavesTheDesignCapacityUnknown() {
        let registry = DeviceSpecsRegistry(pathProperty: { _, _ in nil }, serviceProperty: { _, _ in nil },
                                           serviceSubproperty: { _, _, _ in nil })
        XCTAssertNil(DeviceSpecsReader.live(registry: registry).batteryDesignCapacity, "A Mac without a battery shows no design capacity")
    }

    // MARK: - Criterion 3: every detail on hover and for VoiceOver, light and dark

    func testHoverAndVoiceOverGiveEveryDetail() {
        let f = Fixture(full); defer { f.controller.detach() }
        f.show(width: 756, height: 620)
        let details = f.row?.toolTip ?? ""
        for part in ["Model: MacBook Pro (16-inch, M5 Pro)", "Model identifier: Mac17,8",
                     "Chip: Apple M5 Pro, 18-core CPU (6 Super and 12 Performance cores), 20-core GPU",
                     "Memory: 64 GB", "Startup disk: 2 TB", "macOS: 27.0.1 (26A434)",
                     "Display: Built-in Liquid Retina XDR Display, 3456 × 2234", "Battery design capacity: 8,579 mAh"] {
            XCTAssertTrue(details.contains(part), "Hover shows \(part): \(details)")
        }
        XCTAssertEqual(f.row?.accessibilityLabel(), "This Mac")
        XCTAssertEqual(f.row?.accessibilityValue() as? String, fullLine, "VoiceOver reads everything, even chips left out on screen")
        XCTAssertEqual(f.row?.accessibilityHelp(), details, "VoiceOver gets the same details")
        XCTAssertTrue((f.controller.view.accessibilityChildren() ?? []).contains { ($0 as? NSView) === f.row }, "The row is in the page's order")
        XCTAssertFalse(f.chips.contains { $0.isAccessibilityElement() }, "Chips aren't read twice")
    }

    func testTheModelChipStandsOutInLightAndDark() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let f = Fixture(full); defer { f.controller.detach() }
            f.controller.view.appearance = NSAppearance(named: name)
            f.show()
            let chips = f.chips.compactMap { $0.superview as? OverviewSpecsChip }
            guard chips.count == fullChips.count else { return XCTFail("\(name.rawValue): chips missing") }
            let rep = try XCTUnwrap(f.controller.view.bitmapImageRepForCachingDisplay(in: f.controller.view.bounds))
            f.controller.view.cacheDisplay(in: f.controller.view.bounds, to: rep)
            func fill(_ chip: NSView) -> NSColor? {
                let frame = ovTopFrame(chip, in: f.controller.view)
                let scale = CGFloat(rep.pixelsWide) / f.controller.view.bounds.width
                return rep.colorAt(x: Int((frame.minX + 3) * scale), y: Int((frame.midY) * scale))?.usingColorSpace(.sRGB)
            }
            let model = try XCTUnwrap(fill(chips[0])), other = try XCTUnwrap(fill(chips[1]))
            XCTAssertGreaterThan(model.blueComponent - model.redComponent, 0.05, "\(name.rawValue): the model chip is tinted blue")
            XCTAssertLessThan(abs(other.blueComponent - other.redComponent), 0.05, "\(name.rawValue): other chips are neutral")
            XCTAssertNotEqual(other, OverviewPalette.pane(name == .darkAqua).usingColorSpace(.sRGB), "\(name.rawValue): chips have a background")
        }
    }
}

/// The live adapter on this Mac: cheap local reads only.
final class DeviceSpecsAdapterTests: XCTestCase {
    func testTheLiveReadFindsTheBasics() {
        let specs = DeviceSpecsReader.live()
        XCTAssertGreaterThan(specs.memoryBytes ?? 0, 0)
        XCTAssertFalse((specs.chip ?? "").isEmpty)
        XCTAssertGreaterThan(specs.cpuCores.reduce(0) { $0 + $1.count }, 0)
        XCTAssertEqual(specs.systemVersion, {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }())
        XCTAssertFalse((specs.modelIdentifier ?? "").isEmpty)
        XCTAssertGreaterThan(specs.diskBytes ?? 0, 0)
    }
}

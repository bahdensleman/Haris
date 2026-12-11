import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBar

// Stable identifier contract (accessibilityIdentifier), asserted literally below:
//  overview.root, overview.header.{title,subtitle,status,statusdot}
//  overview.card.{cpu,memory,network,battery,disk} (Issue #491: no Temperature card)
//  overview.title.<card>, overview.value.{cpu,memory}, overview.secondary.cpu
//  overview.cpu.{temperature,fan}(+ .label): the CPU card's Temperature | Fan row
//  overview.download/.upload (+ .arrow), overview.caption.<upper card>, overview.graph.<upper card>
//  overview.battery.{title,glyph,percent,bar,health,cycles,temperature}(+ .label for rows); the "health" identifier is
//  kept for compatibility but the row is the literal "Raw capacity estimate" text reading (Issue42 r2)
//  overview.disk.{title,icon,summary,available,bar,caption}, overview.disk.legend.<i>.{dot,name,value}
//  overview.button.{viewBattery,analyzeDisk}
//  sidebar.{root,item.<0-6>,brand.title,brand.glyph,taskstrip,taskstrip.status}
// Rendering is synthetic and offscreen only; no NSApplication, NSWindow or real metrics are used.

// MARK: - Shared helpers (internal so WindowNavigationTests can reuse them)

struct OVRGB: Equatable { let r: Int, g: Int, b: Int }

func ovAll(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(ovAll) }
func ovFind(_ root: NSView, _ id: String) -> NSView? { ovAll(root).first { $0.accessibilityIdentifier() == id } }
func ovShown(_ view: NSView) -> Bool { !view.isHiddenOrHasHiddenAncestor }
func ovText(_ root: NSView, _ id: String) -> String? {
    guard let field = ovFind(root, id) as? NSTextField, ovShown(field) else { return nil }
    return field.stringValue
}
/// Top-left-origin frame of a view inside root, regardless of root flipping.
func ovTopFrame(_ view: NSView, in root: NSView) -> CGRect {
    let r = view.convert(view.bounds, to: root)
    return root.isFlipped ? r : CGRect(x: r.minX, y: root.bounds.height - r.maxY, width: r.width, height: r.height)
}
func ovFrame(_ root: NSView, _ id: String) -> CGRect? { ovFind(root, id).map { ovTopFrame($0, in: root) } }
func ovMeasure(_ text: String, _ font: NSFont?) -> CGFloat {
    ceil(NSAttributedString(string: text, attributes: [.font: font ?? NSFont.systemFont(ofSize: 13)]).size().width)
}
func ovExpect(_ frame: CGRect?, _ name: String, x: CGFloat? = nil, y: CGFloat? = nil, maxX: CGFloat? = nil,
              midY: CGFloat? = nil, w: CGFloat? = nil, h: CGFloat? = nil, tol: CGFloat = 1,
              file: StaticString = #filePath, line: UInt = #line) {
    guard let f = frame else { XCTFail("\(name): view/frame missing", file: file, line: line); return }
    func check(_ label: String, _ actual: CGFloat, _ want: CGFloat?) {
        if let want { XCTAssertEqual(actual, want, accuracy: tol, "\(name) \(label)", file: file, line: line) }
    }
    check("minX", f.minX, x); check("minY", f.minY, y); check("maxX", f.maxX, maxX)
    check("midY", f.midY, midY); check("width", f.width, w); check("height", f.height, h)
}
func ovBitmap(of view: NSView, scale: Int = 2) -> NSBitmapImageRep? {
    let b = view.bounds
    guard b.width > 0, b.height > 0,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width) * scale, pixelsHigh: Int(b.height) * scale,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = b.size
    view.cacheDisplay(in: b, to: rep)
    return rep
}
/// Point in top-left points; nil when out of range or not painted (alpha < 0.5).
func ovPixel(_ rep: NSBitmapImageRep?, _ x: CGFloat, _ y: CGFloat) -> OVRGB? {
    guard let rep else { return nil }
    let px = Int((x * 2).rounded(.down)), py = Int((y * 2).rounded(.down))
    guard px >= 0, py >= 0, px < rep.pixelsWide, py < rep.pixelsHigh,
          let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB), c.alphaComponent >= 0.5 else { return nil }
    return OVRGB(r: Int((c.redComponent * 255).rounded()), g: Int((c.greenComponent * 255).rounded()),
                 b: Int((c.blueComponent * 255).rounded()))
}
func ovExpectPixel(_ rep: NSBitmapImageRep?, _ x: CGFloat, _ y: CGFloat, _ want: (Int, Int, Int), tol: Int,
                   _ name: String, file: StaticString = #filePath, line: UInt = #line) {
    guard let p = ovPixel(rep, x, y) else { XCTFail("\(name): no painted pixel at \(x),\(y)", file: file, line: line); return }
    XCTAssertTrue(abs(p.r - want.0) <= tol && abs(p.g - want.1) <= tol && abs(p.b - want.2) <= tol,
                  "\(name): got \(p) want \(want) ±\(tol)", file: file, line: line)
}

// MARK: - Fixtures (test-only; never connected to the live app)

private let t0 = Date(timeIntervalSince1970: 1_745_833_260)   // 2025-04-28 09:41:00 GMT
private let t1 = Date(timeIntervalSince1970: 1_745_852_700)   // 2025-04-28 15:05:00 GMT
private let gmt = TimeZone(secondsFromGMT: 0)!
private let plus3 = TimeZone(secondsFromGMT: 10_800)!
private let nan = Date(timeIntervalSince1970: .nan)
private let inf = Date(timeIntervalSince1970: .infinity)
private func v(_ x: Double, _ d: Date = t0) -> OverviewReading { .value(x, displayTime: d, isStale: false) }
private func s(_ x: Double, _ d: Date = t0) -> OverviewReading { .value(x, displayTime: d, isStale: true) }
private let na = OverviewReading.unavailable(.missingSource)
private let naText = OverviewTextReading.unavailable(.missingSource)
private func tx(_ text: String, _ d: Date = t0) -> OverviewTextReading { .value(text, displayTime: d, isStale: false) }
private func ts(_ text: String, _ d: Date = t0) -> OverviewTextReading { .value(text, displayTime: d, isStale: true) }
private func norm(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }

private func disp(status: OverviewLiveStatus = .notLive, cpu: OverviewReading = na, gpu: OverviewReading = na,
                  memory: OverviewReading = na, temperature: OverviewReading = na, fan: OverviewReading = na,
                  download: OverviewReading = na, upload: OverviewReading = na, charge: OverviewReading = na,
                  health: OverviewReading = na, cycles: OverviewReading = na, batteryTemp: OverviewReading = na,
                  capacity: OverviewTextReading = naText, capacitySource: CapacitySource?? = .none,
                  disk: OverviewDiskReading = .unavailable(.missingSource),
                  returnRefresh: ReturnRefreshState = .idle, fanless: Bool = false) -> OverviewDisplay {
    OverviewDisplay(liveStatus: status, cpu: cpu, gpu: gpu, memory: memory, temperature: temperature, fanRPM: fan,
                    download: download, upload: upload, batteryCharge: charge, batteryHealth: health,
                    batteryCycles: cycles, batteryTemperature: batteryTemp, disk: disk,
                    batteryMaximumCapacity: capacity,
                    // As the controller does, a source comes only with a figure; Issue42's rows default to the estimate.
                    batteryCapacitySource: capacitySource ?? { if case .value = capacity { return .estimate }; return nil }(),
                    returnRefresh: returnRefresh, fanless: fanless)
}
private func cap(_ used: UInt64, _ total: UInt64, _ free: UInt64, stale: Bool = false,
                 _ cats: [OverviewDiskCategory] = []) -> OverviewDiskReading {
    .capacity(used: used, total: total, free: free, displayTime: t0, isStale: stale, categories: cats)
}
private func cat(_ name: String, _ bytes: UInt64) -> OverviewDiskCategory { .init(name: name, bytes: bytes) }
// The reference's Other (73 GB) is the rest of the used space, computed by the card.
private let refCats = [cat("Applications", 72_000_000_000), cat("Documents", 48_000_000_000)]
/// B8: five named categories, Other and Available fill all seven legend rows.
private let fullCats = refCats + [cat("Developer", 20_000_000_000), cat("Photos & Media", 15_000_000_000),
                                  cat("Downloads", 10_000_000_000), cat("Trash", 3_000_000_000)]
private let fullNames = ["Applications", "Documents", "Developer", "Photos & Media", "Downloads"]
private let fullGB = ["Applications": 72, "Documents": 48, "Developer": 20, "Photos & Media": 15, "Downloads": 10]
/// B8 (owner, 2026-10-26): a card too short for every row shows as many of the five
/// largest as fit (at least one; three to five at these heights), and the rest is in Other (193 GB used).
private func assertFoldedLegend(_ view: NSView, _ tag: String, file: StaticString = #filePath, line: UInt = #line) {
    let rows = legend(view), names = rows.map { $0[0] }
    XCTAssertEqual(Array(names.suffix(2)), ["Other", "Available"], tag, file: file, line: line)
    let named = Array(names.dropLast(2))
    XCTAssertTrue((3...5).contains(named.count), "\(tag): \(named.count) categories", file: file, line: line)
    XCTAssertEqual(named, Array(fullNames.prefix(named.count)), tag, file: file, line: line)
    let other = 193 - named.compactMap { fullGB[$0] }.reduce(0, +)
    XCTAssertEqual(rows.dropLast().last?[1], "\(other) GB", "\(tag): the rest is in Other", file: file, line: line)
}
private let referenceDisplay = disp(
    status: .live, cpu: v(4), gpu: v(7), memory: v(51), temperature: v(34), fan: v(1240), download: v(28_000),
    upload: v(11_000), charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: tx("91%"),
    disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, refCats))
private let longDisplay = disp(
    status: .live, cpu: v(100), gpu: v(100), memory: v(100), temperature: v(200), fan: v(100_000),
    download: v(1e18), upload: v(1e18), charge: v(100), health: v(100), cycles: v(100_000), batteryTemp: v(200),
    capacity: tx("100%"),
    disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, refCats))

private func laidOut(_ display: OverviewDisplay, _ w: CGFloat, _ h: CGFloat) -> OverviewView {
    let view = OverviewView(display: display)
    view.frame = NSRect(x: 0, y: 0, width: w, height: h)
    view.layoutSubtreeIfNeeded()
    return view
}

/// Reference/minimum pane geometry from the approved design (A1), independent of production code.
private struct Geo {
    let w: CGFloat, h: CGFloat
    /// Issue #491: three upper cards share the row (24 pt left, two 10 pt gaps, 21 pt right).
    var upperW: CGFloat { (w - 65) / 3 }
    func upperX(_ i: Int) -> CGFloat { 24 + CGFloat(i) * (upperW + 10) }
    var battW: CGFloat { (w - 60) / 2.054 }
    var diskW: CGFloat { w - 60 - battW }
    var diskX: CGFloat { 24 + battW + 15 }
}
private let upperCards = ["cpu", "memory", "network"]

private func legend(_ view: NSView) -> [[String]] {
    (0..<8).compactMap { i in
        guard let n = ovText(view, "overview.disk.legend.\(i).name"), let value = ovText(view, "overview.disk.legend.\(i).value") else { return nil }
        return [n, value]
    }
}
private let cpuProcessTooltip = "CPU % is measured over the past few seconds; 100% is one core."

private func digits(_ view: NSView?) -> [String] {
    guard let view else { return ["<missing>"] }
    // Explanatory numbers belong only in tooltips. Every numeric field is checked.
    return ovAll(view).compactMap { ($0 as? NSTextField)?.stringValue }.filter {
        $0.contains { $0.isNumber }
    }
}
private func overlaps(_ view: NSView, _ ids: [String]) -> [String] {
    let frames = ids.compactMap { id in ovFrame(view, id).map { (id, $0) } }
    var bad: [String] = []
    for i in frames.indices { for j in frames.indices where j > i {
        let x = frames[i].1.intersection(frames[j].1)
        if !x.isNull && x.width * x.height > 0.5 { bad.append("\(frames[i].0)&\(frames[j].0)") }
    } }
    return bad
}
private func clipped(_ view: NSView) -> [String] {
    ovAll(view).compactMap { $0 as? NSTextField }.filter { ovShown($0) && !$0.stringValue.isEmpty }.compactMap { f in
        let wrappingCopy = ["Couldn't open Activity Monitor."]
        if wrappingCopy.contains(f.stringValue) {
            // Fixed process copy may wrap in the narrow CPU or Memory card.
            // Still reject clipped/truncated copy or insufficient allocated height.
            let needed = (f.stringValue as NSString).boundingRect(
                with: NSSize(width: f.bounds.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: f.font ?? NSFont.systemFont(ofSize: 10)]).height
            let fits = f.bounds.width > 0 && f.cell?.wraps == true &&
                f.maximumNumberOfLines != 1 && f.bounds.height + 0.5 >= ceil(needed)
            return fits ? nil : "Fixed process copy must wrap without clipping"
        }
        let need = ovMeasure(f.stringValue, f.font)
        return f.bounds.width + 0.5 < need ? "\(f.accessibilityIdentifier()) \(f.bounds.width)<\(need)" : nil
    }
}
private func classify(_ p: OVRGB?) -> String {
    guard let p else { return "none" }
    if p.g > p.r + 40 && p.g > p.b + 40 { return "green" }
    if p.r > p.g + 40 && p.g > p.b + 60 { return "amber" }
    if max(p.r, p.g, p.b) - min(p.r, p.g, p.b) <= 25 { return "gray" }
    return "other"
}
private func sample(_ id: String, _ unit: MetricUnit, _ state: SampleState) -> MetricSample? {
    MetricCatalog.standard.resolve(id).flatMap {
        MetricSample(id: $0, unit: unit, state: state, capturedAt: 1, displayTime: t0)
    }
}
private func fn(_ x: Double) -> FiniteNumber { FiniteNumber(x) ?? FiniteNumber(0)! }

final class OverviewViewTests: XCTestCase {
    // MARK: Reading, formatter, captions

    func testReadingMappingFromSamplesWholeTable() {
        let reasons: [UnavailableReason] = [.unsupported, .noBattery, .baselineRequired, .nonFinite, .missingSource, .failed, .cancelled, .oversized]
        var rows: [(MetricSample?, MetricUnit, OverviewReading)] = [
            (sample("cpu.usage", .percent, .available(fn(4))), .percent, v(4)),
            (sample("cpu.usage", .percent, .stale(fn(4))), .percent, s(4)),
            (sample("cpu.usage", .percent, .measuring), .percent, .measuring),
            (nil, .percent, .unavailable(.missingSource)),
            (sample("cpu.usage", .bytes, .available(fn(4))), .percent, .unavailable(.failed)),
            (sample("cpu.usage", .bytes, .stale(fn(4))), .percent, .unavailable(.failed)),
        ]
        rows += reasons.map { (sample("cpu.usage", .percent, .unavailable($0)), .percent, .unavailable($0)) }
        XCTAssertEqual(rows.filter { $0.0 == nil }.count, 1, "only the explicit nil row may lack a sample")
        let actual = rows.map { OverviewReading(sample: $0.0, expecting: $0.1) }
        XCTAssertEqual(actual, rows.map { $0.2 })
    }

    func testFormatterTextTableWholeOutcomes() {
        let f = OverviewFormat(timeZone: gmt)
        let rows: [(OverviewReading, MetricUnit, String)] = [
            (v(4), .percent, "4%"), (v(0), .percent, "0%"), (v(100), .percent, "100%"), (v(4.4), .percent, "4%"),
            (v(4.6), .percent, "5%"), (v(-0.0), .percent, "0%"), (v(99.5), .percent, "100%"), (s(4), .percent, "4%"),
            (v(34), .celsius, "34 °C"), (v(34.4), .celsius, "34 °C"), (v(-50), .celsius, "-50 °C"), (v(200), .celsius, "200 °C"),
            (v(-0.0), .celsius, "0 °C"), (v(-0.4), .celsius, "0 °C"),
            (v(0), .bytesPerSecond, "0 B/s"), (v(999), .bytesPerSecond, "999 B/s"), (v(1000), .bytesPerSecond, "1 KB/s"),
            (v(1500), .bytesPerSecond, "1.5 KB/s"), (v(28_000), .bytesPerSecond, "28 KB/s"), (v(128_000), .bytesPerSecond, "128 KB/s"),
            (v(9_940), .bytesPerSecond, "9.9 KB/s"), (v(9_960), .bytesPerSecond, "10 KB/s"),
            (v(999_499), .bytesPerSecond, "999 KB/s"), (v(999_960), .bytesPerSecond, "1 MB/s"),
            (v(1_500_000), .bytesPerSecond, "1.5 MB/s"), (v(1e12), .bytesPerSecond, "1 TB/s"),
            (v(1e18), .bytesPerSecond, "1,000,000 TB/s"),
            (v(0), .bytes, "0 B"), (v(193e9), .bytes, "193 GB"), (v(2e12), .bytes, "2 TB"), (v(1.8e12), .bytes, "1.8 TB"),
            (v(999_960e9), .bytes, "1,000 TB"), (v(1e18), .bytes, "1,000,000 TB"),
            (v(4), .count, "4"), (v(0), .count, "0"), (v(4.4), .count, "4"), (v(4.6), .count, "5"),
            (.measuring, .percent, "—"), (.unavailable(.failed), .bytes, "—"), (v(5), .watts, "—"), (v(5), .seconds, "—"),
            (.value(4, displayTime: nan, isStale: false), .percent, "4%"),
        ]
        XCTAssertEqual(rows.map { f.text($0.0, unit: $0.1) }, rows.map { $0.2 })
    }

    func testFormatterInvalidNaNInfiniteExtremeAndJustOutsideBoundaries() {
        let f = OverviewFormat(timeZone: gmt)
        let rows: [(Double, MetricUnit)] = [
            (-0.01, .percent), (100.01, .percent), (.nan, .percent), (.infinity, .percent), (-.infinity, .percent), (1e300, .percent),
            (-50.01, .celsius), (200.01, .celsius), (.nan, .celsius), (.infinity, .celsius),
            (-1, .bytesPerSecond), (1e18.nextUp, .bytesPerSecond), (.nan, .bytesPerSecond), (.infinity, .bytesPerSecond), (-.greatestFiniteMagnitude, .bytesPerSecond),
            (-1, .bytes), (1e18.nextUp, .bytes), (.greatestFiniteMagnitude, .bytes), (.nan, .bytes),
            (-1, .count), (.nan, .count), (.infinity, .count),
        ]
        XCTAssertEqual(rows.map { f.text(v($0.0), unit: $0.1) }, rows.map { _ in "—" })
        XCTAssertEqual(rows.map { norm(f.caption(v($0.0), unit: $0.1)) }, rows.map { _ in "Unavailable" })
        XCTAssertEqual(rows.map { norm(f.caption(s($0.0), unit: $0.1)) }, rows.map { _ in "Unavailable" })
    }

    func testCaptionTableAndStaleTimeUsingInjectedTimeZone() {
        let f = OverviewFormat(timeZone: gmt)
        let rows: [(OverviewReading, String?)] = [
            (v(4), nil), (s(4), "Stale · 9:41 AM"), (s(4, t1), "Stale · 3:05 PM"), (.measuring, "Measuring…"),
            (.unavailable(.baselineRequired), "Measuring…"), (.unavailable(.unsupported), "Not supported"),
            (.unavailable(.noBattery), "No battery"), (.unavailable(.missingSource), "Not connected"),
            (.unavailable(.failed), "Unavailable"), (.unavailable(.cancelled), "Unavailable"),
            (.unavailable(.nonFinite), "Unavailable"), (.unavailable(.oversized), "Unavailable"),
        ]
        XCTAssertEqual(rows.map { norm(f.caption($0.0, unit: .percent)) }, rows.map { $0.1 })
        XCTAssertEqual(norm(OverviewFormat(timeZone: plus3).caption(s(4), unit: .percent)), "Stale · 12:41 PM")
    }

    func testInvalidDatesNeverCrashOrFabricateAnUpdatedTime() {
        let f = OverviewFormat(timeZone: gmt)
        for date in [nan, inf] {
            let caption = norm(f.caption(.value(4, displayTime: date, isStale: true), unit: .percent))
            XCTAssertNotNil(caption)
            XCTAssertFalse(caption?.contains(":") ?? true, "fake time in \(String(describing: caption))")
            XCTAssertFalse((caption ?? "").contains("AM") || (caption ?? "").contains("PM"))
            XCTAssertEqual(f.text(.value(4, displayTime: date, isStale: true), unit: .percent), "4%")
            let view = laidOut(disp(cpu: .value(4, displayTime: date, isStale: true)), 856, 640)
            let card = ovFind(view, "overview.card.cpu")
            let blob = (card?.accessibilityLabel() ?? "") + " " + (card?.accessibilityChildren() ?? []).compactMap {
                ($0 as? NSAccessibilityElement)?.accessibilityLabel()
            }.joined(separator: " ")
            XCTAssertFalse(blob.contains("AM") || blob.contains("PM"), blob)
            XCTAssertTrue(blob.contains("CPU"), blob)
        }
    }

    // MARK: Content states

    func testUnavailableDisplayExactStringsAndNoFabricatedNumbers() {
        let view = laidOut(.unavailable, 856, 640)
        let expected: [String: String] = [
            "overview.header.title": "Overview", "overview.header.subtitle": "Your Mac at a glance", "overview.header.status": "Not live",
            "overview.title.cpu": "CPU", "overview.title.memory": "Memory",
            "overview.title.network": "Network", "overview.title.battery": "Battery", "overview.title.disk": "Disk",
            "overview.value.cpu": "—", "overview.value.memory": "—",
            "overview.secondary.cpu": "GPU —",
            "overview.cpu.temperature.label": "Temperature", "overview.cpu.temperature": "—",
            "overview.cpu.fan.label": "Fan", "overview.cpu.fan": "—",
            "overview.download": "—", "overview.upload": "—",
            "overview.caption.cpu": "Not connected", "overview.caption.memory": "Not connected",
            "overview.caption.network": "Not connected",
            "overview.battery.percent": "—", "overview.battery.health.label": "Maximum Capacity", "overview.battery.health": "—",
            "overview.battery.cycles.label": "Cycles", "overview.battery.cycles": "—",
            "overview.battery.temperature.label": "Temperature", "overview.battery.temperature": "—",
            "overview.disk.summary": "—", "overview.disk.available": "—", "overview.disk.caption": "Not connected",
        ]
        var actual: [String: String] = [:]
        for id in expected.keys { actual[id] = ovText(view, id) ?? "<missing>" }
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(digits(view), [])
        // Tooltip numbers are explanatory; no visible numeric text is exempt.
        let copyProbe = NSView()
        let probe = NSTextField(labelWithString: "")
        probe.toolTip = cpuProcessTooltip
        copyProbe.addSubview(probe)
        XCTAssertEqual(digits(copyProbe), [])
        for other in ["100%", "CPU 0%", cpuProcessTooltip, cpuProcessTooltip + " 42%"] {
            probe.stringValue = other
            XCTAssertEqual(digits(copyProbe), [other], "All numeric fields remain checked")
        }
        XCTAssertFalse(ovAll(view).contains { $0.accessibilityIdentifier().contains("assistant") }, "No AI Assistant card")
        XCTAssertFalse(ovAll(view).compactMap { ($0 as? NSTextField)?.stringValue }.contains { $0.contains("SYNTHETIC") || $0.contains("warm") })
    }

    func testUpperCardValuesFanGPUAndStatesAreIndependent() {
        let rows: [(OverviewDisplay, [String: String?])] = [
            (disp(cpu: v(4), gpu: v(7), memory: v(51), temperature: v(34), fan: v(1240), download: v(28_000), upload: v(11_000)),
             ["overview.value.cpu": "4%", "overview.secondary.cpu": "GPU 7%", "overview.value.memory": "51%",
              "overview.cpu.temperature": "34 °C", "overview.cpu.fan": "1,240 rpm",
              "overview.download": "28 KB/s", "overview.upload": "11 KB/s", "overview.caption.cpu": nil,
              "overview.caption.memory": nil, "overview.caption.network": nil]),
            // mixed: current CPU with invalid GPU; stale memory; invalid temperature with unavailable fan; network down/measuring up
            (disp(cpu: v(4), gpu: v(150), memory: s(51), temperature: v(250), fan: na, download: v(28_000), upload: .measuring),
             ["overview.value.cpu": "4%", "overview.secondary.cpu": "GPU —", "overview.caption.cpu": nil,
              "overview.value.memory": "51%", "overview.caption.memory": "Stale · 9:41 AM",
              "overview.cpu.temperature": "—", "overview.cpu.fan": "—",
              "overview.download": "28 KB/s", "overview.upload": "—", "overview.caption.network": "Measuring…"]),
            (disp(cpu: s(4), gpu: .unavailable(.unsupported), memory: .measuring, temperature: .unavailable(.noBattery), fan: v(100_000)),
             ["overview.value.cpu": "4%", "overview.caption.cpu": "Stale · 9:41 AM", "overview.secondary.cpu": "GPU —",
              "overview.value.memory": "—", "overview.caption.memory": "Measuring…", "overview.cpu.temperature": "—",
              "overview.cpu.fan": "100,000 rpm"]),
            (disp(gpu: v(100), fan: v(100_001)), ["overview.cpu.fan": "—", "overview.secondary.cpu": "GPU 100%"]),
            (disp(gpu: v(-5), fan: v(0)), ["overview.cpu.fan": "0 rpm", "overview.secondary.cpu": "GPU —"]),
            (disp(gpu: .value(Double.nan, displayTime: t0, isStale: false), fan: v(1240.6)), ["overview.cpu.fan": "1,241 rpm", "overview.secondary.cpu": "GPU —"]),
            (disp(download: v(28_000), upload: s(11_000)), ["overview.caption.network": "Stale · 9:41 AM", "overview.download": "28 KB/s", "overview.upload": "11 KB/s"]),
            (disp(download: v(28_000), upload: na), ["overview.caption.network": "Not connected", "overview.upload": "—"]),
            (disp(download: v(-1), upload: v(11_000)), ["overview.caption.network": "Unavailable", "overview.download": "—", "overview.upload": "11 KB/s"]),
            (disp(download: v(1), upload: v(2)), ["overview.caption.network": nil]),
        ]
        var actual: [[String: String?]] = [], want: [[String: String?]] = []
        for (display, expected) in rows {
            let view = laidOut(display, 856, 640)
            var got: [String: String?] = [:]
            for id in expected.keys { got[id] = norm(ovText(view, id)) }
            actual.append(got); want.append(expected)
        }
        XCTAssertEqual(actual, want)
    }

    func testBatteryRowsStatesAndInvalidValues() {
        let rows: [(OverviewDisplay, [String: String])] = [
            // Superseded (Issue42 r2): the first row shows the literal capacity text, never numeric health (100 here).
            (referenceDisplay, ["overview.battery.percent": "80%", "overview.battery.health": "91%", "overview.battery.cycles": "4", "overview.battery.temperature": "25 °C"]),
            // Unchanged control: no-battery capacity and unavailable health both stay a dash.
            (disp(charge: .measuring, health: .unavailable(.noBattery), cycles: s(4), batteryTemp: .unavailable(.failed), capacity: .unavailable(.noBattery)),
             ["overview.battery.percent": "—", "overview.battery.health": "—", "overview.battery.cycles": "4", "overview.battery.temperature": "—"]),
            // Invalid capacity text is unavailable independently of other invalid battery fields.
            (disp(charge: v(101), health: v(150), cycles: v(-1), batteryTemp: v(250), capacity: tx("9x%")),
             ["overview.battery.percent": "—", "overview.battery.health": "—", "overview.battery.cycles": "—", "overview.battery.temperature": "—"]),
            // Superseded: numeric health 0 must not fall back into the capacity row (was "0%").
            (disp(charge: v(0), health: v(0), cycles: v(0), batteryTemp: v(-50)),
             ["overview.battery.percent": "0%", "overview.battery.health": "—", "overview.battery.cycles": "0", "overview.battery.temperature": "-50 °C"]),
        ]
        var actual: [[String: String]] = []
        for (display, expected) in rows {
            let view = laidOut(display, 856, 640)
            actual.append(Dictionary(uniqueKeysWithValues: expected.keys.map { ($0, ovText(view, $0) ?? "<missing>") }))
        }
        XCTAssertEqual(actual, rows.map { $0.1 })
    }

    func testDiskLegendsCategoriesAndStates() {
        let used: UInt64 = 193_000_000_000, total: UInt64 = 2_000_000_000_000, free: UInt64 = 1_800_000_000_000
        let big: [OverviewDiskCategory] = [cat("A", 10_000_000_000), cat("B", 20_000_000_000), cat("C", 30_000_000_000), cat("D", 40_000_000_000), cat("E", 50_000_000_000)]
        let rows: [(OverviewDiskReading, [[String]])] = [
            (cap(used, total, free, refCats), [["Applications", "72 GB"], ["Documents", "48 GB"], ["Other", "73 GB"], ["Available", "1.8 TB"]]),
            (cap(used, total, free), [["Used", "193 GB"], ["Available", "1.8 TB"]]),
            (cap(used, total, free, [cat("Applications", 72_000_000_000)]), [["Applications", "72 GB"], ["Other", "121 GB"], ["Available", "1.8 TB"]]),
            // B8: more than is used (files that share storage): shown as measured, without Other.
            (cap(used, total, free, [cat("A", 150_000_000_000), cat("B", 100_000_000_000)]),
             [["A", "150 GB"], ["B", "100 GB"], ["Available", "1.8 TB"]]),
            (cap(used, total, free, [cat("A", .max), cat("B", 2)]), [["Used", "193 GB"], ["Available", "1.8 TB"]]),
            // All five shown, largest first; Other is the rest of the used space.
            (cap(used, total, free, big), [["E", "50 GB"], ["D", "40 GB"], ["C", "30 GB"], ["B", "20 GB"], ["A", "10 GB"],
                                           ["Other", "43 GB"], ["Available", "1.8 TB"]]),
        ]
        XCTAssertEqual(rows.map { legend(laidOut(disp(disk: $0.0), 856, 640)) }, rows.map { $0.1 })
        let summaries: [(OverviewDiskReading, [String?])] = [
            (cap(used, total, free, refCats), ["193 GB used of 2 TB", "1.8 TB available", nil]),
            (cap(used, total, free, stale: true, refCats), ["193 GB used of 2 TB", "1.8 TB available", "Stale · 9:41 AM"]),
            (cap(0, total, total), ["0 B used of 2 TB", "2 TB available", nil]),
            (cap(total, total, 0), ["2 TB used of 2 TB", "0 B available", nil]),
            (cap(1_000_000_000_000_000_000, 1_000_000_000_000_000_000, 0), ["1,000,000 TB used of 1,000,000 TB", "0 B available", nil]),
            (.measuring, ["—", "—", "Measuring…"]),
            (.unavailable(.unsupported), ["—", "—", "Not supported"]),
            (.unavailable(.missingSource), ["—", "—", "Not connected"]),
        ]
        func triple(_ view: NSView) -> [String?] { [ovText(view, "overview.disk.summary"), ovText(view, "overview.disk.available"), norm(ovText(view, "overview.disk.caption"))] }
        XCTAssertEqual(summaries.map { triple(laidOut(disp(disk: $0.0), 856, 640)) }, summaries.map { $0.1 })
    }

    // MARK: - B8 step 4 (Issue #502): friendly categories, as in the approved mockup (option B)

    private static let gb: UInt64 = 1_000_000_000
    private func categorized(_ used: UInt64, _ total: UInt64, _ free: UInt64, _ cats: [OverviewDiskCategory],
                             scope: String = "Startup Disk", unmeasured: Bool = false) -> OverviewDiskReading {
        var source = OverviewDiskSource(scope: scope, date: t0.addingTimeInterval(-3_600), automatic: true)
        source.unmeasured = unmeasured
        return .capacity(used: used, total: total, free: free, displayTime: t0, isStale: false, categories: cats, source: source)
    }
    private static let mockup = [cat("Documents", 96 * gb), cat("Photos & Media", 71 * gb), cat("Developer", 64 * gb),
                                 cat("App data & caches", 41 * gb), cat("Applications", 38 * gb),
                                 cat("macOS & system files", 27 * gb), cat("Trash", 3 * gb)]

    func testTheDiskCardShowsFiveCategoriesThenOtherAndAvailable() throws {
        let gb = Self.gb
        let view = laidOut(disp(disk: categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup)), 856, 640)
        XCTAssertEqual(legend(view), [["Documents", "96 GB"], ["Photos & Media", "71 GB"], ["Developer", "64 GB"],
                                      ["App data & caches", "41 GB"], ["Applications", "38 GB"], ["Other", "102 GB"],
                                      ["Available", "582 GB"]], "Other is the used space the five rows don't name")
        let bar = try XCTUnwrap(ovFind(view, "overview.disk.bar") as? OverviewBarView)
        XCTAssertEqual(bar.segments.count, 6, "Five categories and Other")
        XCTAssertEqual(Double(bar.segments.reduce(0) { $0 + $1.fraction }), 412.0 / 994, accuracy: 0.0001, "The used share of the total")
        func dot(_ index: Int) -> NSColor? { (ovFind(view, "overview.disk.legend.\(index).dot") as? OverviewDotView)?.color }
        XCTAssertEqual(OverviewPalette.diskColors.count, DiskCategories.shownCount, "One colour per named row")
        if OverviewPalette.diskColors.count > 4 { XCTAssertEqual(dot(4), OverviewPalette.diskColors[4]) }
        XCTAssertNotEqual(dot(4), dot(3))
        XCTAssertEqual(dot(5), OverviewPalette.gray, "Other is grey")
        XCTAssertEqual(dot(6), OverviewPalette.availableDot)
        for size in [NSSize(width: 756, height: 620), NSSize(width: 856, height: 640), NSSize(width: 1096, height: 860)] {
            let card = laidOut(disp(disk: categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup)), size.width, size.height)
            let rows = (0..<7).compactMap { ovFind(card, "overview.disk.legend.\($0).name") }
            XCTAssertEqual(rows.count, 7)
            for (upper, lower) in zip(rows, rows.dropFirst()) {
                XCTAssertLessThanOrEqual(upper.frame.maxY, lower.frame.minY + 1, "Rows don't overlap at \(size)")
            }
        }
    }

    /// B8 (owner, 2026-10-26): five categories when the card is tall enough, fewer at the
    /// minimum height, and the disk card's contents never overlap either way.
    func testAShortCardShowsAsManyCategoriesAsFit() {
        let gb = Self.gb
        let reading = OverviewDiskReading.capacity(used: 193 * gb, total: 2_000 * gb, free: 1_807 * gb, displayTime: t0, isStale: false,
                                                   categories: fullCats, source: OverviewDiskSource(scope: "Home", date: t0))
        let tall = laidOut(disp(disk: reading), 856, 700)
        XCTAssertEqual(legend(tall).map { $0[0] }, fullNames + ["Other", "Available"])
        XCTAssertEqual(legend(tall)[5][1], "28 GB")
        // The CPU card's five processes shown: the lower cards get their least height.
        let short = laidOut(disp(disk: reading), 856, 640)
        short.setCPUProcesses(ProcessDetail(records: (1...5).map {
            ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(Double(60 - $0 * 10))!)!
        })!)
        topCPUPress(short, "Show all 5")
        short.layoutSubtreeIfNeeded()
        assertFoldedLegend(short, "856x640 expanded")
        XCTAssertLessThan(legend(short).count, 7, "Fewer rows at the minimum height")
        let bar = ovFind(short, "overview.disk.bar") as? OverviewBarView
        XCTAssertEqual(bar?.segments.count, legend(short).count - 1, "The bar follows the rows shown")
        assertCardContentsSeparateAndContained(short, card: "disk", "856x640 expanded")
        let grown = short
        grown.frame = NSRect(x: 0, y: 0, width: 856, height: 760)
        grown.layoutSubtreeIfNeeded()
        XCTAssertEqual(legend(grown).map { $0[0] }, fullNames + ["Other", "Available"], "All five again when the window grows")
    }

    func testAShortCardsNoteFollowsTheRowsItShows() {
        let gb = Self.gb
        // The five add up to 165 GB, over the 160 GB used; four or fewer fit within it.
        let reading = OverviewDiskReading.capacity(used: 160 * gb, total: 2_000 * gb, free: 1_840 * gb, displayTime: t0, isStale: false,
                                                   categories: fullCats, source: OverviewDiskSource(scope: "Home", date: t0))
        let suffix = " · some files share storage"
        let view = laidOut(disp(disk: reading), 856, 700)
        XCTAssertEqual(legend(view).count, 6, "Five named rows and Available, no Other")
        XCTAssertTrue(ovText(view, "overview.disk.note")?.hasSuffix(suffix) ?? false, ovText(view, "overview.disk.note") ?? "no note")
        view.setCPUProcesses(ProcessDetail(records: (1...5).map {
            ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(Double(60 - $0 * 10))!)!
        })!)
        view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
        topCPUPress(view, "Show all 5")
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(legend(view).contains { $0[0] == "Other" }, "Fewer rows fit within the used space")
        XCTAssertFalse(ovText(view, "overview.disk.note")?.hasSuffix(suffix) ?? true, ovText(view, "overview.disk.note") ?? "no note")
        view.frame = NSRect(x: 0, y: 0, width: 856, height: 760)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(ovText(view, "overview.disk.note")?.hasSuffix(suffix) ?? false, "The note comes back with the five rows")
    }

    func testWhenTheCategoriesExceedTheUsedSpaceOtherIsLeftOutAndTheBarStillFits() throws {
        let gb = Self.gb
        let view = laidOut(disp(disk: categorized(193 * gb, 2_000 * gb, 1_807 * gb, [cat("Documents", 150 * gb),
                                                                                      cat("Photos & Media", 100 * gb)])), 856, 640)
        XCTAssertEqual(legend(view), [["Documents", "150 GB"], ["Photos & Media", "100 GB"], ["Available", "1.8 TB"]],
                       "Shown as measured")
        let bar = try XCTUnwrap(ovFind(view, "overview.disk.bar") as? OverviewBarView)
        XCTAssertEqual(bar.segments.count, 2)
        XCTAssertTrue(bar.segments.allSatisfy { $0.fraction <= 1 })
        XCTAssertLessThanOrEqual(bar.segments.reduce(0) { $0 + $1.fraction }, 1)
        // The bar is of the named rows plus Available (2,057 GB), so Available keeps its share.
        XCTAssertEqual(Double(bar.segments.reduce(0) { $0 + $1.fraction }), 250.0 / 2_057, accuracy: 0.0001)
        XCTAssertTrue(ovText(view, "overview.disk.note")?.hasSuffix(" · some files share storage") ?? false,
                      ovText(view, "overview.disk.note") ?? "no note")
    }

    func testARecordWithoutCategoriesAsksForANewScan() {
        let gb = Self.gb
        let view = laidOut(disp(disk: categorized(193 * gb, 2_000 * gb, 1_807 * gb, [])), 856, 640)
        XCTAssertEqual(legend(view), [["Used", "193 GB"], ["Available", "1.8 TB"]])
        XCTAssertEqual(ovText(view, "overview.disk.note"), "Scan your disk again to see what uses space.")
    }

    func testTheOtherRowExplainsWhatItHolds() throws {
        let gb = Self.gb
        func tip(_ reading: OverviewDiskReading, _ index: Int) -> String? {
            (ovFind(laidOut(disp(disk: reading), 856, 640), "overview.disk.legend.\(index).name") as? NSTextField)?.toolTip
        }
        let startup = try XCTUnwrap(tip(categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup), 5))
        XCTAssertTrue(startup.contains("Space the scan couldn't attribute"), startup)
        XCTAssertTrue(startup.contains("the smaller categories"), startup)
        XCTAssertFalse(startup.contains("Home folder"), startup)
        XCTAssertFalse(startup.contains("Full Disk Access"), startup)
        let home = try XCTUnwrap(tip(categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup, scope: "Home"), 5))
        XCTAssertTrue(home.contains("everything outside your Home folder"), home)
        let unmeasured = try XCTUnwrap(tip(categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup, unmeasured: true), 5))
        XCTAssertTrue(unmeasured.contains("Full Disk Access"), unmeasured)
        XCTAssertNil(tip(categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup), 0), "Named rows need no explanation")
        XCTAssertNil(tip(categorized(412 * gb, 994 * gb, 582 * gb, Self.mockup), 6), "Nor does Available")
    }

    func testInvalidDiskCapacitiesAreWhollyUnavailableWithoutNumbers() {
        let cases: [OverviewDiskReading] = [
            cap(0, 0, 0), cap(3_000_000_000_000, 2_000_000_000_000, 0), cap(0, 2_000_000_000_000, 3_000_000_000_000),
            cap(.max, .max, 1), cap(1_000_000_000_000, 2_000_000_000_000, 1_500_000_000_000),
            cap(1_000_000_000_000_000_000, 2_000_000_000_000_000_000, 1_000_000_000_000_000_000), cap(10, .max, 10),
        ]
        var actual: [[String?]] = [], numbers: [[String]] = []
        for reading in cases {
            let view = laidOut(disp(disk: reading), 856, 640)
            actual.append([ovText(view, "overview.disk.summary"), ovText(view, "overview.disk.available"), ovText(view, "overview.disk.caption")])
            numbers.append(digits(ovFind(view, "overview.card.disk")))
        }
        XCTAssertEqual(actual, cases.map { _ in ["—", "—", "Unavailable"] })
        XCTAssertEqual(numbers, cases.map { _ in [] })
    }

    // MARK: Geometry

    private func assertCardContentsSeparateAndContained(_ view: NSView, card name: String, _ tag: String,
                                                        file: StaticString = #filePath, line: UInt = #line) {
        guard let card = ovFind(view, "overview.card.\(name)") else {
            return XCTFail("\(tag): \(name) card is required", file: file, line: line)
        }
        let contents = ovAll(card).filter { child in
            guard ovShown(child), child is NSControl || child is OverviewBatteryGlyph ||
                    child is OverviewBarView || child is OverviewDotView else { return false }
            // An NSButton's internal text field belongs to that control; it is
            // not an independent item competing for space in the card.
            var ancestor = child.superview
            while let parent = ancestor {
                if parent is NSButton { return false }
                ancestor = parent.superview
            }
            return true
        }
        XCTAssertFalse(contents.isEmpty, "\(tag): \(name) has visible contents", file: file, line: line)
        let frames = contents.map { child in
            (child.accessibilityIdentifier(), ovTopFrame(child, in: card))
        }
        for (id, frame) in frames {
            XCTAssertGreaterThan(frame.width, 0, "\(tag): \(id) has visible width", file: file, line: line)
            XCTAssertGreaterThan(frame.height, 0, "\(tag): \(id) has visible height", file: file, line: line)
            XCTAssertTrue(card.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame),
                          "\(tag): \(id) must stay inside \(name) card", file: file, line: line)
        }
        for i in frames.indices { for j in frames.indices where i < j {
            let hit = frames[i].1.intersection(frames[j].1)
            XCTAssertTrue(hit.isNull || hit.width * hit.height <= 0.5,
                          "\(tag): \(frames[i].0) overlaps \(frames[j].0) in \(name) card", file: file, line: line)
        } }
    }

    func testLowerCardContentsStaySeparateAndContainedWithCPUProcessesCollapsedAndExpanded() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = gmt
        let scanDate = calendar.date(from: DateComponents(year: 2025, month: 1, day: 15, hour: 11))!
        let display = disp(
            status: .live, cpu: v(4), gpu: v(7), memory: v(51), temperature: v(34), fan: v(1240),
            download: v(28_000), upload: v(11_000), charge: v(80), health: v(100), cycles: v(4),
            batteryTemp: v(25), capacity: tx("91%"),
            disk: .capacity(used: 193_000_000_000, total: 2_000_000_000_000, free: 1_800_000_000_000,
                            displayTime: t0, isStale: false,
                            categories: fullCats,
                            source: OverviewDiskSource(scope: "Home", date: scanDate)))
        let records = (1...5).map {
            ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(Double(60 - $0 * 10))!)!
        }
        for (width, height) in [(756, 620), (856, 640)] as [(CGFloat, CGFloat)] {
            let view = laidOut(display, width, height)
            view.setCPUProcesses(ProcessDetail(records: records)!)
            for expanded in [false, true] {
                if expanded { topCPUPress(view, "Show all 5") }
                view.layoutSubtreeIfNeeded()
                let tag = "\(Int(width))x\(Int(height)) \(expanded ? "expanded" : "collapsed")"
                XCTAssertEqual(topCPUVisibleRows(view).count, expanded ? 5 : 3, tag)
                // Keep the regression fixture populated in every state: empty
                // cards would evade the lower-row spacing failure entirely.
                assertFoldedLegend(view, tag)
                XCTAssertEqual(norm(ovText(view, "overview.disk.note")),
                               "From your scan of Home, Jan 15 at 11:00 AM", tag)
                for (id, expected) in [("percent", "80%"), ("health", "91%"), ("cycles", "4"), ("temperature", "25 °C")] {
                    XCTAssertEqual(ovText(view, "overview.battery.\(id)"), expected, "\(tag): populated battery \(id)")
                }
                assertCardContentsSeparateAndContained(view, card: "battery", tag)
                assertCardContentsSeparateAndContained(view, card: "disk", tag)
            }
        }
    }

    func testLowerCardContentsStaySeparateAndContainedWithMemoryAndBothProcessListsExpanded() throws {
        let populated = disp(
            status: .live, cpu: v(4), gpu: v(7), memory: v(51), temperature: v(34), fan: v(1240),
            download: v(28_000), upload: v(11_000), charge: v(80), health: v(100), cycles: v(4),
            batteryTemp: v(25), capacity: tx("91%"),
            disk: .capacity(used: 193_000_000_000, total: 2_000_000_000_000, free: 1_800_000_000_000,
                            displayTime: t0, isStale: false,
                            categories: fullCats,
                            source: OverviewDiskSource(scope: "Synthetic Home", date: t0)))
        let records = (1...5).map {
            ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(Double(60 - $0 * 10))!,
                          rssBytes: UInt64(6 - $0) << 30)!
        }
        let processes = ProcessDetail(records: records, memoryRecords: records)!
        let memory = MemoryDetail(total: 8 << 30, app: 2 << 30, wired: 1 << 30, compressed: 1 << 30,
                                  cached: 0, used: 4 << 30, swap: MemorySwap(used: 1 << 30, total: 8 << 30),
                                  pressureLevel: 1, freePercent: FiniteNumber(50))!
        let missingBadges = MemoryDetail(total: 8 << 30, app: 2 << 30, wired: 1 << 30, compressed: 1 << 30,
                                         cached: 0, used: 4 << 30, swap: nil, pressureLevel: nil,
                                         freePercent: FiniteNumber(50))!
        let memoryStates = [("available", memory, false), ("badges unavailable", missingBadges, false),
                            ("open failure", memory, true), ("badges unavailable + open failure", missingBadges, true)]
        // Wide windows can still have the minimum height. Larger type must not
        // take the space needed by the populated or unavailable lower cards.
        for (width, height) in [(756, 620), (856, 640), (1083, 620), (1200, 620), (1800, 620)] as [(CGFloat, CGFloat)] {
            for (state, display) in [("populated", populated), ("unavailable", OverviewDisplay.unavailable)] {
                for (memoryState, detail, failedOpen) in memoryStates {
                    for (cpuExpanded, memoryExpanded) in [(false, false), (true, false), (false, true), (true, true)] {
                        let view = laidOut(display, width, height)
                        view.setCPUProcesses(processes)
                        // Current process rows remain independent of missing pressure/swap.
                        view.setMemoryDetails(detail, processes: processes)
                        view.showActivityMonitorFailure(failedOpen)
                        let card = try XCTUnwrap(ovFind(view, "overview.card.memory"))
                        let disclosure = try XCTUnwrap(ovAll(card).compactMap { $0 as? NSButton }.first { $0.title == "Show all 5" })
                        let target = try XCTUnwrap(disclosure.target as? NSObject)
                        if memoryExpanded { _ = target.perform(try XCTUnwrap(disclosure.action), with: disclosure) }
                        if cpuExpanded { topCPUPress(view, "Show all 5") }
                        view.layoutSubtreeIfNeeded()
                        let tag = "\(Int(width))x\(Int(height)) lower=\(state), memory=\(memoryState), CPU=\(cpuExpanded ? "expanded" : "collapsed"), Memory=\(memoryExpanded ? "expanded" : "collapsed")"
                        XCTAssertEqual(topCPUVisibleRows(view).count, cpuExpanded ? 5 : 3, tag)
                        XCTAssertEqual(disclosure.title, memoryExpanded ? "Show fewer" : "Show all 5", tag)
                        XCTAssertEqual(ovAll(card).compactMap { $0 as? NSTextField }.filter {
                            ovShown($0) && $0.stringValue.hasPrefix("Worker ")
                        }.count, memoryExpanded ? 5 : 3, "\(tag): current memory rows stay visible")
                        let copy = ovAll(card).compactMap { $0 as? NSTextField }.filter(ovShown).map(\.stringValue)
                        XCTAssertTrue(copy.contains(detail.pressureLevel == nil ? "Pressure not available" : "Normal pressure"), tag)
                        XCTAssertTrue(copy.contains("Swap"), tag)
                        XCTAssertEqual(ovText(card, "overview.memory.swap"), detail.swap == nil ? "Not available" : "1 GB", tag)
                        XCTAssertEqual(copy.contains("Couldn't open Activity Monitor."), failedOpen, "\(tag): failure message visibility")
                        if state == "populated" {
                            assertFoldedLegend(view, tag)
                            XCTAssertTrue(ovShown(try XCTUnwrap(ovFind(view, "overview.disk.note"))), tag)
                            XCTAssertEqual(ovText(view, "overview.battery.percent"), "80%", tag)
                            XCTAssertEqual(ovText(view, "overview.battery.health"), "91%", tag)
                        } else {
                            XCTAssertTrue(legend(view).isEmpty, tag)
                            XCTAssertEqual(ovText(view, "overview.battery.percent"), "—", tag)
                        }
                        assertCardContentsSeparateAndContained(view, card: "battery", tag)
                        assertCardContentsSeparateAndContained(view, card: "disk", tag)
                        assertCardContentsSeparateAndContained(view, card: "memory", tag)
                        let open = try XCTUnwrap(ovFind(card, "overview.memory.openActivityMonitor") as? NSButton)
                        let openFrame = ovTopFrame(open, in: card), disclosureFrame = ovTopFrame(disclosure, in: card)
                        XCTAssertLessThanOrEqual(disclosureFrame.maxX, openFrame.minX, "\(tag): compact links do not overlap")
                        XCTAssertTrue(openFrame.minY < disclosureFrame.maxY && disclosureFrame.minY < openFrame.maxY,
                                      "\(tag): compact links share the disclosure line at these widths")
                        for name in upperCards {
                            let upper = try XCTUnwrap(ovFind(view, "overview.card.\(name)"))
                            XCTAssertLessThan(upper.frame.maxY, height, "\(tag): upper card \(name) stays above the window bottom")
                            if height == 620 {
                                let limit: CGFloat = 280
                                XCTAssertLessThanOrEqual(upper.frame.height, limit,
                                                         "\(tag): upper card \(name) stays within the \(Int(limit)) pt bound")
                            }
                        }
                    }
                }
            }
        }
    }

    func testMemoryControlsAreReachableFromDurationWithTab() throws {
        let view = laidOut(.unavailable, 756, 620)
        view.connect(graphs: [], navigate: { _ in }, select: { _ in })
        let duration = try XCTUnwrap(ovFind(view, "overview.duration") as? NSSegmentedControl)
        let memory = try XCTUnwrap(ovFind(view, "overview.card.memory"))
        let open = try XCTUnwrap(ovFind(memory, "overview.memory.openActivityMonitor") as? NSButton)
        func check(_ stage: String, disclosureExpected: Bool) throws {
            view.layoutSubtreeIfNeeded()
            var visited = Set<ObjectIdentifier>()
            var next: NSView? = duration
            while let control = next, visited.insert(ObjectIdentifier(control)).inserted {
                next = control.nextKeyView
            }
            XCTAssertTrue(ovShown(open), "\(stage): Activity Monitor is visible")
            XCTAssertTrue(visited.contains(ObjectIdentifier(open)), "\(stage): Tab from duration reaches Activity Monitor")
            let disclosure = ovAll(memory).compactMap { $0 as? NSButton }.first {
                ovShown($0) && ["Show all 5", "Show fewer"].contains($0.title)
            }
            XCTAssertEqual(disclosure != nil, disclosureExpected, "\(stage): Memory disclosure visibility")
            if disclosureExpected {
                XCTAssertTrue(visited.contains(ObjectIdentifier(try XCTUnwrap(disclosure))),
                              "\(stage): Tab from duration reaches the visible Memory disclosure")
            }
        }
        try check("before process data", disclosureExpected: false)
        let records = (1...5).map {
            ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(1)!, rssBytes: UInt64(6 - $0) << 30)!
        }
        view.setMemoryDetails(nil, processes: ProcessDetail(records: [], memoryRecords: records)!)
        try check("collapsed", disclosureExpected: true)
        let disclosure = try XCTUnwrap(ovAll(memory).compactMap { $0 as? NSButton }.first { $0.title == "Show all 5" })
        _ = (try XCTUnwrap(disclosure.target as? NSObject)).perform(try XCTUnwrap(disclosure.action), with: disclosure)
        try check("expanded", disclosureExpected: true)
        view.setMemoryDetails(nil, processes: nil)
        try check("after process data clears", disclosureExpected: false)
    }

    private func assertCPUProcessSectionBelowChart(_ view: NSView, _ tag: String,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        guard let card = ovFind(view, "overview.card.cpu"),
              let chart = ovFrame(view, "overview.graph.cpu"),
              let title = ovAll(card).compactMap({ $0 as? NSTextField }).first(where: {
                  ovShown($0) && $0.stringValue == "Top processes · CPU"
              }),
              let info = ovFind(card, "overview.cpu.info") else {
            return XCTFail("\(tag): CPU chart, process label and info icon are required", file: file, line: line)
        }
        XCTAssertTrue(ovShown(info), file: file, line: line)
        XCTAssertEqual(info.toolTip, cpuProcessTooltip, file: file, line: line)
        XCTAssertFalse(ovAll(card).compactMap { $0 as? NSTextField }.filter(ovShown).contains { $0.stringValue == cpuProcessTooltip },
                       "CPU explanation is tooltip-only", file: file, line: line)
        let cardFrame = ovTopFrame(card, in: view)
        let titleFrame = ovTopFrame(title, in: view)
        XCTAssertGreaterThanOrEqual(titleFrame.minY, chart.maxY + 4,
                                    "\(tag): process section starts below the chart with a gap", file: file, line: line)
        let aggregateIDs = ["overview.title.cpu", "overview.value.cpu", "overview.secondary.cpu", "overview.caption.cpu"]
        let section = ovAll(card).filter {
            ovShown($0) && ($0 is NSTextField || $0 is NSButton) &&
            !aggregateIDs.contains($0.accessibilityIdentifier())
        }
        let frames = section.map { ovTopFrame($0, in: view) }
        for frame in frames {
            XCTAssertGreaterThan(frame.width, 0, "\(tag): section text/control has visible width", file: file, line: line)
            XCTAssertGreaterThan(frame.height, 0, "\(tag): section text/control has visible height", file: file, line: line)
            XCTAssertTrue(cardFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame),
                          "\(tag): process section stays inside CPU card", file: file, line: line)
            XCTAssertGreaterThanOrEqual(frame.minY, chart.maxY,
                                        "\(tag): process section cannot overlap chart", file: file, line: line)
        }
        let independentFrames = section.filter { view in
            var ancestor = view.superview
            while let parent = ancestor {
                if parent is NSButton { return false }
                ancestor = parent.superview
            }
            return true
        }.map { ovTopFrame($0, in: view) }
        for i in independentFrames.indices { for j in independentFrames.indices where i < j {
            let hit = independentFrames[i].intersection(independentFrames[j])
            XCTAssertTrue(hit.isNull || hit.width * hit.height <= 0.5,
                          "\(tag): process text/controls must not overlap", file: file, line: line)
        } }

    }

    /// Issue #491: three upper cards (CPU, Memory, Network) share the row; the 15 pt inter-row gap stays.
    /// Height follows content, not the obsolete 118 pt cards / 242 pt next-row origin.
    /// Memory adds summaries, RSS rows and an action. Keep relational checks
    /// alongside the explicit compact-height ceilings in the expansion matrix.
    func testLayoutAnchorsAndRelationsAtReferenceAndMinimumSizes() {
        let reference = laidOut(referenceDisplay, 856, 640)
        for (i, x) in ([24, 297.67, 571.33] as [CGFloat]).enumerated() {
            ovExpect(ovFrame(reference, "overview.card.\(upperCards[i])"), "\(upperCards[i]) card", x: x, y: 109, w: 263.67)
        }
        // Without the AI Assistant card (owner, 2026-10-20) Battery and Disk run to the bottom margin.
        ovExpect(ovFrame(reference, "overview.card.battery"), "battery card", x: 24, w: 387.5)
        ovExpect(ovFrame(reference, "overview.card.disk"), "disk card", x: 426.5, w: 408.5)
        XCTAssertNil(ovFind(reference, "overview.card.assistant"))

        for (width, height) in [(856, 640), (756, 620)] as [(CGFloat, CGFloat)] {
            let view = laidOut(referenceDisplay, width, height), id = "\(Int(width))x\(Int(height))"
            XCTAssertTrue(view.isFlipped, id)
            XCTAssertTrue(ovAll(view).allSatisfy { $0.isFlipped || !($0 is OverviewView) }, id)
            XCTAssertEqual(view.accessibilityIdentifier(), "overview.root", id)
            XCTAssertEqual(view.bounds.size, NSSize(width: width, height: height), id)
            let cards = upperCards.compactMap { ovFrame(view, "overview.card.\($0)") }
            XCTAssertEqual(cards.count, 3, id)
            for card in cards {
                XCTAssertEqual(card.minY, 109, accuracy: 0.5, "\(id) card row top")
                XCTAssertEqual(card.height, cards[0].height, accuracy: 0.5, "\(id) equal upper card heights")
                XCTAssertGreaterThan(card.height, 0, "\(id) nonempty upper card")
                XCTAssertLessThan(card.maxY, height, "\(id) upper row leaves room for lower cards")
                XCTAssertEqual(card.width, cards[0].width, accuracy: 0.5, "\(id) equal card widths")
            }
            XCTAssertEqual(cards.first?.minX ?? 0, 24, accuracy: 0.5, id)
            XCTAssertEqual(cards.last?.maxX ?? 0, width - 21, accuracy: 0.5, id)
            for (left, right) in zip(cards, cards.dropFirst()) { XCTAssertLessThan(left.maxX, right.minX, "\(id) upper cards in order") }
            for (i, name) in upperCards.enumerated() where i < cards.count {
                var members = ["overview.title.\(name)", "overview.graph.\(name)"]
                if ["cpu", "memory"].contains(name) { members.append("overview.value.\(name)") }
                if name == "cpu" { members += ["overview.secondary.cpu", "overview.cpu.temperature", "overview.cpu.fan"] }
                let frames = members.map { ovFrame(view, $0) }
                for (member, child) in zip(members, frames) {
                    XCTAssertTrue(child.map { cards[i].insetBy(dx: -0.5, dy: -0.5).contains($0) } ?? false, "\(id) \(member) inside its card")
                }
                for a in members.indices { for b in members.indices where a < b {
                    if let fa = frames[a], let fb = frames[b] {
                        XCTAssertLessThan(fa.intersection(fb).width * fa.intersection(fb).height, 1, "\(id) \(members[a]) overlaps \(members[b])")
                    }
                } }
            }
            let headerBand = CGRect(x: 0, y: 0, width: width, height: 109).insetBy(dx: -0.5, dy: -0.5)
            for header in ["title", "subtitle", "status", "statusdot"] {
                let frame = ovFrame(view, "overview.header.\(header)")
                XCTAssertTrue(frame.map { headerBand.contains($0) } ?? false, "\(id) header \(header) inside the header band above the cards")
            }
            if let battery = ovFrame(view, "overview.card.battery"), let disk = ovFrame(view, "overview.card.disk") {
                let upperBottom = cards.map(\.maxY).max() ?? 0
                XCTAssertEqual(battery.minY - upperBottom, 15, accuracy: 0.5, "\(id) existing inter-row gap")
                XCTAssertEqual(disk.minY, battery.minY, accuracy: 0.5, "\(id) next row aligned")
                for card in cards {
                    XCTAssertLessThanOrEqual(card.maxY, battery.minY, "\(id) upper row must not overlap Battery")
                    XCTAssertLessThanOrEqual(card.maxY, disk.minY, "\(id) upper row must not overlap Disk")
                }
                XCTAssertEqual(battery.minX, 24, accuracy: 0.5, id); XCTAssertEqual(disk.maxX, width - 21, accuracy: 0.5, id)
                XCTAssertLessThan(battery.maxX, disk.minX, "\(id) battery left of disk")
                XCTAssertEqual(battery.maxY, height - 15, accuracy: 0.5, "\(id) battery reaches the bottom margin")
                XCTAssertEqual(disk.maxY, height - 15, accuracy: 0.5, "\(id) disk reaches the bottom margin")
            } else { XCTFail("\(id): wide cards missing") }
            XCTAssertEqual(ovAll(view).filter { $0.layer?.backgroundColor != nil }.count, 0, "\(id) no layer-painted colors")
            XCTAssertEqual(overlaps(view, Self.internalIDs), [], id)
            XCTAssertEqual(clipped(view), [], id)
            assertCPUProcessSectionBelowChart(view, id)
            for (card, ids) in Self.cardMembers {
                let frame = ovFrame(view, "overview.card.\(card)")
                for member in ids {
                    let child = ovFrame(view, member)
                    XCTAssertTrue(frame != nil && child != nil && frame!.insetBy(dx: -0.5, dy: -0.5).contains(child!), "\(id) \(member) inside \(card)")
                }
            }

            // Exercise the actual collapsed/expanded section at both supported
            // widths. All deliveries and effects are synthetic; no app is run.
            let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 10 }),
                                                startPulse: { _ in {} }, clock: { 10 })
            let controller = OverviewController(runtime: runtime, clock: { 10 })
            controller.attach()
            let records = (1...5).map {
                ProcessRecord(rawExecutableName: "Worker \($0)", cpuPercent: FiniteNumber(Double(60 - $0 * 10))!)!
            }
            let cpu = MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
                                   state: .available(FiniteNumber(25)!), capturedAt: 10, displayTime: t0)!
            let processes = DetailSample(kind: .processes, state: .available(.processes(ProcessDetail(records: records)!)),
                                         capturedAt: 10, displayTime: t0, completeness: .complete)!
            controller.receive(category: .cpu, frames: [
                MonitoringDelivery(source: .cpuFast, acquisitionID: 1, generation: 0, samples: [cpu], details: [])!,
                MonitoringDelivery(source: .processDetail, acquisitionID: 1, generation: 0, samples: [], details: [processes])!
            ])
            let connected = controller.view
            connected.frame = NSRect(x: 0, y: 0, width: width, height: height)
            for expanded in [false, true] {
                if expanded { topCPUPress(connected, "Show all 5") }
                connected.layoutSubtreeIfNeeded()
                let tag = "\(id) \(expanded ? "expanded" : "collapsed")"
                XCTAssertEqual(topCPUVisibleRows(connected).count, expanded ? 5 : 3, "\(tag) visible row count")
                let row = upperCards.compactMap { ovFrame(connected, "overview.card.\($0)") }
                XCTAssertEqual(row.count, 3, tag)
                if let first = row.first {
                    for card in row {
                        XCTAssertEqual(card.minY, first.minY, accuracy: 0.5, "\(tag) aligned tops")
                        XCTAssertEqual(card.height, first.height, accuracy: 0.5, "\(tag) aligned heights")
                        XCTAssertLessThan(card.maxY, height, "\(tag) upper row leaves room for lower cards")
                    }
                    for (left, right) in zip(row, row.dropFirst()) {
                        XCTAssertLessThan(left.maxX, right.minX, "\(tag) separate upper cards")
                    }
                    for name in ["battery", "disk"] {
                        guard let next = ovFrame(connected, "overview.card.\(name)") else { XCTFail("\(tag) next row missing"); continue }
                        XCTAssertEqual(next.minY - first.maxY, 15, accuracy: 0.5, "\(tag) existing gap before \(name)")
                    }
                }
                assertCPUProcessSectionBelowChart(connected, tag)
            }
            controller.detach(); runtime.shutdown()
        }
    }

    static let internalIDs: [String] = ["overview.header.title", "overview.header.subtitle", "overview.header.status", "overview.header.statusdot",
        "overview.title.battery", "overview.battery.glyph", "overview.battery.percent", "overview.battery.bar",
        "overview.battery.health.label", "overview.battery.health", "overview.battery.cycles.label", "overview.battery.cycles",
        "overview.battery.temperature.label", "overview.battery.temperature", "overview.button.viewBattery",
        "overview.title.disk", "overview.disk.icon", "overview.disk.summary", "overview.disk.available", "overview.disk.bar",
        "overview.button.analyzeDisk"]
        + (0..<OverviewDiskCard.slotCount).flatMap { ["overview.disk.legend.\($0).dot", "overview.disk.legend.\($0).name", "overview.disk.legend.\($0).value"] }
    static let cardMembers: [(String, [String])] = [
        ("battery", internalIDs.filter { $0.contains("battery") && !$0.contains("button") && !$0.contains("card") } + ["overview.button.viewBattery"]),
        ("disk", internalIDs.filter { $0.contains("disk") && !$0.contains("button") } + ["overview.button.analyzeDisk"]),
    ]

    func testGraphSlotsAreEmptyNonAccessibleReservedViews() {
        let view = laidOut(referenceDisplay, 856, 640)
        let cards: [OverviewView.Card] = [.cpu, .memory, .network]
        for (i, card) in cards.enumerated() {
            let slot = view.graphSlot(for: card)
            XCTAssertEqual(slot.accessibilityIdentifier(), "overview.graph.\(upperCards[i])")
            XCTAssertTrue(slot.subviews.isEmpty)
            XCTAssertFalse(slot.isAccessibilityElement())
            XCTAssertTrue(slot.isDescendant(of: view))
            let slotFrame = ovFrame(view, "overview.graph.\(upperCards[i])"), cardFrame = ovFrame(view, "overview.card.\(upperCards[i])")
            XCTAssertTrue(slotFrame != nil && cardFrame != nil && cardFrame!.contains(slotFrame!), "slot inside its card")
        }
    }

    // MARK: C1 overflow fallback with measured text

    func testC1UpperCardLongValuesMeasuredContainmentAtReferenceAndMinimum() {
        let cases: [(String, OverviewDisplay)] = [
            ("normal", referenceDisplay),
            ("temp200fan100000", disp(cpu: v(100), gpu: v(100), temperature: v(200), fan: v(100_000), download: v(28_000), upload: v(11_000))),
            ("temp-50", disp(temperature: v(-50), fan: v(1240))),
            ("cpu100gpu100", disp(cpu: v(100), gpu: v(100), memory: v(100))),
            ("net128KB1.5MB", disp(download: v(128_000), upload: v(1_500_000))),
            ("net1e18", disp(download: v(1e18), upload: v(1e18))),
            ("long", longDisplay),
        ]
        for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
            let geo = Geo(w: w, h: h)
            let win = geo.upperW - 32
            for (name, display) in cases {
                let view = laidOut(display, w, h)
                let tag = "\(name)@\(Int(w))"
                for (cardName, primaryID, secondaryID, index) in [("cpu", "overview.value.cpu", "overview.secondary.cpu", 0)] {
                    let origin = CGPoint(x: geo.upperX(index), y: 109)
                    let primary = ovFind(view, primaryID) as? NSTextField, secondary = ovFind(view, secondaryID) as? NSTextField
                    XCTAssertNotNil(primary, "\(tag) \(cardName) primary"); XCTAssertNotNil(secondary, "\(tag) \(cardName) secondary")
                    let pf = ovFrame(view, primaryID).map { $0.offsetBy(dx: -origin.x, dy: -origin.y) } ?? .zero
                    let sf = ovFrame(view, secondaryID).map { $0.offsetBy(dx: -origin.x, dy: -origin.y) } ?? .zero
                    let pw = ovMeasure(primary?.stringValue ?? "", .systemFont(ofSize: 26, weight: .bold))
                    let sw = ovMeasure(secondary?.stringValue ?? "", .systemFont(ofSize: 11, weight: .medium))
                    let single = pw + 8 + sw <= win
                    XCTAssertEqual(pf.width, ovMeasure(primary?.stringValue ?? "", primary?.font), accuracy: 0.5, "\(tag) \(cardName) primary width")
                    XCTAssertEqual(sf.width, ovMeasure(secondary?.stringValue ?? "", secondary?.font), accuracy: 0.5, "\(tag) \(cardName) secondary width")
                    XCTAssertEqual(primary?.lineBreakMode, .byClipping); XCTAssertEqual(secondary?.lineBreakMode, .byClipping)
                    if single {
                        XCTAssertEqual(primary?.font?.pointSize, 26, "\(tag) \(cardName)")
                        XCTAssertEqual(pf.minX, 16, accuracy: 1, "\(tag) \(cardName) primary x")
                        XCTAssertEqual(sf.maxX, geo.upperW - 16, accuracy: 1, "\(tag) \(cardName) secondary right edge")
                        XCTAssertLessThanOrEqual(pf.maxX + 8, sf.minX + 0.5, "\(tag) \(cardName) gap")
                    } else {
                        let size = primary?.font?.pointSize ?? 0
                        XCTAssertTrue(size >= 16 && size <= 20, "\(tag) \(cardName) stacked primary size \(size)")
                        if ovMeasure(primary?.stringValue ?? "", .systemFont(ofSize: 20, weight: .bold)) <= win { XCTAssertEqual(size, 20, "\(tag) \(cardName)") }
                        let small = secondary?.font?.pointSize ?? 0
                        XCTAssertTrue(small >= 10 && small <= 11, "\(tag) \(cardName) stacked secondary size \(small)")
                        XCTAssertEqual(pf.minX, 16, accuracy: 1, "\(tag) \(cardName) stacked primary x")
                        XCTAssertEqual(sf.minX, 16, accuracy: 1, "\(tag) \(cardName) stacked secondary x")
                        XCTAssertLessThanOrEqual(pf.maxY, sf.minY + 0.5, "\(tag) \(cardName) stack order")
                    }
                    assertContained([("primary", pf), ("secondary", sf)], geo.upperW, view, cardName, origin, tag)
                }
                assertNetwork(view, geo, win, tag)
                assertCPUSensorRow(view, geo, tag)
                for name in upperCards {
                    guard let graph = ovFrame(view, "overview.graph.\(name)"),
                          let card = ovFrame(view, "overview.card.\(name)") else { XCTFail("\(tag) \(name) graph/card missing"); continue }
                    ovExpect(graph, "\(tag) \(name) graph", x: card.minX + 12, w: card.width - 24, tol: 0.5)
                    XCTAssertGreaterThanOrEqual(graph.height, 24, "\(tag) readable graph height")
                    XCTAssertLessThanOrEqual(graph.height, 60, "\(tag) compact graph height")
                    XCTAssertTrue(card.contains(graph), "\(tag) graph stays inside its card")
                }
            }
        }
    }

    private func assertContained(_ frames: [(String, CGRect)], _ cardW: CGFloat, _ view: NSView, _ card: String, _ origin: CGPoint, _ tag: String) {
        let title = (ovFrame(view, "overview.title.\(card)") ?? .zero).offsetBy(dx: -origin.x, dy: -origin.y)
        let slot = (ovFrame(view, "overview.graph.\(card)") ?? .zero).offsetBy(dx: -origin.x, dy: -origin.y)
        for (name, f) in frames {
            XCTAssertGreaterThanOrEqual(f.minX, 15.5, "\(tag) \(card) \(name) minX")
            XCTAssertLessThanOrEqual(f.maxX, cardW - 16 + 0.5, "\(tag) \(card) \(name) maxX \(f)")
            XCTAssertGreaterThanOrEqual(f.minY, 27.5, "\(tag) \(card) \(name) minY")
            XCTAssertLessThanOrEqual(f.maxY, 69.5, "\(tag) \(card) \(name) maxY")
            for (other, o) in [("title", title), ("graph", slot)] {
                let x = f.intersection(o)
                XCTAssertFalse(!x.isNull && x.width * x.height > 0.5, "\(tag) \(card) \(name) overlaps \(other)")
            }
        }
        for i in frames.indices { for j in frames.indices where j > i {
            let x = frames[i].1.intersection(frames[j].1)
            XCTAssertFalse(!x.isNull && x.width * x.height > 0.5, "\(tag) \(card) \(frames[i].0)&\(frames[j].0) intersect")
        } }
    }

    /// Issue #491: the CPU card's Temperature | Fan row sits under the chart and above "Top processes · CPU",
    /// temperature on the left edge and fan on the right edge, each in full and clear of the others.
    private func assertCPUSensorRow(_ view: NSView, _ geo: Geo, _ tag: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let card = ovFind(view, "overview.card.cpu"), let chart = ovFrame(view, "overview.graph.cpu"),
              let section = ovAll(card).compactMap({ $0 as? NSTextField }).first(where: { ovShown($0) && $0.stringValue == "Top processes · CPU" })
        else { return XCTFail("\(tag): CPU card, chart and process title are required", file: file, line: line) }
        let cardFrame = ovTopFrame(card, in: view), sectionTop = ovTopFrame(section, in: view).minY
        XCTAssertEqual(cardFrame.minX, geo.upperX(0), accuracy: 0.5, "\(tag) CPU card x", file: file, line: line)
        var ids = ["overview.cpu.temperature.label", "overview.cpu.temperature"]
        if ovText(view, "overview.cpu.fan") != nil { ids += ["overview.cpu.fan.label", "overview.cpu.fan"] }
        var frames: [(String, CGRect)] = []
        for id in ids {
            guard let field = ovFind(view, id) as? NSTextField, ovShown(field), let frame = ovFrame(view, id) else {
                XCTFail("\(tag) \(id) missing", file: file, line: line); continue
            }
            frames.append((id, frame))
            XCTAssertGreaterThanOrEqual(frame.width + 0.5, ovMeasure(field.stringValue, field.font), "\(tag) \(id) shown in full", file: file, line: line)
            XCTAssertGreaterThanOrEqual(frame.minY, chart.maxY, "\(tag) \(id) under the chart", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxY, sectionTop + 0.5, "\(tag) \(id) above the process section", file: file, line: line)
            XCTAssertTrue(cardFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(tag) \(id) inside the CPU card", file: file, line: line)
            if id.hasPrefix("overview.cpu.temperature") {
                XCTAssertEqual(frame.minX, cardFrame.minX + 16, accuracy: 1, "\(tag) \(id) on the left edge", file: file, line: line)
            } else {
                XCTAssertEqual(frame.maxX, cardFrame.maxX - 16, accuracy: 1, "\(tag) \(id) on the right edge", file: file, line: line)
            }
        }
        for i in frames.indices { for j in frames.indices where j > i {
            let hit = frames[i].1.intersection(frames[j].1)
            XCTAssertFalse(!hit.isNull && hit.width * hit.height > 0.5, "\(tag) \(frames[i].0) overlaps \(frames[j].0)", file: file, line: line)
        } }
    }

    private func assertNetwork(_ view: NSView, _ geo: Geo, _ win: CGFloat, _ tag: String) {
        let origin = CGPoint(x: geo.upperX(2), y: 109)
        func local(_ id: String) -> CGRect { (ovFrame(view, id) ?? .zero).offsetBy(dx: -origin.x, dy: -origin.y) }
        let dl = ovFind(view, "overview.download") as? NSTextField, ul = ovFind(view, "overview.upload") as? NSTextField
        XCTAssertNotNil(dl, tag); XCTAssertNotNil(ul, tag)
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let a1 = 16 + ovMeasure(dl?.stringValue ?? "", font), a2 = 16 + ovMeasure(ul?.stringValue ?? "", font)
        let dArrow = local("overview.download.arrow"), uArrow = local("overview.upload.arrow")
        let dText = local("overview.download"), uText = local("overview.upload")
        XCTAssertEqual(dText.width, ovMeasure(dl?.stringValue ?? "", dl?.font), accuracy: 0.5, "\(tag) dl width")
        XCTAssertEqual(uText.width, ovMeasure(ul?.stringValue ?? "", ul?.font), accuracy: 0.5, "\(tag) ul width")
        XCTAssertEqual(dl?.lineBreakMode, .byClipping); XCTAssertEqual(ul?.lineBreakMode, .byClipping)
        XCTAssertEqual(dArrow.width, 13, accuracy: 0.5, "\(tag) arrow width")
        XCTAssertEqual(dText.minX, dArrow.maxX + 3, accuracy: 0.5, "\(tag) dl arrow gap")
        XCTAssertEqual(uText.minX, uArrow.maxX + 3, accuracy: 0.5, "\(tag) ul arrow gap")
        XCTAssertEqual(dArrow.minX, 16, accuracy: 1, "\(tag) dl arrow x")
        if a1 + a2 + 8 <= win {
            XCTAssertEqual(dl?.font?.pointSize, 13, "\(tag)")
            XCTAssertEqual(uArrow.minX, dText.maxX + min(22, win - a1 - a2), accuracy: 1, "\(tag) single-row gap")
            XCTAssertEqual(uArrow.midY, dArrow.midY, accuracy: 1, "\(tag) same row")
        } else {
            XCTAssertEqual(uArrow.minX, 16, accuracy: 1, "\(tag) stacked ul x")
            XCTAssertLessThan(dText.maxY, uText.minY, "\(tag) stacked order")
            let size = dl?.font?.pointSize ?? 0, usize = ul?.font?.pointSize ?? 0
            XCTAssertTrue((11...13).contains(size) && (11...13).contains(usize), "\(tag) stacked sizes \(size) \(usize)")
            if a1 <= win { XCTAssertEqual(size, 13, "\(tag)") }
            if a2 <= win { XCTAssertEqual(usize, 13, "\(tag)") }
        }
        let frames = [("dlArrow", dArrow), ("dlText", dText), ("ulArrow", uArrow), ("ulText", uText)]
        assertContained(frames, geo.upperW, view, "network", origin, tag)
    }

    // MARK: Honesty, controls, accessibility, idempotence

    func testLiveStatusLabelsAndOnlyLiveUsesGreenDot() {
        let rows: [(OverviewLiveStatus, String, String)] = [(.live, "Live", "green"), (.measuring, "Measuring", "amber"),
                                                           (.stale, "Stale", "amber"), (.notLive, "Not live", "gray")]
        var actual: [[String]] = []
        for (status, _, _) in rows {
            let view = laidOut(disp(status: status), 856, 640)
            view.appearance = NSAppearance(named: .aqua)
            let dot = ovFrame(view, "overview.header.statusdot")
            let rep = ovBitmap(of: view)
            actual.append([ovText(view, "overview.header.status") ?? "<missing>",
                           classify(dot.flatMap { ovPixel(rep, $0.midX, $0.midY) })])
        }
        XCTAssertEqual(actual, rows.map { [$0.1, $0.2] })
        let view = laidOut(.unavailable, 856, 640)
        XCTAssertEqual(ovFind(view, "overview.header.status")?.accessibilityLabel(), "Status: Not live")
        XCTAssertEqual(ovFind(view, "overview.header.statusdot")?.isAccessibilityElement(), false)
    }

    func testTwoFutureButtonsAreDisabledWithoutTargetOrAction() {
        let view = laidOut(referenceDisplay, 856, 640)
        XCTAssertEqual(ovAll(view).compactMap { ($0 as? NSButton)?.title }.sorted(), ["Activity Monitor", "Analyze Disk", "View Battery"])
        let rows: [(String, String, String?)] = [("viewBattery", "View Battery", nil),
            ("analyzeDisk", "Analyze Disk", "Unavailable until disk analysis is available")]
        for (id, title, help) in rows {
            let button = ovFind(view, "overview.button.\(id)") as? NSButton
            XCTAssertNotNil(button, id)
            XCTAssertEqual(button?.title, title)
            XCTAssertEqual(button?.isEnabled, false, id)
            XCTAssertNil(button?.target, id); XCTAssertNil(button?.action, id)
            XCTAssertEqual(button?.accessibilityLabel(), title)
            XCTAssertEqual(button?.toolTip, button?.accessibilityHelp(), id)
            if let help { XCTAssertEqual(button?.accessibilityHelp(), help) } else {
                XCTAssertTrue(button?.accessibilityHelp()?.hasPrefix("Unavailable until ") == true && button?.accessibilityHelp()?.hasSuffix(" is available") == true, id)
            }
        }
        let activityMonitor = ovFind(view, "overview.memory.openActivityMonitor") as? NSButton
        XCTAssertNotNil(activityMonitor)
        XCTAssertEqual(activityMonitor?.title, "Activity Monitor")
        XCTAssertEqual(activityMonitor?.toolTip, "Open Activity Monitor")
        XCTAssertEqual(activityMonitor?.isEnabled, true)
        XCTAssertNotNil(activityMonitor?.target)
        XCTAssertNotNil(activityMonitor?.action)
        XCTAssertEqual(ovAll(view).filter { $0 is NSTextField && ($0 as? NSTextField)?.isEditable == true }.count, 0, "Nothing to type into")
    }

    func testAccessibilityGroupsChildrenAndStatesWithoutLiveTimes() {
        func blob(_ card: NSView?) -> String {
            let kids = (card?.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
            let parts = [card?.accessibilityLabel() ?? ""] + kids.flatMap { [$0.accessibilityLabel() ?? "", ($0.accessibilityValue() as? String) ?? "", $0.accessibilityHelp() ?? ""] }
            return norm(parts.joined(separator: " | ")) ?? ""
        }
        let view = laidOut(disp(cpu: v(4), gpu: v(7), memory: s(51), temperature: na, fan: na, download: v(1), upload: v(2)), 856, 640)
        let labels = upperCards.map { ovFind(view, "overview.card.\($0)")?.accessibilityLabel() }
        // Network with two current readings has no approved literal label; it must still be a non-empty group label.
        XCTAssertEqual(labels.prefix(2).map { norm($0) }, ["CPU 4 percent", "Memory, stale, as of 9:41 AM"])
        XCTAssertFalse((labels[2] ?? "").isEmpty)
        for name in upperCards + ["battery", "disk"] {
            let card = ovFind(view, "overview.card.\(name)")
            XCTAssertEqual(card?.isAccessibilityElement(), true, name)
            XCTAssertEqual(card?.accessibilityRole(), .group, name)
        }
        let counts = upperCards.map { (ovFind(view, "overview.card.\($0)")?.accessibilityChildren() ?? []).count }
        XCTAssertEqual(counts, [4, 1, 2], "CPU: usage, GPU, temperature and fan")
        XCTAssertTrue(blob(ovFind(view, "overview.card.cpu")).contains("updated 9:41 AM"), blob(ovFind(view, "overview.card.cpu")))
        let invalid = laidOut(disp(cpu: v(150)), 856, 640)
        let invalidBlob = blob(ovFind(invalid, "overview.card.cpu"))
        XCTAssertTrue(invalidBlob.contains("invalid value") && !invalidBlob.contains("150"), invalidBlob)
        let off = laidOut(.unavailable, 856, 640)
        XCTAssertEqual(upperCards.map { ovFind(off, "overview.card.\($0)")?.accessibilityLabel() },
                       ["CPU, unavailable", "Memory, unavailable", "Network, unavailable"])
        for id in ["overview.header.statusdot", "overview.battery.glyph", "overview.disk.icon", "overview.graph.cpu", "overview.graph.network"] {
            XCTAssertEqual(ovFind(off, id)?.isAccessibilityElement(), false, id)
        }
    }

    func testApplyIsIdempotentAndLeavesNoStaleState() {
        struct Snap: Equatable { let id: String; let frame: CGRect; let text: String?; let hidden: Bool }
        func snap(_ view: NSView) -> [Snap] {
            view.layoutSubtreeIfNeeded()
            return ovAll(view).filter { !$0.accessibilityIdentifier().isEmpty }.map {
                Snap(id: $0.accessibilityIdentifier(), frame: ovTopFrame($0, in: view), text: ($0 as? NSTextField)?.stringValue, hidden: $0.isHidden)
            }
        }
        let view = laidOut(referenceDisplay, 856, 640)
        let identities = ovAll(view).map(ObjectIdentifier.init), first = snap(view)
        XCTAssertFalse(first.isEmpty)
        view.apply(referenceDisplay)
        XCTAssertEqual(snap(view), first)
        XCTAssertEqual(ovAll(view).map(ObjectIdentifier.init), identities)
        view.apply(.unavailable)
        XCTAssertEqual(snap(view), snap(laidOut(.unavailable, 856, 640)))
        view.apply(referenceDisplay)
        XCTAssertEqual(snap(view), first)
    }

    // MARK: Actual offscreen renders (synthetic views only)

    private struct Look { let name: String; let dark: Bool
        var sidebar: (Int, Int, Int) { dark ? (32, 35, 41) : (234, 238, 246) }
        var pane: (Int, Int, Int) { dark ? (23, 24, 28) : (250, 250, 252) }
        var card: (Int, Int, Int) { dark ? (35, 37, 43) : (255, 255, 255) }
        var track: (Int, Int, Int) { dark ? (61, 63, 68) : (233, 234, 238) }
    }
    private let looks = [Look(name: "light", dark: false), Look(name: "dark", dark: true)]
    private struct Rendered { let shell: WindowNavigationShell; let root: NSView; let rep: NSBitmapImageRep? }

    private func render(_ display: OverviewDisplay?, _ size: CGSize, _ look: Look) -> Rendered {
        let shell = WindowNavigationShell(makeContent: { page in
            if page == .overview, let display { return WindowPageContent(view: OverviewView(display: display), attach: { _ in {} }) }
            return WindowNavigationShell.defaultContent(page)
        }, deliverOnMain: { $0() })
        shell.view.frame = NSRect(origin: .zero, size: size)
        let root: NSView = shell.view
        root.appearance = NSAppearance(named: look.dark ? .darkAqua : .aqua)
        root.layoutSubtreeIfNeeded()
        return Rendered(shell: shell, root: root, rep: ovBitmap(of: root))
    }

    func testRenderMatrixPaintsSidebarPaneCardsAndKeepsCardGapsClear() {
        let cases: [(String, OverviewDisplay?, CGSize)] = [
            ("app-unavailable-1040x640", nil, CGSize(width: 1040, height: 640)),
            ("fixture-reference-1040x640", referenceDisplay, CGSize(width: 1040, height: 640)),
            ("app-unavailable-940x620", nil, CGSize(width: 940, height: 620)),
            ("fixture-reference-940x620", referenceDisplay, CGSize(width: 940, height: 620)),
            ("fixture-longvalues-1040x640", longDisplay, CGSize(width: 1040, height: 640)),
            ("fixture-longvalues-940x620", longDisplay, CGSize(width: 940, height: 620)),
        ]
        for (name, display, size) in cases {
            var panes: [RGBKey: OVRGB?] = [:]
            for look in looks {
                let r = render(display, size, look), tag = "\(name)-\(look.name)"
                XCTAssertEqual(r.rep?.pixelsWide, Int(size.width) * 2, tag)
                XCTAssertEqual(r.rep?.pixelsHigh, Int(size.height) * 2, tag)
                let geo = Geo(w: size.width - 184, h: size.height)
                ovExpectPixel(r.rep, 3, 300, look.sidebar, tol: 6, "\(tag) sidebar fill")
                ovExpectPixel(r.rep, 187, 300, look.pane, tol: 6, "\(tag) pane fill")
                ovExpectPixel(r.rep, 184 + geo.upperX(0) + geo.upperW / 2, 109 + 6, look.card, tol: 6, "\(tag) card fill")
                panes[RGBKey(dark: look.dark)] = ovPixel(r.rep, 187, 300)
                var distinct = Set<[Int]>()
                for gx in 0..<33 { for gy in 0..<21 {
                    if let p = ovPixel(r.rep, size.width * (CGFloat(gx) + 0.5) / 33, size.height * (CGFloat(gy) + 0.5) / 21) {
                        distinct.insert([p.r / 8, p.g / 8, p.b / 8])
                    }
                } }
                XCTAssertGreaterThanOrEqual(distinct.count, 5, "\(tag) not blank")
                for i in 0..<2 {
                    let gapX = 184 + geo.upperX(i) + geo.upperW + 5
                    for y in [40, 55, 70, 85, 100] as [CGFloat] {
                        ovExpectPixel(r.rep, gapX, 109 + y, look.pane, tol: 8, "\(tag) gap \(i) clear at y\(y)")
                    }
                }
                let clip = clipped(r.shell.view)
                XCTAssertEqual(clip, [], tag)
                XCTAssertFalse(ovAll(r.shell.view).compactMap { ($0 as? NSTextField)?.stringValue }.contains { $0.contains("SYNTHETIC") })
            }
            let light = panes[RGBKey(dark: false)] ?? nil, dark = panes[RGBKey(dark: true)] ?? nil
            XCTAssertTrue(light != nil && dark != nil && light != dark, "\(name): dark pane must differ from light")
        }
    }

    func testMeasuredLabelPaintsTrailingPeriodAtItsRightEdge() {
        // The Overview's own sentence ending in a period left with the AI Assistant card;
        // the same measured label is drawn on a card, as the page draws them.
        for look in looks {
            for size: CGFloat in [11, 13] {
                let card = OverviewCardView(id: "test.card")
                card.frame = NSRect(x: 0, y: 0, width: 420, height: 60)
                card.appearance = NSAppearance(named: look.dark ? .darkAqua : .aqua)
                let label = OverviewLabel(id: "test.label", font: .systemFont(ofSize: size), color: .secondaryLabelColor)
                label.stringValue = "Check important numbers in Haris."
                card.addSubview(label)
                label.place(x: 17, midY: 30)
                let tag = "\(look.name)-\(Int(size))"
                guard let frame = ovFrame(card, "test.label"), let rep = ovBitmap(of: card) else {
                    XCTFail("\(tag) label render missing")
                    continue
                }
                var trailingInk = false
                for xStep in 0..<20 where !trailingInk {
                    for yStep in 0..<Int(frame.height * 8) where !trailingInk {
                        let x = frame.maxX - 2.5 + CGFloat(xStep) * 0.125
                        let y = frame.minY + CGFloat(yStep) * 0.125
                        if let pixel = ovPixel(rep, x, y) {
                            let brightness = max(pixel.r, pixel.g, pixel.b)
                            trailingInk = look.dark ? brightness > 140 : brightness < 180
                        }
                    }
                }
                XCTAssertTrue(trailingInk, "\(tag) final punctuation must be painted inside the measured frame")
            }
        }
    }

    func testMeasuredLargeValueRemainsVerticallyCenteredInsideItsFrame() {
        for size in [CGSize(width: 1040, height: 640), CGSize(width: 940, height: 620)] {
            for look in looks {
                let r = render(referenceDisplay, size, look), tag = "\(Int(size.width))-\(look.name)"
                guard let frame = ovFrame(r.root, "overview.battery.percent"), let rep = r.rep else {
                    XCTFail("\(tag) battery percent render missing")
                    continue
                }
                var inkY: [CGFloat] = []
                for xStep in 0..<Int(frame.width * 4) {
                    for yStep in 0..<Int(frame.height * 8) {
                        let x = frame.minX + CGFloat(xStep) * 0.25
                        let y = frame.minY + CGFloat(yStep) * 0.125
                        if let pixel = ovPixel(rep, x, y) {
                            let brightness = max(pixel.r, pixel.g, pixel.b)
                            if look.dark ? brightness > 140 : brightness < 180 { inkY.append(y) }
                        }
                    }
                }
                XCTAssertFalse(inkY.isEmpty, "\(tag) battery percent must paint inside its frame")
                if !inkY.isEmpty {
                    XCTAssertEqual(inkY.reduce(0, +) / CGFloat(inkY.count), frame.midY, accuracy: 4,
                                   "\(tag) battery percent ink should remain vertically centered")
                }
            }
        }
    }

    private struct RGBKey: Hashable { let dark: Bool }

    func testRenderedFixtureBarsShowGreenBatteryAndDiskSegments() {
        for size in [CGSize(width: 1040, height: 640), CGSize(width: 940, height: 620)] {
            for look in looks {
                let r = render(referenceDisplay, size, look), tag = "\(Int(size.width))-\(look.name)"
                guard let batteryBar = ovFrame(r.root, "overview.battery.bar"),
                      let diskBar = ovFrame(r.root, "overview.disk.bar") else { XCTFail("\(tag) bars missing"); continue }
                let bx = batteryBar.minX, bw = batteryBar.width, by = batteryBar.midY
                XCTAssertEqual(classify(ovPixel(r.rep, bx + bw * 0.4, by)), "green", "\(tag) battery fill at 40%")
                ovExpectPixel(r.rep, bx + bw * 0.9, by, look.track, tol: 10, "\(tag) battery track at 90%")
                let dx = diskBar.minX, dw = diskBar.width, dy = diskBar.midY
                let blue = ovPixel(r.rep, dx + dw * 0.018, dy), purple = ovPixel(r.rep, dx + dw * 0.048, dy), other = ovPixel(r.rep, dx + dw * 0.078, dy)
                XCTAssertTrue(blue.map { $0.b > $0.r + 60 && $0.b > $0.g + 20 } == true, "\(tag) blue \(String(describing: blue))")
                XCTAssertTrue(purple.map { $0.r > $0.g + 40 && $0.b > $0.g + 40 } == true, "\(tag) purple \(String(describing: purple))")
                // B8: Other is grey (approved mockup, option B).
                XCTAssertTrue(other.map { abs(Int($0.r) - Int($0.g)) < 16 && abs(Int($0.b) - Int($0.g)) < 20 && $0.g > 110 && $0.g < 175 } == true,
                              "\(tag) grey Other \(String(describing: other))")
                ovExpectPixel(r.rep, dx + dw * 0.5, dy, look.track, tol: 10, "\(tag) disk track")
            }
        }
    }

    func testRenderedUnavailableBarsAreBareTracks() {
        for look in looks {
            let r = render(nil, CGSize(width: 1040, height: 640), look)
            guard let batteryBar = ovFrame(r.root, "overview.battery.bar"),
                  let diskBar = ovFrame(r.root, "overview.disk.bar") else { XCTFail("bars missing"); continue }
            ovExpectPixel(r.rep, batteryBar.minX + batteryBar.width * 0.1, batteryBar.midY, look.track, tol: 10, "\(look.name) battery bare track")
            ovExpectPixel(r.rep, diskBar.minX + diskBar.width * 0.1, diskBar.midY, look.track, tol: 10, "\(look.name) disk bare track")
        }
    }

    func testRenderedSelectedSidebarRowIsTintedAndOthersMatchSidebar() {
        for look in looks {
            let r = render(nil, CGSize(width: 1040, height: 640), look)
            let selected = ovPixel(r.rep, 13, 104), other = ovPixel(r.rep, 13, 146)
            XCTAssertNotNil(selected); XCTAssertNotNil(other)
            if look.dark {
                XCTAssertTrue(selected != nil && other != nil && selected != other, "dark selection must differ")
                XCTAssertTrue((selected.map { $0.b - $0.r } ?? 0) > (other.map { $0.b - $0.r } ?? 0) + 15, "dark selection bluer")
            } else {
                ovExpectPixel(r.rep, 13, 104, (197, 212, 244), tol: 12, "light selected row")
            }
            ovExpectPixel(r.rep, 13, 146, look.sidebar, tol: 6, "\(look.name) unselected row is sidebar fill")
        }
    }

    // MARK: Astra repair — sidebar reference fidelity

    private func navButtons(_ root: NSView) -> [NSButton] {
        (0..<9).compactMap { i in ovFind(root, "sidebar.item.\(i)") as? NSButton }
    }

    func testSidebarGeometryMatchesReference168x38RowsX8Y85Pitch42SettingsBottom18() {
        let r = render(nil, CGSize(width: 1040, height: 640), looks[0])
        let root = r.shell.view
        ovExpect(ovFrame(root, "sidebar.root"), "sidebar", x: 0, w: 184, h: 640)
        let buttons = navButtons(root)
        XCTAssertEqual(buttons.count, 9)
        for (i, button) in buttons.enumerated() where i < 8 {
            ovExpect(ovTopFrame(button, in: root), "row \(i)", x: 8, y: 85 + 42 * CGFloat(i), w: 168, h: 38, tol: 0.5)
        }
        if let settings = buttons.last {
            ovExpect(ovTopFrame(settings, in: root), "settings", x: 8, w: 168, h: 38, tol: 0.5)
            XCTAssertEqual(ovTopFrame(settings, in: root).maxY, 640 - 18, accuracy: 0.5)
        }
    }

    func testSidebarIconsAreReferenceOutlineGlyphsAllMonochrome() {
        let r = render(nil, CGSize(width: 1040, height: 640), looks[0])
        let buttons = navButtons(r.shell.view).compactMap { $0 as? SidebarNavButton }
        XCTAssertEqual(buttons.map(\.symbol), ["house", "menubar.rectangle", "battery.100", "chart.xyaxis.line", "cylinder.split.1x2",
                                               "square.grid.2x2", "puzzlepiece.extension", "bell", "gearshape"])
        for (i, button) in buttons.enumerated() {
            XCTAssertEqual(button.tint, .secondaryLabelColor, "icon \(i) must be subdued monochrome")
        }
    }

    func testRenderedSidebarIconsAreMonochromeAndBrandIsBareGreenBattery() {
        for look in looks {
            let r = render(nil, CGSize(width: 1040, height: 640), look), tag = look.name
            var rows: [(Int, CGFloat)] = []
            for i in 0..<8 { rows.append((i, 85 + 42 * CGFloat(i))) }
            rows.append((8, 640 - 18 - 38))
            for (i, top) in rows where i != 0 {
                var colorful = 0
                for x in stride(from: CGFloat(14), to: 34, by: 0.5) { for y in stride(from: top, to: top + 38, by: 0.5) {
                    guard let p = ovPixel(r.rep, x, y) else { continue }
                    if max(p.r, p.g, p.b) - min(p.r, p.g, p.b) > 35 { colorful += 1 }
                } }
                XCTAssertEqual(colorful, 0, "\(tag) row \(i) icon must be monochrome")
            }
            var green = 0, blue = 0
            for x in stride(from: CGFloat(16), to: 48, by: 0.5) { for y in stride(from: CGFloat(44), to: 76, by: 0.5) {
                guard let p = ovPixel(r.rep, x, y) else { continue }
                if classify(p) == "green" { green += 1 }
                if p.b > p.r + 60 && p.b > p.g + 20 { blue += 1 }
            } }
            XCTAssertGreaterThan(green, 10, "\(tag) brand battery is green")
            XCTAssertEqual(blue, 0, "\(tag) no blue brand tile")
        }
    }

    // MARK: Astra repair — states, captions, colors

    func testNetworkCaptionReportsWorstStateIndependentOfOrder() {
        let f = OverviewFormat(timeZone: gmt)
        let failed = OverviewReading.unavailable(.failed)
        let pairs: [(OverviewReading, OverviewReading, String?)] = [
            (s(1), failed, "Unavailable"), (v(1), failed, "Unavailable"), (s(1), na, "Not connected"),
            (s(1), .measuring, "Measuring…"), (v(1), v(2), nil), (s(1), v(2), "Stale · 9:41 AM"),
            (na, failed, "Unavailable"), (.unavailable(.unsupported), na, "Not connected"),
            (s(1, t0), s(2, t1), "Stale · 3:05 PM"),
        ]
        for (a, b, want) in pairs {
            XCTAssertEqual(norm(f.networkCaption(a, b)), want == "Stale · 3:05 PM" ? norm(f.networkCaption(b, a)) : want)
            XCTAssertEqual(norm(f.networkCaption(b, a)), norm(f.networkCaption(a, b)), "order must not matter")
            let view = laidOut(disp(download: a, upload: b), 856, 640)
            let swapped = laidOut(disp(download: b, upload: a), 856, 640)
            XCTAssertEqual(norm(ovText(view, "overview.caption.network")), norm(ovText(swapped, "overview.caption.network")))
            if want != "Stale · 3:05 PM" { XCTAssertEqual(norm(ovText(view, "overview.caption.network")), want) }
        }
    }

    func testStaleAndUnavailableValuesUseSeparateSemanticColorsWithoutGeometryChange() {
        let ids = ["overview.value.cpu", "overview.value.memory", "overview.cpu.temperature", "overview.download",
                   "overview.upload", "overview.battery.percent", "overview.battery.health", "overview.battery.cycles",
                   "overview.battery.temperature", "overview.disk.summary"]
        func colors(_ d: OverviewDisplay) -> [NSColor?] {
            let view = laidOut(d, 856, 640)
            return ids.map { (ovFind(view, $0) as? NSTextField)?.textColor }
        }
        let current = colors(referenceDisplay)
        XCTAssertEqual(current, ids.map { _ in NSColor.labelColor })
        let staleDisplay = disp(cpu: s(4), memory: s(51), temperature: s(34), download: s(1), upload: s(2), charge: s(80),
                                health: s(100), cycles: s(4), batteryTemp: s(25), capacity: ts("91%"),
                                disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, stale: true))
        XCTAssertEqual(colors(staleDisplay), ids.map { _ in NSColor.secondaryLabelColor })
        XCTAssertEqual(colors(.unavailable), ids.map { _ in NSColor.tertiaryLabelColor })
        // Same text, same frames: color is the only difference.
        func frames(_ d: OverviewDisplay) -> [CGRect?] { let view = laidOut(d, 856, 640); return ids.map { ovFrame(view, $0) } }
        let sameText = disp(cpu: s(4), memory: s(51), temperature: s(34), download: s(1), upload: s(2), charge: s(80),
                            health: s(100), cycles: s(4), batteryTemp: s(25), capacity: ts("91%"),
                            disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, stale: false))
        XCTAssertEqual(frames(staleDisplay), frames(sameText))
        // Recovery: stale then current returns to the primary color.
        let view = laidOut(staleDisplay, 856, 640)
        view.apply(referenceDisplay)
        XCTAssertEqual(ids.map { (ovFind(view, $0) as? NSTextField)?.textColor }, current)
    }

    func testRenderedTextColorRolesFollowSemanticLabelColorsInBothAppearances() {
        enum Role { case primary, secondary, tertiary }
        // CPU, memory, temperature, GPU, fan, download, upload, battery rows, disk.
        let ids = ["overview.value.cpu", "overview.value.memory", "overview.cpu.temperature",
                   "overview.secondary.cpu", "overview.cpu.fan", "overview.download", "overview.upload",
                   "overview.battery.percent", "overview.battery.health", "overview.battery.cycles",
                   "overview.battery.temperature", "overview.disk.summary"]
        let staleDisplay = disp(status: .stale, cpu: s(4), gpu: s(7), memory: s(51), temperature: s(34), fan: s(1240),
                                download: s(1), upload: s(2), charge: s(80), health: s(100), cycles: s(4),
                                batteryTemp: s(25), capacity: ts("91%"),
                                disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, stale: true))
        let measuringDisplay = disp(cpu: .measuring, gpu: .measuring, memory: .measuring, temperature: .measuring,
                                    fan: .measuring, download: .measuring, upload: .measuring, charge: .measuring,
                                    health: .measuring, cycles: .measuring, batteryTemp: .measuring,
                                    capacity: .measuring, disk: .measuring)
        let invalidDisplay = disp(cpu: v(150), gpu: v(-1), memory: v(.nan), temperature: v(500), fan: v(-5),
                                  download: v(-1), upload: v(.infinity), charge: v(101), health: v(-3), cycles: v(-1),
                                  batteryTemp: v(900))
        // GPU is secondary text when it holds a number (current or stale), tertiary otherwise. The fan is a
        // value in the CPU card's Temperature | Fan row since Issue #491, like Memory's Used | Swap.
        let cases: [(String, OverviewDisplay, [Role])] = [
            ("current", referenceDisplay, [.primary, .primary, .primary, .secondary, .primary, .primary, .primary,
                                           .primary, .primary, .primary, .primary, .primary]),
            ("stale", staleDisplay, [.secondary, .secondary, .secondary, .secondary, .secondary, .secondary, .secondary,
                                     .secondary, .secondary, .secondary, .secondary, .secondary]),
            ("unavailable", .unavailable, ids.map { _ in .tertiary }),
            ("measuring", measuringDisplay, ids.map { _ in .tertiary }),
            ("invalid", invalidDisplay, ids.map { _ in .tertiary }),
        ]
        func role(_ r: Role) -> NSColor {
            switch r {
            case .primary: return NSColor.labelColor
            case .secondary: return NSColor.secondaryLabelColor
            case .tertiary: return NSColor.tertiaryLabelColor
            }
        }
        func rgba(_ color: NSColor?, _ appearance: NSAppearance) -> [CGFloat]? {
            var out: [CGFloat]?
            appearance.performAsCurrentDrawingAppearance {
                guard let c = color?.usingColorSpace(.sRGB) else { return }
                out = [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent]
            }
            return out
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: name) else { XCTFail("missing \(name)"); continue }
            // The three roles must be distinguishable, so a wrong role cannot pass.
            let resolved = [Role.primary, .secondary, .tertiary].map { rgba(role($0), appearance) }
            XCTAssertEqual(Set(resolved.map { "\($0 ?? [])" }).count, 3, "\(name.rawValue) roles must differ")
            for (state, display, roles) in cases {
                let view = laidOut(display, 856, 640)
                view.appearance = appearance
                for (id, expected) in zip(ids, roles) {
                    let actual = (ovFind(view, id) as? NSTextField)?.textColor
                    XCTAssertNotNil(actual, "\(id) missing")
                    XCTAssertEqual(rgba(actual, appearance), rgba(role(expected), appearance),
                                   "\(state) \(id) in \(name.rawValue)")
                }
            }
            // Recovery: stale then current returns every value to its current role.
            let view = laidOut(staleDisplay, 856, 640)
            view.appearance = appearance
            view.apply(referenceDisplay)
            for (id, expected) in zip(ids, cases[0].2) {
                XCTAssertEqual(rgba((ovFind(view, id) as? NSTextField)?.textColor, appearance),
                               rgba(role(expected), appearance), "recovery \(id) in \(name.rawValue)")
            }
        }
    }

    func testUpperCaptionSitsInsideGraphTopLeftAndIsNeverClipped() {
        let displays = [disp(cpu: s(4), memory: .measuring, temperature: na, download: s(1), upload: .unavailable(.failed)),
                        disp(cpu: v(150), memory: .unavailable(.unsupported), temperature: .unavailable(.noBattery), download: na, upload: na)]
        for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
            let geo = Geo(w: w, h: h)
            for display in displays {
                let view = laidOut(display, w, h)
                for (i, name) in upperCards.enumerated() {
                    guard let caption = ovFrame(view, "overview.caption.\(name)"), ovText(view, "overview.caption.\(name)") != nil,
                          let graph = ovFrame(view, "overview.graph.\(name)") else { XCTFail("\(name) caption/graph missing"); continue }
                    let tag = "\(name)@\(Int(w))"
                    guard let card = ovFrame(view, "overview.card.\(name)") else { XCTFail("\(tag) card missing"); continue }
                    XCTAssertTrue(card.contains(graph), "\(tag) graph inside card")
                    XCTAssertGreaterThanOrEqual(graph.height, 24, "\(tag) readable graph height")
                    XCTAssertTrue(graph.insetBy(dx: -0.5, dy: -0.5).contains(caption), "\(tag) caption \(caption) outside graph \(graph)")
                    XCTAssertLessThanOrEqual(caption.minX - graph.minX, 8, "\(tag) caption left")
                    XCTAssertLessThanOrEqual(caption.minY - graph.minY, 8, "\(tag) caption top")
                    XCTAssertLessThanOrEqual(caption.maxX, geo.upperX(i) + geo.upperW - 12 + 0.5, "\(tag) caption right")
                    XCTAssertLessThanOrEqual(caption.maxY, card.maxY - 8, "\(tag) caption bottom")
                }
                XCTAssertEqual(clipped(view), [])
            }
        }
    }

    // MARK: Astra repair — accessibility tree traversal

    private func axChildren(_ node: Any) -> [Any] {
        if let view = node as? NSView { return view.accessibilityChildren() ?? [] }
        if let element = node as? NSAccessibilityElement { return element.accessibilityChildren() ?? [] }
        return []
    }
    private func axTree(_ node: Any) -> [Any] { axChildren(node).flatMap { [$0] + axTree($0) } }
    private func axLabel(_ node: Any) -> String? {
        (node as? NSView)?.accessibilityLabel() ?? (node as? NSAccessibilityElement)?.accessibilityLabel()
    }
    private func axValue(_ node: Any) -> String? {
        ((node as? NSView)?.accessibilityValue() as? String) ?? ((node as? NSAccessibilityElement)?.accessibilityValue() as? String)
    }

    func testAccessibilityTreeIncludesBatteryActionAndDiskBreakdown() {
        let view = laidOut(referenceDisplay, 856, 640)
        let battery = axTree(ovFind(view, "overview.card.battery") as Any)
        XCTAssertEqual(battery.compactMap(axLabel).filter { ["Charge", "Raw capacity estimate", "Cycles", "Temperature"].contains($0) }.count, 4)
        let viewButton = battery.compactMap { $0 as? NSButton }.first
        XCTAssertEqual(viewButton?.title, "View Battery")
        XCTAssertEqual(viewButton?.isEnabled, false)
        XCTAssertTrue(viewButton === ovFind(view, "overview.button.viewBattery"))

        let disk = axTree(ovFind(view, "overview.card.disk") as Any)
        let breakdown = disk.compactMap { node in axValue(node).flatMap { value in axLabel(node).map { [$0, value] } } }
        for row in [["Applications", "72 GB"], ["Documents", "48 GB"], ["Other", "73 GB"], ["Available", "1.8 TB"]] {
            XCTAssertTrue(breakdown.contains(row), "disk breakdown missing \(row) in \(breakdown)")
        }
        XCTAssertEqual(disk.compactMap { $0 as? NSButton }.map(\.title), ["Analyze Disk"])
        XCTAssertEqual(disk.compactMap { $0 as? NSButton }.first?.isEnabled, false)

        XCTAssertNil(ovFind(view, "overview.card.assistant"), "No AI Assistant card")

        let off = laidOut(.unavailable, 856, 640)
        XCTAssertEqual(axTree(ovFind(off, "overview.card.disk") as Any).compactMap { $0 as? NSButton }.map(\.title), ["Analyze Disk"])
        XCTAssertEqual(axTree(ovFind(off, "overview.card.disk") as Any).compactMap(axLabel).filter { $0 == "Applications" }, [])
    }

    // MARK: Disk available color and accessibility state

    func testDiskAvailableLabelUsesSemanticColorsInBothAppearancesAndRecovers() {
        let current = disp(disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, refCats))
        let stale = disp(disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, stale: true, refCats))
        let invalid = disp(disk: cap(5, 0, 0))
        let cases: [(String, OverviewDisplay, NSColor)] = [
            ("current", current, .secondaryLabelColor), ("stale", stale, .secondaryLabelColor),
            ("measuring", disp(disk: .measuring), .tertiaryLabelColor),
            ("unavailable", disp(disk: .unavailable(.failed)), .tertiaryLabelColor),
            ("invalid", invalid, .tertiaryLabelColor)]
        func rgba(_ color: NSColor?, _ appearance: NSAppearance) -> [CGFloat]? {
            var out: [CGFloat]?
            appearance.performAsCurrentDrawingAppearance {
                guard let c = color?.usingColorSpace(.sRGB) else { return }
                out = [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent]
            }
            return out
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: name) else { XCTFail("missing \(name)"); continue }
            for (state, display, expected) in cases {
                let view = laidOut(display, 856, 640)
                view.appearance = appearance
                let actual = (ovFind(view, "overview.disk.available") as? NSTextField)?.textColor
                XCTAssertNotNil(actual, "\(state) available label missing")
                XCTAssertEqual(rgba(actual, appearance), rgba(expected, appearance), "\(state) in \(name.rawValue)")
            }
            XCTAssertNotEqual(rgba(.secondaryLabelColor, appearance), rgba(.tertiaryLabelColor, appearance))
            // Recovery: measuring, then stale, then current each return to the right role without moving the label.
            let view = laidOut(disp(disk: .measuring), 856, 640)
            view.appearance = appearance
            view.apply(stale)
            XCTAssertEqual(rgba((ovFind(view, "overview.disk.available") as? NSTextField)?.textColor, appearance),
                           rgba(.secondaryLabelColor, appearance), "stale recovery in \(name.rawValue)")
            view.apply(.unavailable)
            XCTAssertEqual(rgba((ovFind(view, "overview.disk.available") as? NSTextField)?.textColor, appearance),
                           rgba(.tertiaryLabelColor, appearance), "unavailable in \(name.rawValue)")
            view.apply(current)
            XCTAssertEqual(rgba((ovFind(view, "overview.disk.available") as? NSTextField)?.textColor, appearance),
                           rgba(.secondaryLabelColor, appearance), "current recovery in \(name.rawValue)")
        }
        // Color only: layout is identical for current and stale.
        XCTAssertEqual(ovFrame(laidOut(current, 856, 640), "overview.disk.available"),
                       ovFrame(laidOut(stale, 856, 640), "overview.disk.available"))
    }

    func testDiskAccessibilityCarriesStateStalenessAndTimeToSummaryAvailableAndCategoryRows() {
        func help(_ node: Any) -> String? {
            (node as? NSView)?.accessibilityHelp() ?? (node as? NSAccessibilityElement)?.accessibilityHelp()
        }
        func nodes(_ display: OverviewDisplay) -> (label: String?, byLabel: [String: (value: String?, help: String?)]) {
            let view = OverviewView(display: display, timeZone: gmt)
            view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
            view.layoutSubtreeIfNeeded()
            let card = ovFind(view, "overview.card.disk")
            var map: [String: (String?, String?)] = [:]
            for node in axTree(card as Any) { if let l = axLabel(node), !(node is NSButton) { map[l] = (axValue(node), help(node)) } }
            return (axLabel(card as Any), map)
        }
        let rows = ["Applications", "Documents", "Other", "Available"]

        let live = nodes(disp(disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, refCats)))
        XCTAssertEqual(live.label, "Disk, 193 GB used of 2 TB")
        XCTAssertEqual(norm(live.byLabel["Disk usage"]?.help), "Current, updated 9:41 AM")
        XCTAssertEqual(norm(live.byLabel["Disk available"]?.help), "Current, updated 9:41 AM")
        XCTAssertEqual(live.byLabel["Disk available"]?.value, "1.8 TB available")
        for r in rows { XCTAssertEqual(norm(live.byLabel[r]?.help), "Current, updated 9:41 AM", "current \(r)") }

        let stale = nodes(disp(disk: cap(193_000_000_000, 2_000_000_000_000, 1_800_000_000_000, stale: true, refCats)))
        XCTAssertEqual(norm(stale.label), "Disk, 193 GB used of 2 TB, stale, as of 9:41 AM")
        XCTAssertEqual(norm(stale.byLabel["Disk usage"]?.help), "Stale, as of 9:41 AM")
        XCTAssertEqual(norm(stale.byLabel["Disk available"]?.help), "Stale, as of 9:41 AM")
        for r in rows { XCTAssertEqual(norm(stale.byLabel[r]?.help), "Stale, as of 9:41 AM", "stale \(r)") }

        let measuring = nodes(disp(disk: .measuring))
        XCTAssertEqual(measuring.label, "Disk, measuring")
        XCTAssertEqual(measuring.byLabel["Disk usage"]?.value, "measuring")
        XCTAssertEqual(measuring.byLabel["Disk available"]?.value, "measuring")
        for r in rows { XCTAssertNil(measuring.byLabel[r], "measuring has no \(r) row") }

        let unavailable = nodes(disp(disk: .unavailable(.failed)))
        XCTAssertEqual(unavailable.label, "Disk, unavailable")
        XCTAssertEqual(unavailable.byLabel["Disk usage"]?.value, "unavailable")
        XCTAssertEqual(unavailable.byLabel["Disk available"]?.value, "unavailable")
        for r in rows { XCTAssertNil(unavailable.byLabel[r], "unavailable has no \(r) row") }
    }

    // MARK: B9 US4: the capacity row is named by its figure's source

    func testTheBatteryCardNamesTheCapacityRowByItsSource() {
        let view = OverviewView(); view.frame = NSRect(x: 0, y: 0, width: 856, height: 640)
        for (source, name, explained) in [(CapacitySource?.some(.macOS), "Maximum Capacity", false), (.estimate, "Raw capacity estimate", true),
                                          (nil, "Maximum Capacity", false)] {
            let reading: OverviewTextReading = source == nil ? .unavailable(.missingSource) : .value("98%", displayTime: t0, isStale: false)
            view.apply(disp(status: .live, capacity: reading, capacitySource: source))
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(ovText(view, "overview.battery.health.label"), name, "\(String(describing: source))")
            let explanation = ovFind(view, "overview.battery.capacityExplanation")
            XCTAssertEqual(explanation.map { !$0.isHiddenOrHasHiddenAncestor }, explained, "Only Haris's own figure is explained as an estimate")
        }
    }

    // MARK: Issue42 r2 — literal "Raw capacity estimate" row
    //
    // The first battery row shows valid decimal capacity text under the literal
    // name "Raw capacity estimate". Numeric batteryHealth is never a fallback and is made to differ on purpose. The
    // "overview.battery.health" identifiers are kept for compatibility. All text values are invented.
    // Long-text layout fixtures are valid decimal percentages; malformed text must be unavailable.

    private static let wideCapacity = "91." + String(repeating: "0", count: 252) + "%"
    private static let mixedCapacity = "91." + String((0..<252).map { Character(String($0 % 10)) }) + "%"
    private static let truncating: [NSLineBreakMode] = [.byTruncatingTail, .byTruncatingMiddle, .byTruncatingHead]

    private func axHelp(_ node: Any) -> String? {
        (node as? NSView)?.accessibilityHelp() ?? (node as? NSAccessibilityElement)?.accessibilityHelp()
    }

    private func batteryAX(_ display: OverviewDisplay, zone: TimeZone = gmt, w: CGFloat = 856, h: CGFloat = 640)
        -> (label: String?, rows: [(label: String, value: String?, help: String?)]) {
        let view = OverviewView(display: display, timeZone: zone)
        view.frame = NSRect(x: 0, y: 0, width: w, height: h)
        view.layoutSubtreeIfNeeded()
        let card = ovFind(view, "overview.card.battery")
        let rows = axChildren(card as Any).compactMap { $0 as? NSAccessibilityElement }.map {
            (label: $0.accessibilityLabel() ?? "", value: $0.accessibilityValue() as? String, help: $0.accessibilityHelp())
        }
        return (card?.accessibilityLabel(), rows)
    }

    func testTextReadingAPIStoresSuppliedValueAndDefaultsToMissingSource() {
        XCTAssertEqual(OverviewDisplay.unavailable.batteryMaximumCapacity, .unavailable(.missingSource))
        XCTAssertEqual(disp().batteryMaximumCapacity, naText)
        XCTAssertEqual(disp(capacity: tx("9x%")).batteryMaximumCapacity, tx("9x%"))
        XCTAssertEqual(disp(health: v(55), capacity: tx("91%")).batteryHealth, v(55))
        XCTAssertNotEqual(tx("9x%"), tx("9y%"))
        XCTAssertNotEqual(tx("9x%", t0), tx("9x%", t1))
        XCTAssertNotEqual(tx("9x%"), ts("9x%"))
        XCTAssertNotEqual(OverviewTextReading.measuring, .unavailable(.failed))
        XCTAssertNotEqual(OverviewTextReading.unavailable(.failed), .unavailable(.noBattery))
        XCTAssertNotEqual(disp(capacity: tx("a")), disp(capacity: tx("b")))
    }

    func testMaximumCapacityRowShowsLiteralTextAndNeverNumericHealth() {
        let cases: [(String, OverviewDisplay, String)] = [
            ("invalid text beside different numeric health", disp(health: v(55), capacity: tx("9x%")), "—"),
            ("plain percent text beside health 100", disp(health: v(100), capacity: tx("91%")), "91%"),
            ("stale text", disp(health: v(100), capacity: ts("87%")), "87%"),
            ("non-numeric text is unavailable", disp(health: v(100), capacity: tx("Normal")), "—"),
            ("valid raw estimate above 100 is not clamped", disp(health: v(150), capacity: tx("120%")), "120%"),
            ("zero is outside the capacity domain", disp(health: v(100), capacity: tx("0%")), "—"),
            ("missing text, numeric health present", disp(health: v(100), capacity: .unavailable(.missingSource)), "—"),
            ("failed, numeric health present", disp(health: v(100), capacity: .unavailable(.failed)), "—"),
            ("no battery, numeric health present", disp(health: v(100), capacity: .unavailable(.noBattery)), "—"),
            ("unsupported, numeric health present", disp(health: v(100), capacity: .unavailable(.unsupported)), "—"),
            ("measuring, numeric health present", disp(health: v(100), capacity: .measuring), "—"),
        ]
        for (name, display, want) in cases {
            let view = laidOut(display, 856, 640)
            // B9 US4: the helper's figures are Haris's estimate; without a figure the row has the neutral name.
            let figure: Bool = { if case .value = display.batteryMaximumCapacity { return true }; return false }()
            XCTAssertEqual(ovText(view, "overview.battery.health.label"), figure ? "Raw capacity estimate" : "Maximum Capacity", name)
            XCTAssertEqual(ovText(view, "overview.battery.health"), want, name)
            if want == "—" {
                // No numeric fallback anywhere in the card (health 100 would otherwise surface as "100%").
                XCTAssertEqual(digits(ovFind(view, "overview.card.battery")), [], name)
            }
            // The other rows and their names are not affected.
            XCTAssertEqual(ovText(view, "overview.battery.cycles.label"), "Cycles", name)
            XCTAssertEqual(ovText(view, "overview.battery.temperature.label"), "Temperature", name)
        }
    }

    func testMaximumCapacityToneFollowsCapacityStateNotNumericHealth() {
        let cases: [(String, OverviewDisplay, NSColor)] = [
            ("current text, stale health", disp(health: s(100), capacity: tx("91%")), .labelColor),
            ("stale text, current health", disp(health: v(100), capacity: ts("91%")), .secondaryLabelColor),
            ("measuring, current health", disp(health: v(100), capacity: .measuring), .tertiaryLabelColor),
            ("missing, current health", disp(health: v(100), capacity: .unavailable(.missingSource)), .tertiaryLabelColor),
            ("failed, current health", disp(health: v(100), capacity: .unavailable(.failed)), .tertiaryLabelColor),
            ("no battery, current health", disp(health: v(100), capacity: .unavailable(.noBattery)), .tertiaryLabelColor),
        ]
        for (name, display, want) in cases {
            let view = laidOut(display, 856, 640)
            XCTAssertEqual((ovFind(view, "overview.battery.health") as? NSTextField)?.textColor, want, name)
            XCTAssertEqual((ovFind(view, "overview.battery.health.label") as? NSTextField)?.textColor, .secondaryLabelColor, name)
        }
        // Color only: stale and current capacity occupy the same frames.
        func frames(_ d: OverviewDisplay) -> [CGRect?] {
            let view = laidOut(d, 856, 640)
            return ["overview.battery.health.label", "overview.battery.health"].map { ovFrame(view, $0) }
        }
        XCTAssertEqual(frames(disp(capacity: ts("91%"))), frames(disp(capacity: tx("91%"))))
    }

    func testMaximumCapacityAccessibilityNamesValueAndOriginalAsOfTimeInInjectedZone() {
        let base = { (capacity: OverviewTextReading) in
            disp(charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: capacity)
        }
        let live = batteryAX(base(tx("91%", t0)))
        XCTAssertEqual(live.label, "Battery 80 percent")
        XCTAssertEqual(live.rows.map(\.label), ["Charge", "Raw capacity estimate", "Cycles", "Temperature"])
        XCTAssertFalse(live.rows.map(\.label).contains("Health"))
        let liveRow = live.rows.first { $0.label == "Raw capacity estimate" }
        XCTAssertEqual(liveRow?.value, "91%")
        XCTAssertEqual(norm(liveRow?.help), "Current, updated 9:41 AM")
        // Original display time in the injected zone (+3h).
        let zoned = batteryAX(base(tx("91%", t0)), zone: plus3).rows.first { $0.label == "Raw capacity estimate" }
        XCTAssertEqual(norm(zoned?.help), "Current, updated 12:41 PM")

        let stale = batteryAX(base(ts("87%", t1))).rows.first { $0.label == "Raw capacity estimate" }
        XCTAssertEqual(stale?.value, "87%")
        XCTAssertEqual(norm(stale?.help), "Stale, as of 3:05 PM")
        let staleZoned = batteryAX(base(ts("87%", t1)), zone: plus3).rows.first { $0.label == "Raw capacity estimate" }
        XCTAssertEqual(norm(staleZoned?.help), "Stale, as of 6:05 PM")

        let states: [(String, OverviewTextReading, String)] = [
            ("measuring", .measuring, "measuring"),
            ("missing", .unavailable(.missingSource), "unavailable"),
            ("failed", .unavailable(.failed), "unavailable"),
            ("no battery", .unavailable(.noBattery), "unavailable"),
        ]
        for (name, reading, want) in states {
            // B9 US4: no figure, so the row has the neutral name.
            let row = batteryAX(base(reading)).rows.first { $0.label == "Maximum Capacity" }
            XCTAssertEqual(row?.value, want, name)
            XCTAssertNil(row?.help, name)
            // Numeric health 100 must not be spoken in its place.
            XCTAssertFalse((row?.value ?? "").contains("100"), name)
        }
        // The other three children keep their names, values and ordering.
        let others = live.rows.filter { $0.label != "Raw capacity estimate" }
        XCTAssertEqual(others.map(\.label), ["Charge", "Cycles", "Temperature"])
        XCTAssertEqual(others.map(\.value), ["80 percent", "4", "25 degrees Celsius"])
    }

    func testMaximumCapacityLabelFitsBesideValueAtReferenceAndMinimumSizes() {
        let font = NSFont.systemFont(ofSize: 13)
        let labelWidth = ovMeasure("Raw capacity estimate", font)
        for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
            for capacity in [tx("91%"), tx("100%"), ts("91%")] {
                let tag = "\(Int(w)) \(capacity)"
                let view = laidOut(disp(charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: capacity), w, h)
                XCTAssertEqual(ovText(view, "overview.battery.health.label"), "Raw capacity estimate", tag)
                guard let label = ovFrame(view, "overview.battery.health.label"), let value = ovFrame(view, "overview.battery.health"),
                      let card = ovFrame(view, "overview.card.battery") else { XCTFail("\(tag): frames missing"); continue }
                XCTAssertEqual(label.minX, card.minX + 17, accuracy: 1, tag)
                XCTAssertGreaterThanOrEqual(label.width + 0.5, labelWidth, "\(tag) label frame must fit the longer name")
                XCTAssertGreaterThanOrEqual(value.minX, label.maxX + 8, "\(tag) label/value gap")
                XCTAssertEqual(value.maxX, card.maxX - 17, accuracy: 1, tag)
                XCTAssertEqual(label.midY, value.midY, accuracy: 2, tag)
                XCTAssertEqual(clipped(view), [], tag)
                XCTAssertEqual(overlaps(view, Self.internalIDs), [], tag)
            }
        }
    }

    /// B9 US4: macOS's figure (the usual case) hides the estimate explanation; the rows still fit at both sizes.
    func testMacOSCapacityRowsFitWithTheExplanationHidden() {
        for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
            let tag = "\(Int(w))"
            let view = laidOut(disp(charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: tx("98%"),
                                    capacitySource: .macOS), w, h)
            XCTAssertEqual(ovText(view, "overview.battery.health.label"), "Maximum Capacity", tag)
            XCTAssertEqual(ovFind(view, "overview.battery.capacityExplanation")?.isHiddenOrHasHiddenAncestor, true, tag)
            guard let card = ovFrame(view, "overview.card.battery"), let label = ovFrame(view, "overview.battery.health.label"),
                  let cycles = ovFrame(view, "overview.battery.cycles.label"),
                  let temperature = ovFrame(view, "overview.battery.temperature.label") else { XCTFail("\(tag): frames missing"); continue }
            XCTAssertEqual(abs(cycles.midY - label.midY), abs(temperature.midY - cycles.midY), accuracy: 1,
                           "\(tag): no room is kept for the hidden explanation")
            XCTAssertTrue(card.contains(temperature), tag)
            XCTAssertEqual(clipped(view), [], tag)
            XCTAssertEqual(overlaps(view, Self.internalIDs), [], tag)
        }
    }

    func testMaximumCapacityLongSanitizedTextTruncatesWithoutLabelCollisionAndAXCarriesFullText() {
        XCTAssertEqual(Self.wideCapacity.unicodeScalars.count, 256)
        XCTAssertEqual(Self.mixedCapacity.unicodeScalars.count, 256)
        let short = tx("91%")
        for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
            let shortView = laidOut(disp(charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: short), w, h)
            for text in [Self.wideCapacity, Self.mixedCapacity] {
                let tag = "\(Int(w)) \(text.prefix(3))…"
                let display = disp(charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: tx(text))
                let view = laidOut(display, w, h)
                let field = ovFind(view, "overview.battery.health") as? NSTextField
                XCTAssertEqual(field?.stringValue, text, "\(tag) full sanitized text is kept; width is bounded by truncation")
                XCTAssertTrue(Self.truncating.contains(field?.lineBreakMode ?? .byClipping),
                              "\(tag) lineBreakMode \(String(describing: field?.lineBreakMode))")
                guard let label = ovFrame(view, "overview.battery.health.label"), let value = ovFrame(view, "overview.battery.health"),
                      let card = ovFrame(view, "overview.card.battery") else { XCTFail("\(tag): frames missing"); continue }
                XCTAssertGreaterThanOrEqual(value.minX, label.maxX + 8, "\(tag) value must not collide with the label")
                XCTAssertEqual(value.maxX, card.maxX - 17, accuracy: 1, tag)
                XCTAssertGreaterThanOrEqual(value.width, 80, "\(tag) value stays legible")
                XCTAssertTrue(card.insetBy(dx: -0.5, dy: -0.5).contains(value), "\(tag) value \(value) outside card \(card)")
                XCTAssertLessThan(value.width, ovMeasure(text, field?.font), "\(tag) width is bounded below the full text width")
                XCTAssertEqual(value.midY, label.midY, accuracy: 2, "\(tag) value stays on its label's row")
                // Surrounding geometry is exactly the short-text geometry.
                for id in Self.internalIDs where id != "overview.battery.health" {
                    XCTAssertEqual(ovFrame(view, id), ovFrame(shortView, id), "\(tag) \(id)")
                }
                XCTAssertEqual(overlaps(view, Self.internalIDs), [], tag)
                // Only the deliberately truncated value may be narrower than its text.
                XCTAssertEqual(clipped(view).filter { !$0.hasPrefix("overview.battery.health ") }, [], tag)
                let ax = batteryAX(display, w: w, h: h).rows.first { $0.label == "Raw capacity estimate" }
                XCTAssertEqual(ax?.value, text, "\(tag) accessibility carries the full text")
            }
        }
    }

    func testMaximumCapacityApplyRecoversFromLongTextMeasuringAndUnavailable() {
        let wide = disp(status: .live, charge: v(80), health: v(100), cycles: v(4), batteryTemp: v(25), capacity: tx(Self.wideCapacity))
        let view = laidOut(referenceDisplay, 856, 640)
        let before = Self.internalIDs.map { ovFrame(view, $0) }
        XCTAssertEqual(ovText(view, "overview.battery.health"), "91%")
        view.apply(wide)
        XCTAssertEqual(ovText(view, "overview.battery.health"), Self.wideCapacity)
        view.apply(referenceDisplay)
        XCTAssertEqual(ovText(view, "overview.battery.health"), "91%")
        XCTAssertEqual(Self.internalIDs.map { ovFrame(view, $0) }, before)
        XCTAssertEqual(ovText(view, "overview.battery.health.label"), "Raw capacity estimate")
        view.apply(.unavailable)
        XCTAssertEqual(ovText(view, "overview.battery.health"), "—")
        XCTAssertEqual(ovText(view, "overview.battery.health.label"), "Maximum Capacity", "B9 US4: no figure, the neutral name")
        view.apply(disp(health: v(100), capacity: .measuring))
        XCTAssertEqual(ovText(view, "overview.battery.health"), "—")
        view.apply(referenceDisplay)
        XCTAssertEqual(ovText(view, "overview.battery.health"), "91%")
        XCTAssertEqual(Self.internalIDs.map { ovFrame(view, $0) }, before)
    }

    // Pixels of a top-left-point region on a 0.5pt grid.
    private func regionPixels(_ rep: NSBitmapImageRep?, x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat) -> [OVRGB?] {
        var out: [OVRGB?] = []
        var y = y0
        while y < y1 {
            var x = x0
            while x < x1 { out.append(ovPixel(rep, x, y)); x += 0.5 }
            y += 0.5
        }
        return out
    }

    /// Leftmost/rightmost x and strongest contrast of pixels differing from the card fill inside the region.
    private func ink(_ rep: NSBitmapImageRep?, card: (Int, Int, Int), x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat)
        -> (minX: CGFloat, maxX: CGFloat, contrast: Int)? {
        var minX: CGFloat?, maxX: CGFloat?, contrast = 0
        var y = y0
        while y < y1 {
            var x = x0
            while x < x1 {
                if let p = ovPixel(rep, x, y) {
                    let d = max(abs(p.r - card.0), abs(p.g - card.1), abs(p.b - card.2))
                    if d > 60 { minX = min(minX ?? x, x); maxX = max(maxX ?? x, x); contrast = max(contrast, d) }
                }
                x += 0.5
            }
            y += 0.5
        }
        guard let minX, let maxX else { return nil }
        return (minX, maxX, contrast)
    }

    func testRenderedMaximumCapacityRowPaintsCapacityTextNotHealthInBothAppearances() {
        let labelWidth = ovMeasure("Raw capacity estimate", NSFont.systemFont(ofSize: 13))
        for size in [CGSize(width: 1040, height: 640), CGSize(width: 940, height: 620)] {
            let geo = Geo(w: size.width - 184, h: size.height)
            func display(health: OverviewReading, capacity: OverviewTextReading) -> OverviewDisplay {
                disp(status: .live, charge: v(80), health: health, cycles: v(4), batteryTemp: v(25), capacity: capacity)
            }
            for look in looks {
                let tag = "\(Int(size.width))-\(look.name)"
                let a = render(display(health: v(100), capacity: tx("91%")), size, look)
                let b = render(display(health: .unavailable(.failed), capacity: tx("91%")), size, look)
                let c = render(display(health: v(100), capacity: tx("77%")), size, look)
                XCTAssertNotNil(a.rep, tag); XCTAssertNotNil(b.rep, tag); XCTAssertNotNil(c.rep, tag)
                let x0: CGFloat = 184 + 24 + 17, x1 = 184 + 24 + geo.battW - 17
                guard let rowA = ovFrame(a.root, "overview.battery.health"),
                      let labelA = ovFrame(a.root, "overview.battery.health.label"),
                      let rowB = ovFrame(b.root, "overview.battery.health"),
                      let rowC = ovFrame(c.root, "overview.battery.health") else { XCTFail("\(tag) capacity rows missing"); continue }
                let rowY0 = min(rowA.minY, labelA.minY), rowY1 = max(rowA.maxY, labelA.maxY)
                let pa = regionPixels(a.rep, x0: x0, x1: x1, y0: rowY0, y1: rowY1)
                let pb = regionPixels(b.rep, x0: x0, x1: x1, y0: rowY0 + rowB.minY - rowA.minY, y1: rowY1 + rowB.minY - rowA.minY)
                let pc = regionPixels(c.rep, x0: x0, x1: x1, y0: rowY0 + rowC.minY - rowA.minY, y1: rowY1 + rowC.minY - rowA.minY)
                XCTAssertFalse(pa.isEmpty, tag)
                XCTAssertTrue(pa == pb, "\(tag) first battery row must not depend on numeric health")
                XCTAssertFalse(pa == pc, "\(tag) first battery row must paint the capacity text")
                // Label ink spans the longer name; value ink sits clear of it at the right edge; primary contrast.
                let labelInk = ink(a.rep, card: look.card, x0: x0, x1: x0 + 150, y0: rowY0, y1: rowY1)
                let valueInk = ink(a.rep, card: look.card, x0: x1 - 60, x1: x1 + 2, y0: rowY0, y1: rowY1)
                XCTAssertNotNil(labelInk, "\(tag) label painted")
                XCTAssertNotNil(valueInk, "\(tag) value painted")
                if let labelInk {
                    XCTAssertGreaterThanOrEqual(labelInk.maxX - x0, labelWidth * 0.85, "\(tag) label ink spans \"Raw capacity estimate\"")
                    if let valueInk { XCTAssertGreaterThan(valueInk.minX, labelInk.maxX + 8, "\(tag) value clear of label") }
                }
                if let valueInk {
                    XCTAssertLessThanOrEqual(valueInk.maxX, x1 + 1, tag)
                    XCTAssertGreaterThanOrEqual(valueInk.contrast, 120, "\(tag) current text uses primary contrast")
                }
            }
        }
    }

    // MARK: Issue42 retained refresh — header refresh indicator
    //
    // Proof limits: NSProgressIndicator exposes no public "is animating" query, so animation is proven through the
    // observable contract only — a spinning, indeterminate, hide-when-stopped control that is shown exclusively while
    // `.refreshing` and hidden for every other state and after removal. Until the control exists the lookup-based
    // assertions fail at the primary creation assertion (missing control); that failure is NOT animation proof.

    private static let refreshID = "overview.header.refresh"
    private static let refreshStates: [(ReturnRefreshState, String)] = [
        (.idle, "idle"), (.refreshing, "refreshing"), (.complete, "complete"), (.deferred, "deferred"), (.failed, "failed")]
    private static let refreshStatuses = ["Refreshing readings", "Refresh failed", "Update scheduled"]

    private func spinner(_ view: NSView, _ tag: String, file: StaticString = #filePath, line: UInt = #line) -> NSProgressIndicator? {
        let found = ovFind(view, Self.refreshID) as? NSProgressIndicator
        XCTAssertNotNil(found, "\(tag): header NSProgressIndicator \(Self.refreshID) must exist", file: file, line: line)
        return found
    }

    /// Every accessibility/text string carried by the refresh control or any view whose identifier extends it.
    private func refreshStrings(_ view: NSView) -> [String] {
        ovAll(view).filter { $0.accessibilityIdentifier().hasPrefix(Self.refreshID) }.flatMap { node -> [String] in
            [node.accessibilityLabel(), node.accessibilityHelp(), node.accessibilityValue() as? String,
             (node as? NSTextField)?.stringValue].compactMap { $0 }.filter { !$0.isEmpty }
        }
    }

    /// Snapshot of everything except the refresh control itself.
    private func nonRefreshSnapshot(_ view: NSView) -> [String] {
        view.layoutSubtreeIfNeeded()
        return ovAll(view).filter { !$0.accessibilityIdentifier().isEmpty && !$0.accessibilityIdentifier().hasPrefix(Self.refreshID) }.map {
            "\($0.accessibilityIdentifier())|\(ovTopFrame($0, in: view))|\(($0 as? NSTextField)?.stringValue ?? "")|\($0.isHidden)"
        }
    }

    func testDisplayDefaultsReturnRefreshToIdleAndStoresSuppliedState() {
        XCTAssertEqual(OverviewDisplay.unavailable.returnRefresh, .idle)
        XCTAssertEqual(disp().returnRefresh, .idle)
        for (state, name) in Self.refreshStates { XCTAssertEqual(disp(returnRefresh: state).returnRefresh, state, name) }
        XCTAssertNotEqual(disp(returnRefresh: .refreshing), disp(returnRefresh: .idle))
    }

    func testHeaderRefreshIndicatorIsTinySpinningHideWhenStoppedControl() {
        for (state, name) in Self.refreshStates {
            let view = laidOut(referenceDisplay.with(returnRefresh: state), 856, 640)
            guard let control = spinner(view, name) else { continue }
            XCTAssertEqual(control.style, .spinning, name)
            XCTAssertTrue(control.isIndeterminate, name)
            XCTAssertFalse(control.isDisplayedWhenStopped, "\(name): a stopped indicator must not draw")
            let frame = ovTopFrame(control, in: view)
            XCTAssertGreaterThan(frame.width, 0, name); XCTAssertLessThanOrEqual(frame.width, 24, "\(name) tiny")
            XCTAssertGreaterThan(frame.height, 0, name); XCTAssertLessThanOrEqual(frame.height, 24, "\(name) tiny")
        }
    }

    func testRefreshIndicatorIsShownAndAnimatingOnlyWhileRefreshing() {
        for (state, name) in Self.refreshStates {
            let view = laidOut(referenceDisplay.with(returnRefresh: state), 856, 640)
            guard let control = spinner(view, name) else { continue }
            XCTAssertEqual(ovShown(control), state == .refreshing, "\(name): visible only while refreshing")
        }
    }

    func testRefreshIndicatorStopsOnEveryTerminalStateAndRestartsOnlyOnNewRefresh() {
        for (terminal, name) in Self.refreshStates where terminal != .refreshing {
            let view = laidOut(referenceDisplay.with(returnRefresh: .refreshing), 856, 640)
            guard let control = spinner(view, name) else { continue }
            XCTAssertTrue(ovShown(control), "\(name): refreshing precondition")
            view.apply(referenceDisplay.with(returnRefresh: terminal)); view.layoutSubtreeIfNeeded()
            XCTAssertFalse(ovShown(control), "\(name): stopped and hidden on terminal state")
            XCTAssertTrue((ovFind(view, Self.refreshID) as? NSProgressIndicator) === control, "\(name): same control reused")
            view.apply(referenceDisplay.with(returnRefresh: .refreshing)); view.layoutSubtreeIfNeeded()
            XCTAssertTrue(ovShown(control), "\(name): a new refreshing state shows it again")
        }
    }

    func testRefreshIndicatorStopsAndHidesWhenViewIsRemoved() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        let view = OverviewView(display: referenceDisplay.with(returnRefresh: .refreshing))
        view.frame = container.bounds
        container.addSubview(view)
        container.layoutSubtreeIfNeeded()
        guard let control = spinner(view, "removal") else { return }
        XCTAssertTrue(ovShown(control), "refreshing precondition while attached")
        view.removeFromSuperview()
        XCTAssertTrue(control.isHidden, "removal must stop and hide the indicator")
        container.addSubview(view)
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(ovShown(control), "re-adding without a fresh refreshing state must not resurrect the spinner")
        view.apply(referenceDisplay.with(returnRefresh: .refreshing)); view.layoutSubtreeIfNeeded()
        XCTAssertTrue(ovShown(control), "an explicit refreshing state animates again")
    }

    func testRefreshStateNeverChangesValuesGeometryOrReferenceLayout() {
        for size in [CGSize(width: 856, height: 640), CGSize(width: 756, height: 620)] {
            let transitioned = laidOut(referenceDisplay, size.width, size.height)
            let baseline = nonRefreshSnapshot(transitioned)
            XCTAssertFalse(baseline.isEmpty)
            for (state, name) in Self.refreshStates {
                let tag = "\(Int(size.width))x\(Int(size.height)) \(name)"
                let view = laidOut(referenceDisplay.with(returnRefresh: state), size.width, size.height)
                XCTAssertNotNil(ovFind(view, Self.refreshID), "\(tag): header NSProgressIndicator must exist")
                XCTAssertEqual(nonRefreshSnapshot(view), baseline, "\(tag): values, text, geometry and visibility unchanged")
                XCTAssertEqual(ovText(view, "overview.header.status"), "Live", tag)
                XCTAssertEqual(ovFind(view, "overview.header.status")?.accessibilityLabel(), "Status: Live", tag)
                // Transitions on one instance leave the same layout as a fresh render.
                transitioned.apply(referenceDisplay.with(returnRefresh: state))
                XCTAssertEqual(nonRefreshSnapshot(transitioned), baseline, "\(tag): apply transition")
            }
        }
        ovExpect(ovFrame(laidOut(referenceDisplay.with(returnRefresh: .refreshing), 856, 640), "overview.header.status"),
                 "status while refreshing", maxX: 835, midY: 55, tol: 2)
    }

    func testRefreshStatusStringsAreExactGenericAndNeverClaimLastReadings() {
        let expected: [ReturnRefreshState: String] = [.refreshing: "Refreshing readings", .failed: "Refresh failed", .deferred: "Update scheduled"]
        for (state, name) in Self.refreshStates {
            let view = laidOut(referenceDisplay.with(returnRefresh: state), 856, 640)
            guard spinner(view, name) != nil else { continue }
            let strings = refreshStrings(view)
            if let want = expected[state] {
                XCTAssertTrue(strings.contains(want), "\(name): exposes exactly \"\(want)\" (found \(strings))")
                XCTAssertEqual(Set(strings).intersection(Self.refreshStatuses), [want], "\(name): no other generic status")
            } else {
                XCTAssertTrue(Set(strings).isDisjoint(with: Self.refreshStatuses), "\(name): shows no refresh status (found \(strings))")
            }
            let everything = ovAll(view).flatMap { [$0.accessibilityLabel(), $0.accessibilityHelp(), ($0 as? NSTextField)?.stringValue].compactMap { $0 } }
            XCTAssertFalse(everything.contains { $0.localizedCaseInsensitiveContains("last reading") }, "\(name): no last-readings claim")
        }
    }

    func testCardMeasuringIsIndependentOfHeaderRefreshState() {
        let measuringCards = disp(status: .measuring, cpu: .measuring, memory: .measuring, temperature: .measuring,
                                  download: .measuring, upload: .measuring)
        for (state, name) in Self.refreshStates {
            let view = laidOut(measuringCards.with(returnRefresh: state), 856, 640)
            XCTAssertEqual(ovText(view, "overview.caption.cpu"), "Measuring…", "\(name): card Measuring is its own state")
            XCTAssertEqual(ovText(view, "overview.caption.network"), "Measuring…", name)
            XCTAssertEqual(ovText(view, "overview.header.status"), "Measuring", "\(name): live status label unchanged")
            guard let control = spinner(view, name) else { continue }
            XCTAssertEqual(ovShown(control), state == .refreshing, "\(name): spinner follows only the refresh state")
        }
        // Real numbers while refreshing: no card gains a Measuring caption from the header state.
        let view = laidOut(referenceDisplay.with(returnRefresh: .refreshing), 856, 640)
        for card in upperCards { XCTAssertNil(ovText(view, "overview.caption.\(card)"), card) }
        XCTAssertEqual(ovText(view, "overview.value.cpu"), "4%")
        if let control = spinner(view, "refreshing with values") { XCTAssertTrue(ovShown(control)) }
    }

    func testRefreshIndicatorStaysInsideHeaderAndClearOfTitleStatusAndCardsInBothAppearances() {
        for size in [CGSize(width: 856, height: 640), CGSize(width: 756, height: 620)] {
            for look in [NSAppearance.Name.aqua, .darkAqua] {
                let tag = "\(Int(size.width))x\(Int(size.height)) \(look.rawValue)"
                let view = OverviewView(display: referenceDisplay.with(returnRefresh: .refreshing))
                view.appearance = NSAppearance(named: look)
                view.frame = NSRect(origin: .zero, size: size)
                view.layoutSubtreeIfNeeded()
                guard let control = spinner(view, tag) else { continue }
                XCTAssertTrue(ovShown(control), "\(tag): visible while refreshing")
                let frame = ovTopFrame(control, in: view)
                let header = CGRect(x: 0, y: 0, width: size.width, height: 109)
                XCTAssertTrue(header.contains(frame), "\(tag): inside header band, was \(frame)")
                let others = ["overview.header.title", "overview.header.subtitle", "overview.header.status", "overview.header.statusdot"]
                    + upperCards.map { "overview.card.\($0)" } + ["overview.card.battery", "overview.card.disk"]
                for id in others {
                    guard let other = ovFrame(view, id) else { XCTFail("\(tag): \(id) missing"); continue }
                    let hit = frame.intersection(other)
                    XCTAssertTrue(hit.isNull || hit.width * hit.height < 0.5, "\(tag): spinner intersects \(id)")
                }
            }
        }
    }
}

private extension OverviewDisplay {
    /// Same synthetic readings with only the return-refresh state replaced.
    func with(returnRefresh: ReturnRefreshState) -> OverviewDisplay {
        OverviewDisplay(liveStatus: liveStatus, cpu: cpu, gpu: gpu, memory: memory, temperature: temperature, fanRPM: fanRPM,
                        download: download, upload: upload, batteryCharge: batteryCharge, batteryHealth: batteryHealth,
                        batteryCycles: batteryCycles, batteryTemperature: batteryTemperature, disk: disk,
                        batteryMaximumCapacity: batteryMaximumCapacity, batteryCapacitySource: batteryCapacitySource,
                        returnRefresh: returnRefresh)
    }
}

// MARK: - Issue45 temperature-unit view tests

private func ovFormat(_ unit: TemperatureUnit, _ zone: TimeZone = gmt) -> OverviewFormat {
    OverviewFormat(timeZone: zone, temperatureUnit: unit)
}

private func unitView(_ display: OverviewDisplay, _ unit: TemperatureUnit, zone: TimeZone = gmt, w: CGFloat = 856, h: CGFloat = 640,
                      look: NSAppearance.Name = .aqua) -> OverviewView {
    let view = OverviewView(display: display, format: ovFormat(unit, zone))
    view.appearance = NSAppearance(named: look)
    view.frame = NSRect(x: 0, y: 0, width: w, height: h)
    view.layoutSubtreeIfNeeded()
    return view
}

private let tempIDs = ["overview.cpu.temperature", "overview.battery.temperature"]

/// Visible text of every field except the two temperature readings, keyed by identifier.
private func nonTemperatureText(_ root: NSView) -> [String: String] {
    var out: [String: String] = [:]
    for field in ovAll(root).compactMap({ $0 as? NSTextField }) where ovShown(field) {
        let id = field.accessibilityIdentifier()
        if !id.isEmpty && !tempIDs.contains(id) { out[id] = field.stringValue }
    }
    return out
}

private func unitAXRows(_ root: NSView, _ card: String) -> (label: String?, rows: [(label: String, value: String?, help: String?)]) {
    let view = ovFind(root, "overview.card.\(card)")
    let rows = (view?.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.map {
        (label: $0.accessibilityLabel() ?? "", value: $0.accessibilityValue() as? String, help: $0.accessibilityHelp())
    }
    return (view?.accessibilityLabel(), rows)
}

extension OverviewViewTests {
    // MARK: Formatter (acceptance 5/6)

    func testCelsiusFormatterControlIsUnchangedWhenUnitIsExplicitOrDefaulted() {
        // Green control: the defaulted and explicit Celsius formatters keep the existing outputs.
        let rows: [(Double, String, String)] = [
            (34, "34 °C", "34 degrees Celsius"), (-50, "-50 °C", "-50 degrees Celsius"), (200, "200 °C", "200 degrees Celsius"),
            (65.25, "65 °C", "65 degrees Celsius"), (-0.0, "0 °C", "0 degrees Celsius"),
        ]
        for f in [OverviewFormat(timeZone: gmt), ovFormat(.celsius)] {
            XCTAssertEqual(rows.map { f.text(v($0.0), unit: .celsius) }, rows.map { $0.1 })
            XCTAssertEqual(rows.map { f.spoken(v($0.0), unit: .celsius) }, rows.map { $0.2 })
        }
    }

    func testFahrenheitFormatterConvertsWithWholeNumberRoundingTiesNegativesAndSignedZero() {
        let f = ovFormat(.fahrenheit)
        // (raw Celsius, text, spoken). Ties round away from zero after conversion; zero never shows a sign.
        let rows: [(Double, String, String)] = [
            (34, "93 °F", "93 degrees Fahrenheit"), (25, "77 °F", "77 degrees Fahrenheit"),
            (0, "32 °F", "32 degrees Fahrenheit"), (-0.0, "32 °F", "32 degrees Fahrenheit"),
            (-40, "-40 °F", "-40 degrees Fahrenheit"), (-50, "-58 °F", "-58 degrees Fahrenheit"),
            (200, "392 °F", "392 degrees Fahrenheit"), (100, "212 °F", "212 degrees Fahrenheit"),
            (65.25, "149 °F", "149 degrees Fahrenheit"),
            (2.5, "37 °F", "37 degrees Fahrenheit"),          // 36.5 tie, away from zero
            (-27.5, "-18 °F", "-18 degrees Fahrenheit"),      // -17.5 tie, away from zero
            (-17.8, "0 °F", "0 degrees Fahrenheit"),          // -0.04 rounds to zero without a minus sign
        ]
        XCTAssertEqual(rows.map { f.text(v($0.0), unit: .celsius) }, rows.map { $0.1 })
        XCTAssertEqual(rows.map { f.spoken(v($0.0), unit: .celsius) }, rows.map { $0.2 })
        XCTAssertEqual(rows.map { norm(f.caption(v($0.0), unit: .celsius)) }, [String?](repeating: nil, count: rows.count))
    }

    func testFahrenheitFormatterValidatesRawCelsiusDomainBeforeConversion() {
        // The raw -50...200 domain is checked on the Celsius number, so converted values above 200 (e.g. 212) stay valid.
        let f = ovFormat(.fahrenheit)
        XCTAssertEqual(f.text(v(200), unit: .celsius), "392 °F")
        XCTAssertEqual(f.text(v(-50), unit: .celsius), "-58 °F")
        XCTAssertEqual(f.text(v(100), unit: .celsius), "212 °F")
        // Out-of-range and non-finite inputs show no Fahrenheit value.
        for raw in [-50.01, 200.01, 1e300, -1e300, .nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            XCTAssertEqual(f.text(v(raw), unit: .celsius), "—", "\(raw)")
            XCTAssertEqual(f.spoken(v(raw), unit: .celsius), "invalid value", "\(raw)")
            XCTAssertEqual(norm(f.caption(v(raw), unit: .celsius)), "Unavailable", "\(raw)")
            XCTAssertEqual(norm(f.caption(s(raw), unit: .celsius)), "Unavailable", "\(raw)")
        }
        for raw in [-50.01, 200.01, .nan, .infinity] { XCTAssertEqual(ovFormat(.celsius).text(v(raw), unit: .celsius), "—", "\(raw)") }
    }

    func testFahrenheitFormatterLeavesCaptionsToneHelpAndOtherUnitsUntouched() {
        // The zone assertion pins the injected zone through the Fahrenheit formatter.
        let c = ovFormat(.celsius, plus3), f = ovFormat(.fahrenheit, plus3)
        let readings: [OverviewReading] = [v(34), s(34), s(34, t1), .measuring, .unavailable(.noBattery), .unavailable(.failed), v(250)]
        XCTAssertEqual(readings.map { norm(f.caption($0, unit: .celsius)) }, readings.map { norm(c.caption($0, unit: .celsius)) })
        XCTAssertEqual(readings.map { f.tone($0, unit: .celsius) }, readings.map { c.tone($0, unit: .celsius) })
        XCTAssertEqual(readings.map { norm(f.help($0)) }, readings.map { norm(c.help($0)) })
        XCTAssertEqual(norm(f.caption(s(34), unit: .celsius)), "Stale · 12:41 PM")
        let other: [(OverviewReading, MetricUnit)] = [(v(51), .percent), (v(4), .count), (v(28_000), .bytesPerSecond), (v(193e9), .bytes)]
        XCTAssertEqual(other.map { f.text($0.0, unit: $0.1) }, other.map { c.text($0.0, unit: $0.1) })
        XCTAssertEqual(other.map { f.spoken($0.0, unit: $0.1) }, other.map { c.spoken($0.0, unit: $0.1) })
        XCTAssertEqual(f.rpm(v(1240)), c.rpm(v(1240)))
    }

    // MARK: Actual views (acceptance 8)

    func testInjectedFahrenheitFormatterIsHonoredOnFirstRenderAndNotResetByDefaultedApply() {
        let view = unitView(referenceDisplay, .fahrenheit)
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "93 °F")
        XCTAssertEqual(ovText(view, "overview.battery.temperature"), "77 °F")
        XCTAssertEqual(ovText(view, "overview.cpu.fan"), "1,240 rpm")
        // Controls (green): the legacy and zone convenience initializers keep Celsius.
        let legacy = laidOut(referenceDisplay, 856, 640)
        XCTAssertEqual(ovText(legacy, "overview.cpu.temperature"), "34 °C")
        XCTAssertEqual(ovText(legacy, "overview.battery.temperature"), "25 °C")
        let zoned = OverviewView(display: referenceDisplay, timeZone: plus3)
        XCTAssertEqual(ovText(zoned, "overview.cpu.temperature"), "34 °C")
    }

    func testApplyWithUnitSwitchesTextBothWaysFromTheSameRawDisplay() {
        let display = referenceDisplay
        let view = unitView(display, .celsius)
        XCTAssertEqual([ovText(view, "overview.cpu.temperature"), ovText(view, "overview.battery.temperature")], ["34 °C", "25 °C"])
        view.apply(display, temperatureUnit: .fahrenheit)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual([ovText(view, "overview.cpu.temperature"), ovText(view, "overview.battery.temperature")], ["93 °F", "77 °F"])
        view.apply(display, temperatureUnit: .celsius)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual([ovText(view, "overview.cpu.temperature"), ovText(view, "overview.battery.temperature")], ["34 °C", "25 °C"])
        view.apply(display, temperatureUnit: .fahrenheit)
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "93 °F")
        view.apply(display, temperatureUnit: .fahrenheit)
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "93 °F", "repeated apply is idempotent, not double-converted")
    }

    func testFahrenheitAccessibilityLabelsForSensorAndBatteryTemperature() {
        let view = unitView(referenceDisplay, .fahrenheit)
        let sensor = unitAXRows(view, "cpu"), battery = unitAXRows(view, "battery")
        XCTAssertEqual(sensor.label, "CPU 4 percent")
        XCTAssertEqual(sensor.rows.map(\.label), ["CPU usage", "GPU usage", "Temperature", "Fan speed"])
        XCTAssertEqual(sensor.rows.dropFirst(2).first?.value, "93 degrees Fahrenheit")
        XCTAssertEqual(sensor.rows.last?.value, "1,240 rpm")
        XCTAssertEqual(battery.rows.map(\.label), ["Charge", "Raw capacity estimate", "Cycles", "Temperature"])
        XCTAssertEqual(battery.rows.last?.value, "77 degrees Fahrenheit")
        XCTAssertEqual(battery.rows.dropLast().map(\.value), ["80 percent", "91%", "4"], "non-temperature spoken values unchanged")
        // Control (green): Celsius accessibility is the existing text.
        let c = unitView(referenceDisplay, .celsius)
        XCTAssertEqual(unitAXRows(c, "cpu").rows.dropFirst(2).first?.value, "34 degrees Celsius")
        XCTAssertEqual(unitAXRows(c, "battery").rows.last?.value, "25 degrees Celsius")
    }

    func testFahrenheitStaleMeasuringUnavailableAndInvalidStatesKeepCaptionsToneHelpAndZone() {
        let cases: [(String, OverviewDisplay)] = [
            ("stale", disp(temperature: s(34), batteryTemp: s(25))),
            ("stale t1", disp(temperature: s(34, t1), batteryTemp: s(25, t1))),
            ("measuring", disp(temperature: .measuring, batteryTemp: .measuring)),
            ("no battery", disp(temperature: .unavailable(.noBattery), batteryTemp: .unavailable(.noBattery))),
            ("invalid", disp(temperature: v(250), batteryTemp: v(-60))),
            ("nan", disp(temperature: v(.nan), batteryTemp: v(.infinity))),
        ]
        for zone in [gmt, plus3] {
            for (name, display) in cases {
                let c = unitView(display, .celsius, zone: zone), f = unitView(display, .fahrenheit, zone: zone)
                XCTAssertEqual((ovFind(f, "overview.cpu.temperature") as? NSTextField)?.textColor,
                               (ovFind(c, "overview.cpu.temperature") as? NSTextField)?.textColor, "\(name) tone")
                XCTAssertEqual((ovFind(f, "overview.battery.temperature") as? NSTextField)?.textColor,
                               (ovFind(c, "overview.battery.temperature") as? NSTextField)?.textColor, "\(name) battery tone")
                let fa = unitAXRows(f, "cpu"), ca = unitAXRows(c, "cpu")
                XCTAssertEqual(fa.rows.map { norm($0.help) }, ca.rows.map { norm($0.help) }, "\(name) help")
                let fb = unitAXRows(f, "battery"), cb = unitAXRows(c, "battery")
                XCTAssertEqual(norm(fb.rows.last?.help), norm(cb.rows.last?.help), "\(name) battery help")
            }
        }
        let stale = unitView(disp(temperature: s(34), batteryTemp: s(25)), .fahrenheit, zone: plus3)
        XCTAssertEqual(ovText(stale, "overview.cpu.temperature"), "93 °F")
        XCTAssertEqual((ovFind(stale, "overview.cpu.temperature") as? NSTextField)?.textColor, NSColor.secondaryLabelColor)
        XCTAssertEqual(norm(unitAXRows(stale, "cpu").rows.dropFirst(2).first?.help), "Stale, as of 12:41 PM")
        XCTAssertEqual(unitAXRows(stale, "battery").rows.last?.value, "77 degrees Fahrenheit")
        // Invalid readings gain no numeric or spoken temperature in Fahrenheit.
        let invalid = unitView(disp(temperature: v(250), batteryTemp: v(-60)), .fahrenheit)
        XCTAssertEqual(ovText(invalid, "overview.cpu.temperature"), "—")
        XCTAssertEqual(ovText(invalid, "overview.battery.temperature"), "—")
        XCTAssertEqual(unitAXRows(invalid, "cpu").rows.dropFirst(2).first?.value, "invalid value")
        XCTAssertEqual(unitAXRows(invalid, "battery").rows.last?.value, "invalid value")
        let blob = ([unitAXRows(invalid, "cpu").label ?? "", unitAXRows(invalid, "battery").label ?? ""]
            + (unitAXRows(invalid, "cpu").rows + unitAXRows(invalid, "battery").rows).compactMap(\.value)).joined(separator: " ")
        XCTAssertFalse(blob.contains("Fahrenheit"), blob)
    }

    func testUnitChangeKeepsEveryNonTemperatureValueRefreshStateAndGraphGeometry() {
        for refresh in [ReturnRefreshState.idle, .refreshing, .failed, .deferred] {
            let display = referenceDisplay.with(returnRefresh: refresh)
            let c = unitView(display, .celsius), f = unitView(display, .fahrenheit)
            XCTAssertEqual(nonTemperatureText(f), nonTemperatureText(c), "text \(refresh)")
            let ids = upperCards.map { "overview.graph.\($0)" } + upperCards.map { "overview.card.\($0)" }
                + ["overview.card.battery", "overview.header.refresh.status"]
            XCTAssertEqual(ids.map { ovFrame(f, $0) }, ids.map { ovFrame(c, $0) }, "frames \(refresh)")
            XCTAssertEqual(ovText(f, "overview.header.refresh.status"), ovText(c, "overview.header.refresh.status"), "refresh label \(refresh)")
        }
        // Switching on one live view does not disturb refresh presentation either.
        let refreshing = referenceDisplay.with(returnRefresh: .refreshing)
        let view = unitView(refreshing, .celsius)
        let before = nonTemperatureText(view)
        view.apply(refreshing, temperatureUnit: .fahrenheit)
        XCTAssertEqual(nonTemperatureText(view), before)
        XCTAssertEqual(ovText(view, "overview.header.refresh.status"), "Refreshing readings")
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "93 °F")
    }

    func testWidestFahrenheitReadingsFitReferenceAndMinimumInLightAndDark() {
        let widest: [(String, OverviewDisplay)] = [
            ("392", disp(status: .live, temperature: v(200), fan: v(100_000), batteryTemp: v(200), capacity: tx("100%"))),
            ("-58", disp(status: .live, temperature: v(-50), fan: v(100_000), batteryTemp: v(-50), capacity: tx("100%"))),
            ("stale392", disp(status: .stale, temperature: s(200), fan: v(100_000), batteryTemp: s(200))),
        ]
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
                let geo = Geo(w: CGFloat(w), h: CGFloat(h))
                for (name, display) in widest {
                    let tag = "\(name) \(look.rawValue)@\(Int(w))"
                    let view = unitView(display, .fahrenheit, w: CGFloat(w), h: CGFloat(h), look: look)
                    XCTAssertTrue(["392 °F", "-58 °F"].contains(ovText(view, "overview.cpu.temperature") ?? ""), tag)
                    XCTAssertTrue(["392 °F", "-58 °F"].contains(ovText(view, "overview.battery.temperature") ?? ""), tag)
                    assertCPUSensorRow(view, geo, tag)
                    for id in tempIDs + ["overview.cpu.fan"] {
                        guard let field = ovFind(view, id) as? NSTextField else { XCTFail("\(tag) \(id) missing"); continue }
                        XCTAssertGreaterThanOrEqual(field.bounds.width + 0.5, ovMeasure(field.stringValue, field.font), "\(tag) \(id) clipped")
                    }
                    if let battery = ovFrame(view, "overview.card.battery"), let row = ovFrame(view, "overview.battery.temperature") {
                        XCTAssertLessThanOrEqual(row.maxX, battery.maxX + 0.5, "\(tag) battery row inside card")
                    } else { XCTFail("\(tag) battery frames missing") }
                    XCTAssertEqual(overlaps(view, ["overview.battery.temperature.label", "overview.battery.temperature"]), [], tag)
                }
            }
        }
    }
}

// MARK: - Issue48 network-unit view tests
// Expectations are independent literals (design r1 table plus hand-computed boundaries); nothing here derives text with a converter.

private func netFormat(_ net: NetworkUnit, temp: TemperatureUnit = .celsius, zone: TimeZone = gmt) -> OverviewFormat {
    OverviewFormat(timeZone: zone, temperatureUnit: temp, networkUnit: net)
}

private func netView(_ display: OverviewDisplay, _ net: NetworkUnit, temp: TemperatureUnit = .celsius, zone: TimeZone = gmt,
                     w: CGFloat = 856, h: CGFloat = 640, look: NSAppearance.Name = .aqua) -> OverviewView {
    let view = OverviewView(display: display, format: netFormat(net, temp: temp, zone: zone))
    view.appearance = NSAppearance(named: look)
    view.frame = NSRect(x: 0, y: 0, width: w, height: h)
    view.layoutSubtreeIfNeeded()
    return view
}

private let netIDs = ["overview.download", "overview.upload"]

/// Visible text of every field except the two network rates, keyed by identifier.
private func nonNetworkText(_ root: NSView) -> [String: String] {
    var out: [String: String] = [:]
    for field in ovAll(root).compactMap({ $0 as? NSTextField }) where ovShown(field) {
        let id = field.accessibilityIdentifier()
        if !id.isEmpty && !netIDs.contains(id) { out[id] = field.stringValue }
    }
    return out
}

private func netRates(_ view: NSView) -> [String?] { netIDs.map { ovText(view, $0) } }

extension OverviewViewTests {
    // MARK: Formatter (literal decimal-bit table)

    func testBitsFormatterLiteralThresholdsFractionsRoundingRolloversAndMaximum() {
        // (raw bytes/s, Overview text). Raw is multiplied by eight only for Bits; ties round away from zero, then roll over.
        let bits: [(Double, String)] = [
            (0, "0 b/s"), (0.06, "0 b/s"), (0.0625, "1 b/s"), (1, "8 b/s"), (1.25, "10 b/s"), (12.5, "100 b/s"),
            (124.875, "999 b/s"), (124.9375, "1 Kb/s"), (125, "1 Kb/s"), (1218.75, "9.8 Kb/s"), (1250, "10 Kb/s"),
            (12_500, "100 Kb/s"), (124_937.375, "999 Kb/s"), (124_937.5, "1 Mb/s"), (125_000, "1 Mb/s"),
            (124_937_375, "999 Mb/s"), (124_937_500, "1 Gb/s"), (125_000_000, "1 Gb/s"),
            (124_937_375_000, "999 Gb/s"), (124_937_500_000, "1 Tb/s"),
            (6e17, "4,800,000 Tb/s"), (1e18.nextDown, "8,000,000 Tb/s"), (1e18, "8,000,000 Tb/s"),
        ]
        let f = netFormat(.bits)
        for (raw, want) in bits {
            XCTAssertEqual(f.text(v(raw), unit: .bytesPerSecond), want, "bits raw \(raw)")
            XCTAssertEqual(f.text(s(raw), unit: .bytesPerSecond), want, "bits stale raw \(raw)")
            XCTAssertEqual(OverviewFormat(timeZone: gmt).with(networkUnit: .bits).text(v(raw), unit: .bytesPerSecond), want, "with(bits) raw \(raw)")
        }
    }

    func testBytesFormatterLiteralControlsUnchangedAndExplicitBytesEqualsDefault() {
        let bytes: [(Double, String)] = [
            (0, "0 B/s"), (124.875, "125 B/s"), (125, "125 B/s"), (1250, "1.3 KB/s"), (12_500, "13 KB/s"),
            (125_000, "125 KB/s"), (125_000_000, "125 MB/s"), (1e18, "1,000,000 TB/s"),
        ]
        for f in [OverviewFormat(timeZone: gmt), netFormat(.bytes), OverviewFormat(timeZone: gmt).with(networkUnit: .bytes)] {
            XCTAssertEqual(bytes.map { f.text(v($0.0), unit: .bytesPerSecond) }, bytes.map { $0.1 })
        }
        XCTAssertEqual(OverviewFormat(timeZone: gmt).networkUnit, .bytes, "byte default")
    }

    func testBitsFormatterValidatesRawDomainBeforeConversionAndRejectsInvalidInputs() {
        let invalid: [Double] = [-0.01, -1, .nan, .infinity, -.infinity, 1e18.nextUp, 2e18, .greatestFiniteMagnitude, -.greatestFiniteMagnitude]
        for unit in [NetworkUnit.bits, .bytes] {
            let f = netFormat(unit)
            XCTAssertEqual(invalid.map { f.text(v($0), unit: .bytesPerSecond) }, invalid.map { _ in "—" }, "\(unit) text")
            XCTAssertEqual(invalid.map { f.text(s($0), unit: .bytesPerSecond) }, invalid.map { _ in "—" }, "\(unit) stale text")
            XCTAssertEqual(invalid.map { norm(f.caption(v($0), unit: .bytesPerSecond)) }, invalid.map { _ in "Unavailable" }, "\(unit) caption")
            XCTAssertEqual(invalid.map { f.spoken(v($0), unit: .bytesPerSecond) }, invalid.map { _ in "invalid value" }, "\(unit) spoken")
        }
        // The converted value is never revalidated against 1e18: raw 6e17 (8 x 6e17 = 4.8e18) is valid, 1e18.nextUp is not.
        XCTAssertEqual(netFormat(.bits).text(v(6e17), unit: .bytesPerSecond), "4,800,000 Tb/s")
        XCTAssertEqual(netFormat(.bits).text(v(1e18.nextUp), unit: .bytesPerSecond), "—")
    }

    func testBitsFormatterLeavesCaptionsToneHelpZoneStateWordsAndOtherUnitsUntouched() {
        let readings: [OverviewReading] = [v(125), s(125), s(125, t1), .measuring, .unavailable(.failed), .unavailable(.missingSource),
                                           .unavailable(.unsupported), v(.nan), v(-1), v(1e18.nextUp)]
        for zone in [gmt, plus3] {
            let b = netFormat(.bytes, zone: zone), t = netFormat(.bits, zone: zone)
            XCTAssertEqual(readings.map { norm(t.caption($0, unit: .bytesPerSecond)) }, readings.map { norm(b.caption($0, unit: .bytesPerSecond)) })
            XCTAssertEqual(readings.map { t.tone($0, unit: .bytesPerSecond) }, readings.map { b.tone($0, unit: .bytesPerSecond) })
            XCTAssertEqual(readings.map { norm(t.help($0)) }, readings.map { norm(b.help($0)) })
            XCTAssertEqual(readings.map { norm(t.networkCaption($0, v(2))) }, readings.map { norm(b.networkCaption($0, v(2))) })
            XCTAssertEqual([.measuring, .unavailable(.failed), v(-1)].map { t.spoken($0, unit: .bytesPerSecond) }, ["measuring", "unavailable", "invalid value"])
            XCTAssertEqual([OverviewReading.measuring, .unavailable(.failed)].map { t.text($0, unit: .bytesPerSecond) }, ["—", "—"])
            // Non-rate units keep their established formats under the Bits selection.
            let other: [(OverviewReading, MetricUnit, String)] = [
                (v(51), .percent, "51%"), (v(4), .count, "4"), (v(34), .celsius, "34 °C"), (v(193e9), .bytes, "193 GB"),
                (v(999_960e9), .bytes, "1,000 TB"), (v(1.8e12), .bytes, "1.8 TB"), (v(2e12), .bytes, "2 TB"),
            ]
            XCTAssertEqual(other.map { t.text($0.0, unit: $0.1) }, other.map { $0.2 })
            XCTAssertEqual(other.map { t.text($0.0, unit: $0.1) }, other.map { b.text($0.0, unit: $0.1) })
            XCTAssertEqual(t.bytesText(193_000_000_000), "193 GB")
            XCTAssertEqual(t.bytesText(2_000_000_000_000), "2 TB")
        }
        XCTAssertEqual(norm(netFormat(.bits).caption(s(125), unit: .bytesPerSecond)), "Stale · 9:41 AM")
        XCTAssertEqual(norm(netFormat(.bits, zone: plus3).caption(s(125), unit: .bytesPerSecond)), "Stale · 12:41 PM")
        XCTAssertEqual(norm(netFormat(.bits, zone: plus3).networkCaption(s(125), v(2))), "Stale · 12:41 PM")
        XCTAssertEqual(netFormat(.bits).caption(.measuring, unit: .bytesPerSecond), "Measuring…")
    }

    func testBitsSpokenRatesUseSelectedUnitText() {
        XCTAssertEqual(netFormat(.bits).spoken(v(125), unit: .bytesPerSecond), "1 Kb/s")
        XCTAssertEqual(netFormat(.bits).spoken(v(1e18), unit: .bytesPerSecond), "8,000,000 Tb/s")
        XCTAssertEqual(netFormat(.bytes).spoken(v(125), unit: .bytesPerSecond), "125 B/s")
        XCTAssertEqual(netFormat(.bytes).spoken(v(1e18), unit: .bytesPerSecond), "1,000,000 TB/s")
    }

    // MARK: Formatter copies

    func testBothFormatterCopyAPIsPreserveTimeZoneAndTheOtherUnit() {
        let base = netFormat(.bits, temp: .fahrenheit, zone: plus3)
        let toBytes = base.with(networkUnit: .bytes)
        XCTAssertEqual(toBytes.networkUnit, .bytes)
        XCTAssertEqual(toBytes.temperatureUnit, .fahrenheit, "network copy keeps temperature unit")
        XCTAssertEqual(norm(toBytes.caption(s(125), unit: .bytesPerSecond)), "Stale · 12:41 PM", "network copy keeps zone")
        XCTAssertEqual(toBytes.text(v(34), unit: .celsius), "93 °F")
        XCTAssertEqual(toBytes.text(v(125), unit: .bytesPerSecond), "125 B/s")
        let toCelsius = base.with(temperatureUnit: .celsius)
        XCTAssertEqual(toCelsius.temperatureUnit, .celsius)
        XCTAssertEqual(toCelsius.networkUnit, .bits, "temperature copy keeps network unit")
        XCTAssertEqual(norm(toCelsius.caption(s(125), unit: .bytesPerSecond)), "Stale · 12:41 PM", "temperature copy keeps zone")
        XCTAssertEqual(toCelsius.text(v(34), unit: .celsius), "34 °C")
        XCTAssertEqual(toCelsius.text(v(125), unit: .bytesPerSecond), "1 Kb/s")
        // Chained copies in either order keep both units and the zone; the original is unchanged.
        let both = OverviewFormat(timeZone: plus3).with(networkUnit: .bits).with(temperatureUnit: .fahrenheit)
        let reversed = OverviewFormat(timeZone: plus3).with(temperatureUnit: .fahrenheit).with(networkUnit: .bits)
        for f in [both, reversed] {
            XCTAssertEqual(f.temperatureUnit, .fahrenheit)
            XCTAssertEqual(f.networkUnit, .bits)
            XCTAssertEqual(norm(f.caption(s(34), unit: .celsius)), "Stale · 12:41 PM")
            XCTAssertEqual(f.text(v(125), unit: .bytesPerSecond), "1 Kb/s")
        }
        XCTAssertEqual(base.networkUnit, .bits)
        XCTAssertEqual(base.temperatureUnit, .fahrenheit)
    }

    // MARK: Actual views

    func testInjectedBitsFormatterIsHonoredOnFirstRenderIncludingSpokenRows() {
        let bits = netView(referenceDisplay, .bits)
        XCTAssertEqual(netRates(bits), ["224 Kb/s", "88 Kb/s"], "28,000 and 11,000 B/s as bits")
        let ax = unitAXRows(bits, "network")
        XCTAssertEqual(ax.label, "Network, download 224 Kb/s, upload 88 Kb/s")
        XCTAssertEqual(ax.rows.map(\.label), ["Download speed", "Upload speed"])
        XCTAssertEqual(ax.rows.map(\.value), ["224 Kb/s", "88 Kb/s"])
        XCTAssertEqual(ax.rows.map { norm($0.help) }, ["Current, updated 9:41 AM", "Current, updated 9:41 AM"])
        let big = netView(disp(status: .live, download: v(1e18), upload: v(125)), .bits)
        XCTAssertEqual(netRates(big), ["8,000,000 Tb/s", "1 Kb/s"])
        XCTAssertEqual(unitAXRows(big, "network").label, "Network, download 8,000,000 Tb/s, upload 1 Kb/s")
    }

    func testByteViewsKeepCurrentRatesAndSpokenRowsForEveryConstructionPath() {
        // Green controls: default, legacy, zone and explicit-bytes construction all keep byte text.
        let views = [laidOut(referenceDisplay, 856, 640), OverviewView(display: referenceDisplay, timeZone: plus3),
                     netView(referenceDisplay, .bytes)]
        for (i, view) in views.enumerated() {
            XCTAssertEqual(netRates(view), ["28 KB/s", "11 KB/s"], "path \(i)")
            let ax = unitAXRows(view, "network")
            XCTAssertEqual(ax.label, "Network, download 28 KB/s, upload 11 KB/s", "path \(i)")
            XCTAssertEqual(ax.rows.map(\.value), ["28 KB/s", "11 KB/s"], "path \(i)")
        }
        let widest = netView(disp(download: v(1e18), upload: v(0)), .bytes)
        XCTAssertEqual(netRates(widest), ["1,000,000 TB/s", "0 B/s"])
    }

    func testExplicitBytesReversesBitsAndNilNetworkUnitRetainsTheCurrentSelection() {
        let display = referenceDisplay
        let view = netView(display, .bits)
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"], "injected bits first")
        view.apply(display, networkUnit: .bytes)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(netRates(view), ["28 KB/s", "11 KB/s"], "explicit bytes reverses")
        XCTAssertEqual(unitAXRows(view, "network").label, "Network, download 28 KB/s, upload 11 KB/s")
        view.apply(display)
        XCTAssertEqual(netRates(view), ["28 KB/s", "11 KB/s"], "nil retains the explicit bytes selection")
        view.apply(display, networkUnit: .bits)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"], "explicit bits")
        XCTAssertEqual(unitAXRows(view, "network").label, "Network, download 224 Kb/s, upload 88 Kb/s")
        view.apply(display, networkUnit: .bits)
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"], "repeated apply is idempotent, not rescaled")
        view.apply(display)
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"], "nil retains bits")
    }

    func testTemperatureOnlyApplyRetainsInjectedBitsAndBothSelectionsCoexist() {
        let display = referenceDisplay
        let view = netView(display, .bits)
        view.apply(display, temperatureUnit: .fahrenheit)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "93 °F", "temperature applied")
        XCTAssertEqual(ovText(view, "overview.battery.temperature"), "77 °F")
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"], "temperature-only apply retains injected bits")
        view.apply(display, temperatureUnit: .celsius)
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "34 °C")
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"], "celsius apply retains bits")
        // Both injected: Fahrenheit and Bits coexist, in either direction of change.
        let both = netView(display, .bits, temp: .fahrenheit)
        XCTAssertEqual(ovText(both, "overview.cpu.temperature"), "93 °F")
        XCTAssertEqual(netRates(both), ["224 Kb/s", "88 Kb/s"])
        both.apply(display, temperatureUnit: .fahrenheit, networkUnit: .bytes)
        XCTAssertEqual(ovText(both, "overview.cpu.temperature"), "93 °F", "network change keeps explicit temperature")
        XCTAssertEqual(netRates(both), ["28 KB/s", "11 KB/s"])
        both.apply(display, temperatureUnit: .celsius, networkUnit: .bits)
        XCTAssertEqual(ovText(both, "overview.cpu.temperature"), "34 °C")
        XCTAssertEqual(netRates(both), ["224 Kb/s", "88 Kb/s"])
        // Control: a Fahrenheit-only injected view keeps byte rates.
        let temperatureOnly = netView(display, .bytes, temp: .fahrenheit)
        XCTAssertEqual(ovText(temperatureOnly, "overview.cpu.temperature"), "93 °F")
        XCTAssertEqual(netRates(temperatureOnly), ["28 KB/s", "11 KB/s"])
    }

    func testBitsStaleMeasuringUnavailableAndInvalidViewsKeepCaptionsToneHelpAndZone() {
        let cases: [(String, OverviewDisplay)] = [
            ("current", disp(download: v(125), upload: v(1))),
            ("stale", disp(download: s(125), upload: v(1))),
            ("stale both t1", disp(download: s(125, t1), upload: s(1, t1))),
            ("measuring", disp(download: .measuring, upload: .measuring)),
            ("download measuring", disp(download: .measuring, upload: v(1))),
            ("unavailable", disp(download: .unavailable(.failed), upload: .unavailable(.failed))),
            ("not connected", disp(download: na, upload: na)),
            ("invalid", disp(download: v(1e18.nextUp), upload: v(-1))),
            ("nan", disp(download: v(.nan), upload: v(.infinity))),
        ]
        for zone in [gmt, plus3] {
            for (name, display) in cases {
                let b = netView(display, .bytes, zone: zone), t = netView(display, .bits, zone: zone)
                let tag = "\(name) \(zone.secondsFromGMT())"
                XCTAssertEqual(norm(ovText(t, "overview.caption.network")), norm(ovText(b, "overview.caption.network")), "\(tag) caption")
                for id in netIDs {
                    XCTAssertEqual((ovFind(t, id) as? NSTextField)?.textColor, (ovFind(b, id) as? NSTextField)?.textColor, "\(tag) \(id) tone")
                }
                let ta = unitAXRows(t, "network"), ba = unitAXRows(b, "network")
                XCTAssertEqual(ta.rows.map { norm($0.help) }, ba.rows.map { norm($0.help) }, "\(tag) help")
                XCTAssertEqual(ta.rows.map(\.label), ba.rows.map(\.label), "\(tag) row labels")
                XCTAssertEqual(nonNetworkText(t), nonNetworkText(b), "\(tag) non-network text")
            }
        }
        let stale = netView(disp(download: s(125), upload: v(1)), .bits, zone: plus3)
        XCTAssertEqual(netRates(stale), ["1 Kb/s", "8 b/s"])
        XCTAssertEqual(norm(ovText(stale, "overview.caption.network")), "Stale · 12:41 PM")
        XCTAssertEqual(norm(unitAXRows(stale, "network").label), "Network, download 1 Kb/s, upload 8 b/s, stale, as of 12:41 PM")
        XCTAssertEqual(norm(unitAXRows(stale, "network").rows.first?.help), "Stale, as of 12:41 PM")
        let measuring = netView(disp(download: .measuring, upload: .measuring), .bits)
        XCTAssertEqual(netRates(measuring), ["—", "—"])
        XCTAssertEqual(ovText(measuring, "overview.caption.network"), "Measuring…")
        XCTAssertEqual(unitAXRows(measuring, "network").label, "Network, measuring")
        XCTAssertEqual(unitAXRows(measuring, "network").rows.map(\.value), ["measuring", "measuring"])
        let invalid = netView(disp(download: v(1e18.nextUp), upload: v(-1)), .bits)
        XCTAssertEqual(netRates(invalid), ["—", "—"])
        XCTAssertEqual(unitAXRows(invalid, "network").rows.map(\.value), ["invalid value", "invalid value"])
    }

    func testBitsSelectionKeepsEveryNonNetworkValueRefreshStateAndCardGraphFrames() {
        let ids = upperCards.map { "overview.graph.\($0)" } + upperCards.map { "overview.card.\($0)" }
            + ["overview.card.battery", "overview.card.disk", "overview.header.refresh.status"]
        for refresh in [ReturnRefreshState.idle, .refreshing, .failed, .deferred] {
            let display = referenceDisplay.with(returnRefresh: refresh)
            let b = netView(display, .bytes), t = netView(display, .bits)
            XCTAssertEqual(nonNetworkText(t), nonNetworkText(b), "text \(refresh)")
            XCTAssertEqual(ids.map { ovFrame(t, $0) }, ids.map { ovFrame(b, $0) }, "frames \(refresh)")
            XCTAssertEqual(ovText(t, "overview.header.refresh.status"), ovText(b, "overview.header.refresh.status"), "refresh label \(refresh)")
        }
        // Switching on one live view leaves refresh presentation and non-network text untouched.
        let refreshing = referenceDisplay.with(returnRefresh: .refreshing)
        let view = netView(refreshing, .bytes)
        let before = nonNetworkText(view)
        view.apply(refreshing, networkUnit: .bits)
        XCTAssertEqual(nonNetworkText(view), before)
        XCTAssertEqual(ovText(view, "overview.header.refresh.status"), "Refreshing readings")
        XCTAssertEqual(netRates(view), ["224 Kb/s", "88 Kb/s"])
    }

    func testWidestBitRatesFitContainedAndNonOverlappingAtSupportedSizesInBothAppearances() {
        let cases: [(String, OverviewDisplay, [String])] = [
            ("max", disp(status: .live, download: v(1e18), upload: v(1e18)), ["8,000,000 Tb/s", "8,000,000 Tb/s"]),
            ("max download", disp(status: .live, download: v(1e18), upload: v(125)), ["8,000,000 Tb/s", "1 Kb/s"]),
            ("max upload", disp(status: .live, download: v(125), upload: v(1e18)), ["1 Kb/s", "8,000,000 Tb/s"]),
            ("rollover", disp(status: .live, download: v(124_937_500), upload: v(124_937_375_000)), ["1 Gb/s", "999 Gb/s"]),
            ("stale max", disp(status: .stale, download: s(1e18), upload: s(1e18)), ["8,000,000 Tb/s", "8,000,000 Tb/s"]),
            ("reference", referenceDisplay, ["224 Kb/s", "88 Kb/s"]),
        ]
        let frameIDs = upperCards.map { "overview.graph.\($0)" } + upperCards.map { "overview.card.\($0)" }
        let parts = ["overview.download.arrow", "overview.download", "overview.upload.arrow", "overview.upload"]
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            for (w, h) in [(856.0, 640.0), (756.0, 620.0)] {
                let geo = Geo(w: CGFloat(w), h: CGFloat(h))
                for (name, display, want) in cases {
                    let tag = "\(name) \(look.rawValue)@\(Int(w))"
                    let view = netView(display, .bits, w: CGFloat(w), h: CGFloat(h), look: look)
                    let control = netView(display, .bytes, w: CGFloat(w), h: CGFloat(h), look: look)
                    XCTAssertEqual(netRates(view), want, tag)
                    XCTAssertEqual(frameIDs.map { ovFrame(view, $0) }, frameIDs.map { ovFrame(control, $0) }, "\(tag) card/graph frames unchanged")
                    // Containment and non-overlap use the actual layout (card width (w-75)/4, 13 -> 12 -> 11pt, one or two rows).
                    assertNetwork(view, geo, geo.upperW - 32, tag)
                    XCTAssertEqual(overlaps(view, parts), [], tag)
                    if let card = ovFrame(view, "overview.card.network") {
                        for id in parts {
                            guard let frame = ovFrame(view, id) else { XCTFail("\(tag) \(id) missing"); continue }
                            XCTAssertGreaterThanOrEqual(frame.minX, card.minX + 15.5, "\(tag) \(id) left")
                            XCTAssertLessThanOrEqual(frame.maxX, card.maxX - 15.5, "\(tag) \(id) right")
                        }
                    } else { XCTFail("\(tag) network card missing") }
                    for id in netIDs {
                        guard let field = ovFind(view, id) as? NSTextField else { XCTFail("\(tag) \(id) missing"); continue }
                        XCTAssertGreaterThanOrEqual(field.bounds.width + 0.5, ovMeasure(field.stringValue, field.font), "\(tag) \(id) clipped")
                    }
                }
            }
        }
    }
}

// MARK: - Issue #491: the temperature moves into the CPU card

extension OverviewViewTests {
    func testTopRowHasThreeEqualCardsAcrossTheRowAndNoTemperatureCard() {
        for (w, h) in [(856.0, 640.0), (756.0, 620.0), (1096.0, 860.0)] as [(CGFloat, CGFloat)] {
            let view = laidOut(referenceDisplay, w, h), geo = Geo(w: w, h: h), tag = "\(Int(w))x\(Int(h))"
            for (i, name) in upperCards.enumerated() {
                ovExpect(ovFrame(view, "overview.card.\(name)"), "\(tag) \(name)", x: geo.upperX(i), y: 109, w: geo.upperW, tol: 0.5)
            }
            XCTAssertEqual(ovFrame(view, "overview.card.network")?.maxX ?? 0, w - 21, accuracy: 0.5, "\(tag) the row ends at the right margin")
            for id in ["overview.card.temperature", "overview.title.temperature", "overview.graph.temperature", "overview.value.temperature",
                       "overview.secondary.temperature", "overview.caption.temperature"] {
                XCTAssertNil(ovFind(view, id), "\(tag) \(id) is gone")
            }
        }
    }

    func testCPUCardShowsTemperatureAndFanUnderItsChartOnMemorysUsedAndSwapLine() {
        for (w, h) in [(856.0, 640.0), (756.0, 620.0)] as [(CGFloat, CGFloat)] {
            let view = laidOut(referenceDisplay, w, h), tag = "\(Int(w))x\(Int(h))"
            XCTAssertEqual(ovText(view, "overview.cpu.temperature.label"), "Temperature", tag)
            XCTAssertEqual(ovText(view, "overview.cpu.fan.label"), "Fan", tag)
            XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "34 °C", tag)
            XCTAssertEqual(ovText(view, "overview.cpu.fan"), "1,240 rpm", tag)
            XCTAssertEqual((ovFind(view, "overview.cpu.temperature") as? NSTextField)?.textColor, NSColor.labelColor, tag)
            assertCPUSensorRow(view, Geo(w: w, h: h), tag)
            if let temperature = ovFrame(view, "overview.cpu.temperature"), let used = ovFrame(view, "overview.memory.used"),
               let fan = ovFrame(view, "overview.cpu.fan"), let swap = ovFrame(view, "overview.memory.swap") {
                XCTAssertEqual(temperature.midY, used.midY, accuracy: 0.5, "\(tag) the CPU row keeps Memory's rhythm")
                let cpuFont = (ovFind(view, "overview.cpu.temperature") as? NSTextField)?.font?.pointSize
                let memoryFont = (ovFind(view, "overview.memory.used") as? NSTextField)?.font?.pointSize
                XCTAssertEqual(cpuFont, memoryFont, "\(tag) both rows follow the process rows' type size")
                XCTAssertEqual(cpuFont, w >= 856 ? 13 : 12, "\(tag) large type only in the roomy cards")
                XCTAssertEqual(fan.midY, swap.midY, accuracy: 0.5, "\(tag) the fan sits where Swap sits")
            } else { XCTFail("\(tag) row frames missing") }
        }
    }

    func testAMacWithoutAFanShowsTheTemperatureAlone() {
        let view = laidOut(disp(status: .live, cpu: v(4), gpu: v(7), temperature: v(34), fanless: true), 856, 640)
        XCTAssertEqual(ovText(view, "overview.cpu.temperature"), "34 °C")
        XCTAssertNil(ovText(view, "overview.cpu.fan"), "nothing on the right")
        XCTAssertNil(ovText(view, "overview.cpu.fan.label"), "no Fan title")
        XCTAssertEqual(unitAXRows(view, "cpu").rows.map(\.label), ["CPU usage", "GPU usage", "Temperature"])
        assertCPUSensorRow(view, Geo(w: 856, h: 640), "fanless")
        // A Mac with a fan whose speed is missing keeps its Fan title with a dash.
        let missing = laidOut(disp(status: .live, cpu: v(4), gpu: v(7), temperature: v(34)), 856, 640)
        XCTAssertEqual(ovText(missing, "overview.cpu.fan.label"), "Fan")
        XCTAssertEqual(ovText(missing, "overview.cpu.fan"), "—")
        XCTAssertEqual((ovFind(missing, "overview.cpu.fan") as? NSTextField)?.textColor, NSColor.tertiaryLabelColor)
        // The same view shows the fan again when a reading lists one.
        view.apply(referenceDisplay)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(ovText(view, "overview.cpu.fan.label"), "Fan")
        XCTAssertEqual(ovText(view, "overview.cpu.fan"), "1,240 rpm")
        XCTAssertEqual(unitAXRows(view, "cpu").rows.map(\.label), ["CPU usage", "GPU usage", "Temperature", "Fan speed"])
    }
}

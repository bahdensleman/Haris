import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
import DiskScanCore
@testable import BatteryBar

final class DiskHealthViewTests: XCTestCase {
    private static let wall = Date(timeIntervalSince1970: 2_000_000_000)
    private static let explanation = "The drive's own S.M.A.R.T. check. It can't predict every failure, so keep backups."
    private static let cases: [(DiskHealthState, String, String, NSColor)] = [
        (.verified, "No problems reported", "checkmark.circle", .systemGreen),
        (.failing, "Drive reports a failure", "exclamationmark.octagon", .systemRed),
        (.notSupported, "Drive check not supported", "circle.dashed", .secondaryLabelColor),
        (.notAvailable, "Drive check not available", "circle.dashed", .secondaryLabelColor),
        (.readError, "Couldn't read drive status", "exclamationmark.circle", .secondaryLabelColor),
        (.incomplete, "Drive check incomplete", "circle.dashed", .secondaryLabelColor)]
    private func snapshot(_ state: DiskHealthState = .verified, stores: [DiskHealthStore] = []) -> DiskHealthSnapshot {
        .init(result: .init(state: state, stores: stores), capturedAt: 100, checkedAt: Self.wall)
    }
    private func texts(_ view: NSView) -> [String] { ovAll(view).compactMap { $0 as? NSTextField }.filter(ovShown).map(\.stringValue) }
    private func required(_ view: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSView {
        try XCTUnwrap(ovAll(view).first { $0.accessibilityIdentifier() == id && ovShown($0) }, "Visible \(id) is required", file: file, line: line)
    }
    private func press(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) throws {
        let target = try XCTUnwrap(button.target as? NSObject, "Button has an action target", file: file, line: line)
        let action = try XCTUnwrap(button.action, "Button has an action", file: file, line: line)
        _ = target.perform(action, with: button)
    }
    private func openTool(_ w: WindowFixture) throws -> NSView {
        w.window.select(.extensions)
        let root = try XCTUnwrap(w.root)
        let open = try XCTUnwrap(ovFind(root, "extensions.driveHealth.open") as? NSButton, "Extensions offers the Drive Health Open control")
        try press(open)
        return try required(root, "driveHealth.root")
    }
    private func tool(_ sample: DiskHealthSnapshot?, now: Double = 100) throws -> (WindowFixture, NSView) {
        let w = WindowFixture()
        if let sample { w.f.finish(sample.result.state, stores: sample.result.stores) }
        w.f.time = now
        do { return (w, try openTool(w)) }
        catch { w.cleanup(); throw error }
    }
    private func populatedOverview() -> OverviewView {
        let unavailable = OverviewReading.unavailable(.missingSource)
        return OverviewView(display: OverviewDisplay(liveStatus: .notLive,
            cpu: unavailable, gpu: unavailable, memory: unavailable, temperature: unavailable, fanRPM: unavailable,
            download: unavailable, upload: unavailable, batteryCharge: unavailable, batteryHealth: unavailable,
            batteryCycles: unavailable, batteryTemperature: unavailable,
            disk: .capacity(used: 193_000_000_000, total: 2_000_000_000_000, free: 1_800_000_000_000,
                displayTime: Self.wall, isStale: false,
                categories: [.init(name: "Applications", bytes: 72_000_000_000), .init(name: "Documents", bytes: 48_000_000_000),
                             .init(name: "Downloads", bytes: 10_000_000_000)],
                source: OverviewDiskSource(scope: "Home", date: Self.wall)),
            batteryMaximumCapacity: .unavailable(.missingSource), returnRefresh: .idle))
    }
    private func symbol(_ image: NSImage) -> Data? {
        image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            .applying(.init(paletteColors: [.black])))?.tiffRepresentation
    }
    private func assertStatus(_ status: NSView, text: String, icon: String, tint: NSColor, file: StaticString = #filePath, line: UInt = #line) throws {
        let label = try XCTUnwrap(ovAll(status).compactMap { $0 as? NSTextField }.first { ovShown($0) && $0.stringValue == text },
                                 "Exact drive wording: \(text)", file: file, line: line)
        XCTAssertEqual(label.textColor, tint, "Status text uses semantic tint", file: file, line: line)
        let reference = try XCTUnwrap(NSImage(systemSymbolName: icon, accessibilityDescription: nil), file: file, line: line)
        let expected = try XCTUnwrap(symbol(reference), file: file, line: line)
        let image = ovAll(status).compactMap { $0 as? NSImageView }.first { ovShown($0) && $0.image.flatMap(symbol) == expected }
        XCTAssertNotNil(image, "Status uses SF Symbol \(icon)", file: file, line: line)
        XCTAssertEqual(image?.contentTintColor, tint, "Status icon uses semantic tint", file: file, line: line)
    }
    func testVerifiedWordingIsDriveReportedAndIdenticalAcrossPages() throws {
        for (state, text, icon, tint) in Self.cases {
            let overview = OverviewView()
            overview.setDiskHealth(snapshot(state), now: 100)
            let (w, detail) = try tool(snapshot(state)); defer { w.cleanup() }
            try assertStatus(required(overview, "overview.disk.health"), text: text, icon: icon, tint: tint)
            try assertStatus(required(detail, "driveHealth.status"), text: text, icon: icon, tint: tint)
            XCTAssertTrue(texts(detail).contains("Drive Health"), "Extensions tool has its approved title")
            XCTAssertTrue(texts(detail).contains("What your startup drive reports about itself."), "Always describes the startup drive")
            XCTAssertTrue(texts(detail).contains("Checked just now"), "Uses the health read, not a scan timestamp")
            if state == .verified || state == .failing { XCTAssertTrue(texts(detail).contains(Self.explanation), "The drive check is not a prediction or backup guarantee") }
            if state == .failing { XCTAssertTrue(texts(detail).contains("Back up your files now."), "Failing gives the approved next step") }
            for view in [overview as NSView, detail] {
                XCTAssertFalse(texts(view).contains { $0.lowercased().contains("healthy") }, "Never guarantee health")
            }
        }
    }
    func testEachStateHasItsApprovedWordingAndSymbol() throws {
        // Separate cases continue after a missing UI instead of hiding later states.
        for (state, text, icon, tint) in Self.cases {
            let view = OverviewView(); view.setDiskHealth(snapshot(state), now: 100)
            guard let status = ovFind(view, "overview.disk.health") else { XCTFail("\(state): missing overview.disk.health"); continue }
            try assertStatus(status, text: text, icon: icon, tint: tint)
        }
    }
    func testPerStoreWordsAndSyntheticLabelsNeverExposeDeviceIdentifiers() throws {
        let states: [(DiskHealthState, String)] = [(.verified, "Verified"), (.failing, "Failing"), (.notSupported, "Not supported"), (.notAvailable, "Not available"), (.readError, "Couldn't read")]
        let (w, view) = try tool(snapshot(.failing, stores: states.enumerated().map { .init(identifier: "disk\($0.offset + 4)s2", state: $0.element.0) }))
        defer { w.cleanup() }
        for (i, pair) in states.enumerated() {
            XCTAssertTrue(texts(view).contains("Physical store \(i + 1)"), "Each store has a synthetic ordinal label")
            XCTAssertTrue(texts(view).contains(pair.1), "Per-store state stays distinct: \(pair.1)")
        }
        XCTAssertFalse(texts(view).contains { $0.range(of: #"disk[0-9]+s[0-9]+"#, options: .regularExpression) != nil }, "Raw store identifiers are not displayed")
    }
    func testNoReadingNeverInventsVerifiedOrCheckedTime() throws {
        let overview = OverviewView(); overview.setDiskHealth(nil, now: 100)
        let (w, detail) = try tool(nil); defer { w.cleanup() }
        for (view, id) in [(overview as NSView, "overview.disk.health"), (detail, "driveHealth.status")] {
            let status = try required(view, id)
            XCTAssertTrue(texts(status).contains("Drive check not available"), "No reading is explicitly unavailable")
            XCTAssertFalse(texts(view).contains("No problems reported"), "Absence is not Verified")
            XCTAssertFalse(texts(view).contains { $0.hasPrefix("Checked ") }, "No invented successful check time")
        }
        let check = try XCTUnwrap(ovFind(detail, "driveHealth.check") as? NSButton)
        XCTAssertEqual(check.title, "Checking…", "Initial shared read has visible feedback")
        XCTAssertFalse(check.isEnabled)
    }
    func testDriveTypeComesFromBothStoreFlags() throws {
        for (ssd, inside, expected) in [(true, true, "Internal SSD"), (false, true, "Internal drive"), (true, false, "External SSD"), (false, false, "External drive")] {
            let (w, view) = try tool(snapshot(stores: [.init(identifier: "disk4s2", state: .verified, solidState: ssd, internalDrive: inside)]))
            defer { w.cleanup() }
            XCTAssertTrue(texts(view).contains("Type"), "Type has its own row")
            XCTAssertTrue(texts(view).contains(expected), "Both physical flags decide \(expected)")
        }
    }
    func testStaleMarkerUsesClockAndRetainsTextWithoutPretendingFreshness() throws {
        for (state, text, _, _) in Self.cases {
            let overview = OverviewView(); overview.setDiskHealth(snapshot(state), now: 25_301)
            let status = try required(overview, "overview.disk.health")
            XCTAssertTrue(texts(status).contains(text + " · checked 7 h ago"), "Stale retains \(state) plus seven-hour age")
            let clock = try XCTUnwrap(NSImage(systemSymbolName: "clock", accessibilityDescription: nil))
            let expected = try XCTUnwrap(symbol(clock))
            XCTAssertTrue(ovAll(status).compactMap { $0 as? NSImageView }.contains { ovShown($0) && $0.image.flatMap(symbol) == expected }, "Stale status has a clock symbol")
            let (w, detail) = try tool(snapshot(state), now: 25_301); defer { w.cleanup() }
            XCTAssertTrue(texts(detail).contains("Checked 7 h ago") || texts(detail).contains("Checking…"), "Pending stale refresh retains age or says Checking")
            XCTAssertEqual(w.f.health.snapshot?.capturedAt, 100, "Opening the tool cannot freshen cached evidence")
            XCTAssertEqual(w.f.work.count, 1, "First stale tool demand refreshes once")
        }
    }
    func testFreshAgeUsesMinutesThenHoursAndSixHourBoundary() throws {
        let overview = OverviewView()
        for (now, age) in [(100.0, "Checked just now"), (159.999, "Checked just now"), (160.0, "Checked 1 min ago"), (220.0, "Checked 2 min ago"), (3699.0, "Checked 59 min ago"), (3700.0, "Checked 1 h ago"), (21_700.0, "Checked 6 h ago")] {
            let (w, view) = try tool(snapshot(), now: now); defer { w.cleanup() }
            overview.setDiskHealth(snapshot(), now: now)
            XCTAssertTrue(texts(view).contains(age), "Health age at \(now): \(age)")
            XCTAssertFalse(texts(overview).contains { $0.contains(" · checked") }, "Result is not older than six hours yet")
        }
        overview.setDiskHealth(snapshot(), now: 21_701)
        XCTAssertTrue(texts(overview).contains("No problems reported · checked 6 h ago"), "One second past six hours must be marked stale")
    }
    func testAgeFormatterUsesJustNowBelowOneMinute() {
        for now in [100.0, 100.5, 159.999] {
            XCTAssertEqual(DiskHealthText.age(snapshot(), now: now), "just now", "Under sixty seconds must not say zero minutes")
        }
        XCTAssertEqual(DiskHealthText.age(snapshot(), now: 160), "1 min")
        XCTAssertEqual(DiskHealthText.age(snapshot(), now: 3700), "1 h")
    }
    private func noOverlap(_ a: NSView, _ b: NSView, in root: NSView, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let intersection = ovTopFrame(a, in: root).intersection(ovTopFrame(b, in: root))
        XCTAssertTrue(intersection.isNull || intersection.width * intersection.height < 0.5, message, file: file, line: line)
    }
    private func fits(_ leaf: NSView, in root: NSView, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(root.bounds.insetBy(dx: -0.5, dy: -0.5).contains(ovTopFrame(leaf, in: root)), "\(message): contained", file: file, line: line)
        XCTAssertGreaterThan(leaf.bounds.width, 0, "\(message): nonzero width", file: file, line: line)
        XCTAssertGreaterThan(leaf.bounds.height, 0, "\(message): nonzero height", file: file, line: line)
        if let text = leaf as? NSTextField, !text.stringValue.isEmpty {
            let font = text.font ?? NSFont.systemFont(ofSize: 13)
            if text.cell?.wraps == true && text.maximumNumberOfLines != 1 {
                let needed = (text.stringValue as NSString).boundingRect(with: NSSize(width: text.bounds.width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
                XCTAssertGreaterThanOrEqual(text.bounds.height + 0.5, ceil(needed.height), "\(message): wrapped copy fits", file: file, line: line)
            } else {
                XCTAssertGreaterThanOrEqual(text.bounds.width + 0.5, ovMeasure(text.stringValue, font), "\(message): full text fits", file: file, line: line)
                XCTAssertGreaterThanOrEqual(text.bounds.height + 0.5, OverviewMetrics.height(font), "\(message): text height fits", file: file, line: line)
            }
        }
    }
    func testOverviewDiskStatusFitsTitleRowAtAllFourOwnerSizes() throws {
        for (width, height) in [(756, 620), (856, 640), (1200, 620), (1800, 1200)] {
            for stale in [false, true] {
                for (state, _, _, _) in Self.cases {
                    let view = populatedOverview(); view.setDiskHealth(snapshot(state), now: stale ? 25_301 : 100)
                    view.frame = NSRect(x: 0, y: 0, width: width, height: height); view.layoutSubtreeIfNeeded()
                    let tag = "\(width)x\(height) \(state) stale=\(stale)"
                    guard let status = ovFind(view, "overview.disk.health") else { XCTFail("\(tag): missing Disk status"); continue }
                    let card = try required(view, "overview.card.disk"), title = try required(view, "overview.title.disk")
                    let summary = try required(view, "overview.disk.summary")
                    fits(status, in: card, tag)
                    noOverlap(status, title, in: card, tag + ": status must not overlap Disk title")
                    noOverlap(status, summary, in: card, tag + ": status must not overlap summary")
                    let titleFrame = ovTopFrame(title, in: card), statusFrame = ovTopFrame(status, in: card)
                    XCTAssertGreaterThanOrEqual(statusFrame.minX, titleFrame.maxX, "\(tag): status is on the title's right")
                    XCTAssertEqual(statusFrame.maxX, card.bounds.width - titleFrame.minX, accuracy: 1, "\(tag): status is right-aligned to card inset")
                    XCTAssertTrue(statusFrame.minY < titleFrame.maxY && statusFrame.maxY > titleFrame.minY, "\(tag): status stays on the title row")
                    let leaves = ovAll(card).filter { ovShown($0) && ($0 is NSTextField || $0 is NSImageView || $0 is NSButton) }
                    for leaf in leaves { fits(leaf, in: card, tag + ": " + (leaf.accessibilityIdentifier())) }
                    for i in leaves.indices { for j in leaves.indices where j > i { noOverlap(leaves[i], leaves[j], in: card, tag + ": card leaves stay separate") } }
                }
            }
        }
    }
    func testDriveHealthToolDoesNotOverlapOrClipAtAllFourSizes() throws {
        for (width, height) in [(756, 620), (856, 640), (1200, 620), (1800, 1200)] {
            let w = WindowFixture(); defer { w.cleanup() }
            w.f.finish(.failing, stores: [.init(identifier: "disk4s2", state: .failing, solidState: true, internalDrive: true), .init(identifier: "disk7s3", state: .readError)])
            w.window.select(.extensions)
            let root = try XCTUnwrap(w.root)
            guard let open = ovFind(root, "extensions.driveHealth.open") as? NSButton else {
                XCTFail("\(width)x\(height): Drive Health tool must be reachable in Extensions"); continue
            }
            try press(open)
            let page = try required(root, "extensions.root")
            // Start wide enough that the page minimum cannot compress the sidebar measurement.
            root.frame = NSRect(x: 0, y: 0, width: width * 2, height: height)
            root.layoutSubtreeIfNeeded()
            let sidebarWidth = root.frame.width - page.frame.width
            root.frame.size.width = CGFloat(width) + sidebarWidth
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(page.frame.width, CGFloat(width), accuracy: 0.5, "Extensions page has the requested width")
            XCTAssertEqual(page.frame.height, CGFloat(height), accuracy: 0.5, "Extensions page has the requested height")
            let view = try required(page, "driveHealth.root")
            fits(view, in: page, "\(width)x\(height) tool")
            let leaves = layoutLeaves(view)
            XCTAssertFalse(leaves.isEmpty, "Tool is not an empty placeholder")
            for leaf in leaves { fits(leaf, in: view, "\(width)x\(height): \(leaf.accessibilityIdentifier())") }
            for i in leaves.indices { for j in leaves.indices where j > i { noOverlap(leaves[i], leaves[j], in: view, "Tool labels, status, stores and controls stay separate") } }
        }
    }
    private func layoutLeaves(_ root: NSView) -> [NSView] {
        ovAll(root).filter { view in
            guard ovShown(view), view is NSTextField || view is NSImageView || view is NSButton else { return false }
            // Native button content belongs inside its button, not beside it.
            var parent = view.superview
            while let current = parent, current !== root {
                if current is NSButton { return false }
                parent = current.superview
            }
            return true
        }
    }
    func testToolCopyAndRowsAlignToStatusIncludingTextCellInsets() throws {
        for width in [756, 856, 1200, 1800] {
            let (w, view) = try tool(snapshot(.failing, stores: [.init(identifier: "disk4s2", state: .failing, solidState: true, internalDrive: true)]))
            defer { w.cleanup() }
            let root = try XCTUnwrap(w.root)
            let page = try required(root, "extensions.root")
            // Start wide enough that the page minimum cannot compress the sidebar measurement.
            root.frame = NSRect(x: 0, y: 0, width: width * 2, height: 620)
            root.layoutSubtreeIfNeeded()
            let sidebarWidth = root.frame.width - page.frame.width
            root.frame.size.width = CGFloat(width) + sidebarWidth
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(page.frame.width, CGFloat(width), accuracy: 0.5, "Extensions page has the requested width")
            XCTAssertEqual(page.frame.height, 620, accuracy: 0.5, "Extensions page has the requested height")
            let status = try required(view, "driveHealth.status")
            let left = status.convert(status.bounds, to: view).minX
            for text in [Self.explanation, "Back up your files now.", "Physical store 1", "Type"] {
                let label = try XCTUnwrap(ovAll(view).compactMap { $0 as? NSTextField }.first { ovShown($0) && $0.stringValue == text })
                let cell = try XCTUnwrap(label.cell)
                let rendered = label.convert(cell.titleRect(forBounds: label.bounds), to: view)
                XCTAssertEqual(rendered.minX, left, accuracy: 0.5, "\(width): \(text) aligns at the rendered text edge, including cell padding")
            }
        }
    }

    /// Counts any attempt to scan; the page uses fake listings if a test explicitly scans.
    private final class Listing: DiskListing {
        let fake = DiskFakeListing()
        var accesses = 0
        init() { fake.root("/SyntheticHome"); fake.folder("/SyntheticHome", [fake.file("notes", 200)]) }
        func canonicalPath(_ path: String) throws -> String { accesses += 1; return try fake.canonicalPath(path) }
        func entry(at path: String) throws -> DiskEntry { accesses += 1; return try fake.entry(at: path) }
        func children(of path: String, expecting identity: FileIdentity) throws -> [DiskEntry] { accesses += 1; return try fake.children(of: path, expecting: identity) }
    }
    private final class WindowFixture {
        let f = SmartHealthFixture()
        let listing = Listing()
        var root: NSView?
        var window: MainWindowController!
        var diskTicks: [() -> Void] = []
        var folderPrompts = 0, trashMoves = 0
        init() {
            let environment = DiskEnvironment(listing: listing, workers: 1, clock: { 0 }, homePath: { "/SyntheticHome" }, externalVolumes: { [] },
                chooseFolder: { [weak self] in self?.folderPrompts += 1; return nil }, volumeUsage: { _ in nil },
                startTicker: { [weak self] _, tick in self?.diskTicks.append(tick); return {} }, observeUnmount: { _ in {} },
                actions: DiskActions(reveal: { _ in }, copyPath: { _ in }, open: { _ in }, quickLook: { _ in },
                    confirmDownload: { _ in false }, moveToTrash: { [weak self] _ in self?.trashMoves += 1 }, confirmTrash: { _ in false }),
                inBackground: { $0() }, onMain: { $0() }, log: { _ in })
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [weak self] in self?.root = $0 }, showAndActivate: {}, hideWindow: {}),
                runtime: f.runtime, clock: { [weak f] in f?.time ?? 0 }, deliverOnMain: { $0() }, diskEnvironment: { environment },
                deviceSpecs: { DeviceSpecs() }, contactSupport: {}, suggest: {}, confirm: { _, _ in false }, openActivityMonitor: { false })
            window.bindDiskHealth(f.health); window.bindAlerts(f.alerts); window.open()
        }
        func cleanup() { window.shutdown(); f.cleanup() }
    }
    func testOverviewAndDriveHealthToolShareOneReading() throws {
        let w = WindowFixture(); defer { w.cleanup() }
        w.f.finish(.verified)
        let root = try XCTUnwrap(w.root)
        XCTAssertNotNil(ovFind(root, "overview.disk.health"), "Overview shows drive health")
        XCTAssertTrue(texts(root).contains("No problems reported"), "shared reader reaches Overview")
        XCTAssertEqual(w.f.reads, 1, "first Overview demand reads once")
        w.window.select(.extensions)
        XCTAssertNotNil(ovFind(root, "extensions.gallery"))
        let open = try XCTUnwrap(ovFind(root, "extensions.driveHealth.open") as? NSButton, "Drive Health has an Open button")
        try press(open)
        XCTAssertNotNil(ovFind(root, "driveHealth.root"), "tool is available")
        XCTAssertTrue(texts(root).contains("No problems reported"), "Tool shares Overview evidence")
        XCTAssertTrue(w.f.work.isEmpty, "Tool reuses fresh shared evidence")
        XCTAssertEqual(w.folderPrompts, 0); XCTAssertEqual(w.listing.accesses, 0); XCTAssertEqual(w.trashMoves, 0)
    }
    func testToolCheckNowShowsCheckingUntilMainPublicationAndSharesOneRead() throws {
        let (w, view) = try tool(snapshot()); defer { w.cleanup() }
        let root = try XCTUnwrap(w.root)
        let button = try XCTUnwrap(ovFind(view, "driveHealth.check") as? NSButton)
        XCTAssertEqual(button.title, "Check now"); XCTAssertTrue(button.isEnabled)
        w.f.time = 220
        try press(button)
        XCTAssertEqual(button.title, "Checking…", "Feedback starts as soon as the read is queued")
        XCTAssertFalse(button.isEnabled, "Check now is disabled during the read")
        for _ in 0..<5 { try press(button) } // A queued double-click action must also coalesce.
        XCTAssertEqual(w.f.work.count, 1, "Rapid clicks share the bounded reader")
        w.f.finish(.failing, deliver: false)
        XCTAssertEqual(button.title, "Checking…", "Worker completion waits for main publication")
        XCTAssertFalse(button.isEnabled)
        w.f.flush()
        XCTAssertEqual(button.title, "Check now"); XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(texts(view).contains("Checked just now"), "Successful refresh updates the age")
        XCTAssertEqual(w.f.reads, 2)
        XCTAssertTrue(texts(view).contains("Drive reports a failure"))
        XCTAssertEqual(w.listing.accesses, 0, "Check now does not run a disk scan")
        XCTAssertEqual(w.folderPrompts, 0); XCTAssertEqual(w.trashMoves, 0)
        w.window.select(.overview)
        XCTAssertTrue(texts(root).contains("Drive reports a failure"), "Check now updates both surfaces")
        XCTAssertEqual(w.f.work.count, 0, "Overview reuses the same result")
    }
    func testToolCheckNowReturnsToEnabledAfterReadErrorWithoutFresheningOldEvidence() throws {
        let (w, view) = try tool(snapshot()); defer { w.cleanup() }
        let button = try XCTUnwrap(ovFind(view, "driveHealth.check") as? NSButton)
        w.f.time = 220; try press(button)
        XCTAssertEqual(button.title, "Checking…"); XCTAssertFalse(button.isEnabled)
        w.f.finish(.readError)
        XCTAssertEqual(button.title, "Check now"); XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(w.f.health.snapshot?.capturedAt, 100)
        XCTAssertTrue(texts(view).contains("Checked 2 min ago"), "A failed refresh must not make old evidence just checked")
    }
    func testComposedPagesAndAlertsShareTheSameInFlightRead() throws {
        let w = WindowFixture(); defer { w.cleanup() }
        try w.f.startAlerts()
        let view = try openTool(w)
        XCTAssertEqual(w.f.work.count, 1, "Overview, alert and Extensions bindings share one in-flight worker")
        let check = try XCTUnwrap(ovFind(view, "driveHealth.check") as? NSButton)
        XCTAssertEqual(check.title, "Checking…"); XCTAssertFalse(check.isEnabled)
        w.f.finish(.failing)
        XCTAssertEqual(w.f.reads, 1, "Composed consumers cannot each create a reader")
        XCTAssertEqual(w.f.notifications.posts.count, 1, "Shared evidence reaches the alert rule")
        XCTAssertEqual(check.title, "Check now"); XCTAssertTrue(check.isEnabled)
        XCTAssertTrue(texts(view).contains("Drive reports a failure"))
        try press(try XCTUnwrap(ovFind(view, "driveHealth.back") as? NSButton))
        XCTAssertEqual(w.f.timers.running, 1, "Back releases only tool demand; the enabled alert keeps its schedule")
        w.window.select(.overview)
        XCTAssertTrue(texts(try XCTUnwrap(w.root)).contains("Drive reports a failure"))
        XCTAssertTrue(w.f.work.isEmpty); XCTAssertEqual(w.listing.accesses, 0)
    }
    func testHomeScanCannotRenameHealthOrRefreshItsTimestamp() throws {
        let w = WindowFixture(); defer { w.cleanup() }; w.f.finish(); w.window.select(.disk)
        let root = try XCTUnwrap(w.root)
        let scan = try XCTUnwrap(ovFind(root, "disk.scan") as? NSButton)
        w.f.time += 21_601; w.f.wall = w.f.wall.addingTimeInterval(21_601)
        try press(scan)
        XCTAssertTrue(w.window.diskPage?.scan?.wait(timeout: 5) ?? false, "Synthetic Home scan completes")
        w.diskTicks.forEach { $0() }
        XCTAssertFalse(ovAll(root).contains { $0.accessibilityIdentifier().hasPrefix("disk.health") }, "Disk has no health section, even after scanning")
        XCTAssertEqual(w.f.health.snapshot?.capturedAt, 100, "Only successful health reads can refresh check time")
        XCTAssertEqual(w.f.reads, 1, "A folder scan is not a SMART read or drive test")
        let view = try openTool(w)
        XCTAssertTrue(texts(view).contains("What your startup drive reports about itself."), "Home scan cannot relabel the startup drive tool")
        XCTAssertEqual(w.f.health.snapshot?.capturedAt, 100, "Opening a stale tool doesn't freshen the scan or health timestamp")
        XCTAssertEqual(w.f.work.count, 1, "Only the new stale tool demand queues a refresh")
    }
    func testDiskPageContainsNoHealthViewsOrControlsAndMakesNoHealthDemand() throws {
        let w = WindowFixture(); defer { w.cleanup() }; w.f.finish()
        w.f.time += 21_601
        w.window.select(.disk)
        let root = try XCTUnwrap(w.root)
        XCTAssertFalse(ovAll(root).contains { $0.accessibilityIdentifier().hasPrefix("disk.health") }, "Disk must completely remove disk.health and disk.health.* views, not just hide them")
        XCTAssertFalse(texts(root).contains("Startup drive health"))
        XCTAssertFalse(ovAll(root).contains { ovShown($0) && ($0 as? NSButton)?.title == "Check now" })
        for id in ["disk.scope", "disk.scan", "disk.status", "disk.selection", "disk.rescan"] {
            XCTAssertNotNil(ovFind(root, id), "Existing Disk content remains: \(id)")
        }
        XCTAssertTrue(w.f.work.isEmpty, "Stale cache does not make the Disk page a health consumer")
        XCTAssertEqual(w.listing.accesses, 0, "Opening Disk still does not start a scan")
    }
    func testToolDemandIsReleasedOnBackPageDetachAndWindowClose() throws {
        for action in ["back", "detach", "close"] {
            let (w, view) = try tool(snapshot()); defer { w.cleanup() }
            // A wake with stale evidence proves that the visible tool owns demand.
            w.f.time += 21_601; w.f.health.wake()
            XCTAssertEqual(w.f.work.count, 1, "\(action): visible tool refreshes stale evidence")
            w.f.finish()
            let check = try XCTUnwrap(ovFind(view, "driveHealth.check") as? NSButton)
            switch action {
            case "back": try press(try XCTUnwrap(ovFind(view, "driveHealth.back") as? NSButton))
            case "detach": w.window.select(.settings)
            default: w.window.close()
            }
            w.f.time += 21_601; w.f.health.wake()
            XCTAssertTrue(w.f.work.isEmpty, "\(action): hidden tool releases health demand")
            try press(check)
            XCTAssertTrue(w.f.work.isEmpty, "\(action): a late action from the detached tool cannot start a read")
        }
    }
    func testGalleryDoesNotDemandHealthUntilToolOpens() throws {
        let w = WindowFixture(); defer { w.cleanup() }; w.f.finish()
        w.window.select(.extensions)
        w.f.time += 21_601; w.f.health.wake()
        XCTAssertTrue(w.f.work.isEmpty, "Gallery alone has no health demand")
        let view = try openTool(w)
        XCTAssertEqual(w.f.work.count, 1, "Opening the tool is the first stale demand")
        let check = try XCTUnwrap(ovFind(view, "driveHealth.check") as? NSButton)
        XCTAssertEqual(check.title, "Checking…"); XCTAssertFalse(check.isEnabled)
    }
    func testToolBackControlAndTabLoopReturnToGallery() throws {
        let w = WindowFixture(); defer { w.cleanup() }; w.f.finish(); w.window.select(.extensions)
        let root = try XCTUnwrap(w.root)
        let first = try XCTUnwrap(ovFind(root, "extensions.healthReport.open") as? NSButton, "Mac Report is the first card (#572)")
        let entry = try XCTUnwrap(ovAll(root).first { $0.nextKeyView === first })
        let view = try openTool(w)
        XCTAssertNil(ovAll(root).first { ovShown($0) && $0.accessibilityIdentifier() == "extensions.gallery" }, "Tool replaces the gallery")
        let back = try XCTUnwrap(ovFind(view, "driveHealth.back") as? NSButton)
        let check = try XCTUnwrap(ovFind(view, "driveHealth.check") as? NSButton)
        XCTAssertEqual(back.title, "Extensions")
        XCTAssertTrue(entry.nextKeyView === back, "Sidebar Tab now enters the tool")
        XCTAssertTrue(back.nextKeyView === check, "Tab reaches Check now")
        XCTAssertTrue(check.nextKeyView?.accessibilityIdentifier().hasPrefix("sidebar.") == true, "Tool returns Tab to the sidebar")
        try press(back)
        XCTAssertNil(ovFind(root, "driveHealth.root"))
        XCTAssertNotNil(ovFind(root, "extensions.gallery"))
        XCTAssertTrue(entry.nextKeyView === first, "Back restores gallery Tab entry")
        XCTAssertTrue(w.f.work.isEmpty)
    }
    func testAlertPageOffersDefaultOffFailureRuleWithNoThreshold() throws {
        let w = WindowFixture(); defer { w.cleanup() }; try w.f.startAlerts(enabled: false); w.window.select(.alerts)
        let root = try XCTUnwrap(w.root)
        XCTAssertTrue(texts(root).contains("Drive reports a failure"), "Alerts includes the new rule")
        XCTAssertTrue(texts(root).contains("Only when the drive itself says Failing."), "Rule explains explicit failure only")
        let toggle = try XCTUnwrap(ovFind(root, "alerts.driveHealth.enabled") as? NSSwitch, "New rule has a toggle")
        XCTAssertEqual(toggle.state, .off, "Drive rule defaults OFF")
        XCTAssertNil(ovFind(root, "alerts.driveHealth.threshold"), "An enum status has no numeric threshold")
        toggle.state = .on
        let target = try XCTUnwrap(toggle.target as? NSObject), action = try XCTUnwrap(toggle.action)
        _ = target.perform(action, with: toggle)
        XCTAssertTrue(w.f.alerts.settings.driveHealth.enabled, "Real page toggle enables the real rule")
    }
}

import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBar

/// Offscreen window, memory-only history, deferred fake chooser and
/// writer confined to a fresh temporary directory. No real save panel or app launch.
final class CSVExportFixture {
    let source = ReportsPageTests.Fixture()
    var chooserNames: [String] = []
    var chooserWindows: [NSWindow] = []
    var completions: [(URL?) -> Void] = []
    var writes: [(Data, URL)] = []
    var failWrite = false
    let directory: URL
    let native: NSWindow
    var root: NSView!
    var page: ReportsPageController!
    var main: MainWindowController?
    var env: ReportsExportEnvironment {
        ReportsExportEnvironment(choose: { [unowned self] window, name, done in
            chooserWindows.append(window); chooserNames.append(name); completions.append(done)
        }, write: { [unowned self] data, url in
            writes.append((data, url))
            if failWrite { throw CocoaError(.fileWriteNoPermission) }
            // A test must never permit a write outside its own isolated directory.
            guard url.deletingLastPathComponent() == directory else { throw CocoaError(.fileWriteInvalidFileName) }
            try data.write(to: url, options: .atomic)
        })
    }
    var destination: URL { directory.appendingPathComponent("chosen.csv") }
    /// The sheet shown on the test window. Offscreen, AppKit sets the sheet's
    /// parent at once but may leave the parent's attachedSheet empty.
    var presentedSheet: NSWindow? {
        native.attachedSheet ?? NSApp.windows.first { $0.sheetParent === native && $0.isVisible }
    }
    init(history: ReportsHistory = ReportsPageTests.sample, composed: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("csv-263-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        native = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        native.isReleasedWhenClosed = false
        var saved = history
        if composed {
            // The real composition uses wall time. Keep synthetic history visible
            // in Today even when the calendar date of the test runner changes.
            source.date = Date()
            saved.points = history.points.enumerated().map { index, point in
                var p = point
                p.at = Calendar.current.startOfDay(for: source.date).addingTimeInterval(Double(index + 1))
                return p
            }
            saved.health = history.health.map { health in
                var h = health; h.day = Calendar.current.startOfDay(for: source.date); return h
            }
        }
        source.storage.data = try JSONEncoder().encode(saved)
        source.recorder.start()
        if composed {
            main = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in
                root = $0; native.contentView = $0; $0.setFrameSize(NSSize(width: 856, height: 640))
            }, showAndActivate: {}, hideWindow: {}), runtime: source.runtime, clock: { 0 }, deliverOnMain: { $0() },
                reportsExportEnvironment: env)
            main!.bindReports(source.recorder); main!.open(); main!.select(.reports)
            page = main!.reportsPage
        } else {
            page = ReportsPageController(recorder: { [unowned self] in source.recorder }, commands: { [unowned self] in source.owner },
                now: { [unowned self] in source.date }, calendar: ReportsPageTests.calendar,
                exportEnvironment: env)
            root = NSView(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
            native.contentView = root
            page.view.frame = root.bounds; page.view.autoresizingMask = [.width, .height]
            root.addSubview(page.view); page.attach()
        }
        root.layoutSubtreeIfNeeded()
    }
    func cleanup() {
        if let sheet = presentedSheet { native.endSheet(sheet); sheet.orderOut(nil) }
        page?.detach(); main?.shutdown(); source.cleanup(); native.close()
        try? FileManager.default.removeItem(at: directory)
    }
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    func find(_ id: String, in view: NSView? = nil) -> NSView? {
        all(view ?? root).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor }
    }
    func button(_ id: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton {
        try XCTUnwrap(find(id) as? NSButton, "Missing \(id) button", file: file, line: line)
    }
    func press(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(button.isEnabled, "Control must be enabled before pressing \(button.title)", file: file, line: line)
        let target = try XCTUnwrap(button.target as? NSObject, file: file, line: line)
        let action = try XCTUnwrap(button.action, file: file, line: line)
        _ = target.perform(action, with: button)
    }
    func request(file: StaticString = #filePath, line: UInt = #line) throws -> NSWindow {
        try press(button("reports.export", file: file, line: line), file: file, line: line)
        let sheet = try XCTUnwrap(presentedSheet, "Export must present a sheet attached to its window", file: file, line: line)
        XCTAssertTrue(sheet.sheetParent === native, file: file, line: line)
        return sheet
    }
    func sheetButton(_ title: String, sheet: NSWindow, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton {
        let content = try XCTUnwrap(sheet.contentView, file: file, line: line)
        return try XCTUnwrap(all(content).compactMap { $0 as? NSButton }.first { $0.title == title },
                             "Sheet needs \(title)", file: file, line: line)
    }
    func save(_ sheet: NSWindow, file: StaticString = #filePath, line: UInt = #line) throws {
        try press(sheetButton("Save…", sheet: sheet, file: file, line: line), file: file, line: line)
        XCTAssertEqual(chooserNames, ["Haris-reports.csv"], "Save chooser gets the generic filename", file: file, line: line)
        XCTAssertEqual(completions.count, 1, "Exactly one injected chooser, no native panel", file: file, line: line)
    }
    func completion(file: StaticString = #filePath, line: UInt = #line) throws -> (URL?) -> Void {
        try XCTUnwrap(completions.first, "Injected chooser must be pending", file: file, line: line)
    }
    var errorText: String? {
        let roots = [root, presentedSheet?.contentView].compactMap { $0 }
        return roots.flatMap(all).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "reports.export.error" && !$0.isHiddenOrHasHiddenAncestor }?.stringValue
    }
    func choose(_ period: ReportsPeriod) { page.view.onRequest(.period(period)) }
}

final class ReportsExportTests: XCTestCase {
    func testButtonIsInHeaderAfterPeriodAndTabExitsThroughExport() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let button = try f.button("reports.export")
        XCTAssertEqual(button.title, "Export CSV…")
        let period = try XCTUnwrap(f.find("reports.period"))
        let header = try XCTUnwrap(period.superview)
        XCTAssertTrue(f.all(header).contains { $0 === button }, "Export belongs to the Reports header")
        XCTAssertTrue(f.page.view.firstControl === period)
        let exit = NSButton(title: "Synthetic exit", target: nil, action: nil)
        f.page.view.exitKeyView = exit
        XCTAssertTrue(period.nextKeyView === button, "Tab goes period → Export")
        XCTAssertTrue(button.nextKeyView === exit, "Tab goes Export → page exit")
    }

    func testSheetCopyExplainsFixedScopeUnitsPrivacyAndTimezoneLimit() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let sheet = try f.request()
        let content = try XCTUnwrap(sheet.contentView)
        let labels = f.all(content).compactMap { ($0 as? NSTextField)?.stringValue }
        for text in ["Export Reports", "The selected period's readings, every 5 minutes", "Battery health, the last 30 days",
                     "Times in UTC, temperature in °C. An empty cell means the Mac gave no reading. No device names or process names."] {
            XCTAssertTrue(labels.contains(text), "Sheet copy: \(text)")
        }
        let help = (labels + f.all(content).compactMap(\.toolTip)).joined(separator: " ").lowercased()
        XCTAssertTrue(help.contains("time zone") || help.contains("timezone"), "Help discloses original time-zone history cannot be reconstructed")
        XCTAssertTrue(help.contains("not stored") || help.contains("cannot") || help.contains("can't"), "Help explains the stored time-zone limitation")
        _ = try f.sheetButton("Cancel", sheet: sheet); _ = try f.sheetButton("Save…", sheet: sheet)
        XCTAssertTrue(f.chooserNames.isEmpty, "Export first explains scope, Save opens chooser")
        XCTAssertTrue(f.writes.isEmpty)
    }

    func testDailyHealthOnlyScopeStillAllowsExport() throws {
        let f = try CSVExportFixture(history: ReportsHistory(health: ReportsPageTests.sample.health)); defer { f.cleanup() }
        let sheet = try f.request()
        let labels = f.all(try XCTUnwrap(sheet.contentView)).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("Battery health only, the last 30 days"))
        XCTAssertFalse(labels.contains("The selected period's readings, every 5 minutes"))
        XCTAssertFalse(labels.contains("Battery health, the last 30 days"), "Use only the daily-only scope line")
        try f.save(sheet); try f.completion()(f.destination)
        let rows = try CSVTestReader.records(try XCTUnwrap(f.writes.first?.0))
        XCTAssertEqual(rows.map { $0["row_kind"] }, ["daily_health", "daily_health"])
    }

    func testBothIncludedDatasetsEmptyDisablesExportAndExplainsWhy() throws {
        let cases: [(ReportsHistory, String)] = [
            (ReportsHistory(), "Nothing recorded yet"),
            (ReportsHistory(points: [ReportsPageTests.point(ReportsPageTests.at(17, 12))]), "No readings in this period")
        ]
        for (history, reason) in cases {
            let f = try CSVExportFixture(history: history); defer { f.cleanup() }
            let button = f.find("reports.export") as? NSButton
            XCTAssertNotNil(button, "Missing reports.export button")
            XCTAssertEqual(button?.isEnabled, false, "No included data means no export")
            XCTAssertEqual(button?.toolTip, reason, "The disabled button says why")
            XCTAssertTrue(f.completions.isEmpty); XCTAssertTrue(f.writes.isEmpty)
        }
    }

    func testSheetCancelWritesNothingAndShowsNothing() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let history = f.source.recorder.history, bytes = f.source.storage.data
        let sheet = try f.request()
        try f.press(f.sheetButton("Cancel", sheet: sheet))
        XCTAssertNil(f.presentedSheet); XCTAssertNil(f.errorText)
        XCTAssertTrue(f.completions.isEmpty); XCTAssertTrue(f.writes.isEmpty)
        XCTAssertEqual(f.source.recorder.history, history); XCTAssertEqual(f.source.storage.data, bytes)
    }

    func testChooserCancelWritesNothingAndShowsNothing() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let sheet = try f.request(); try f.save(sheet); try f.completion()(nil)
        XCTAssertTrue(f.writes.isEmpty); XCTAssertNil(f.errorText)
        XCTAssertNil(f.presentedSheet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.path))
    }

    func testWriteFailureIsVisiblePreservesHistoryAndExistingDestination() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let original = Data("synthetic existing destination".utf8)
        try original.write(to: f.destination)
        let history = f.source.recorder.history, bytes = f.source.storage.data
        f.failWrite = true
        let sheet = try f.request(); try f.save(sheet); try f.completion()(f.destination)
        XCTAssertEqual(f.writes.count, 1)
        XCTAssertEqual(f.errorText, "Couldn't save the file. Try another folder.")
        XCTAssertEqual(f.source.recorder.history, history); XCTAssertEqual(f.source.storage.data, bytes)
        XCTAssertEqual(try Data(contentsOf: f.destination), original)
    }

    func testSuccessWritesOnceToChosenURLAndDoesNotMutateHistory() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let history = f.source.recorder.history, bytes = f.source.storage.data
        let sheet = try f.request(); try f.save(sheet)
        let done = try f.completion(); done(f.destination); done(f.destination)
        XCTAssertEqual(f.writes.count, 1, "Duplicate chooser completion must not write twice")
        XCTAssertEqual(f.writes.first?.1, f.destination)
        let saved = try Data(contentsOf: f.destination)
        XCTAssertEqual(saved, f.writes.first?.0)
        XCTAssertEqual(try CSVTestReader.records(saved).count, 6, "Four Today points and two independent health rows")
        XCTAssertEqual(f.source.recorder.history, history); XCTAssertEqual(f.source.storage.data, bytes)
        XCTAssertNil(f.errorText); XCTAssertNil(f.presentedSheet)
    }

    func testSnapshotIsCapturedOnExportNotOnSaveOrChooserCompletion() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let sheet = try f.request()
        // Change both history and selected period while the explanation is open.
        try f.source.recorder.clear(); f.choose(.yesterday)
        try f.save(sheet); try f.completion()(f.destination)
        let rows = try CSVTestReader.records(try XCTUnwrap(f.writes.first?.0))
        XCTAssertEqual(rows.filter { $0["row_kind"] == "point" }.compactMap { CSVTestReader.instant($0["timestamp_utc"]) },
                       ReportsPageTests.sample.points.suffix(4).map(\.at), "Export request freezes the original Today selection")
        XCTAssertEqual(rows.filter { $0["row_kind"] == "daily_health" }.count, 2)
        XCTAssertTrue(f.source.recorder.history.points.isEmpty)
    }

    func testDetachAndReattachRejectOldChooserWithoutRevivingError() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let sheet = try f.request(); try f.save(sheet)
        f.page.detach(); f.page.attach(); f.failWrite = true
        try f.completion()(f.destination)
        XCTAssertTrue(f.writes.isEmpty, "An old page generation cannot save after reattach")
        XCTAssertNil(f.errorText); XCTAssertNil(f.presentedSheet)
    }

    func testDetachWhileSheetOpenCannotReviveChooser() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        let sheet = try f.request(), save = try f.sheetButton("Save…", sheet: sheet)
        f.page.detach()
        if let action = save.action { _ = save.target?.perform(action, with: save) }
        XCTAssertTrue(f.completions.isEmpty); XCTAssertTrue(f.writes.isEmpty)
        XCTAssertNil(f.errorText); XCTAssertNil(f.presentedSheet)
    }

    func testComposedWindowCloseRejectsLateChooserAfterReopen() throws {
        let f = try CSVExportFixture(composed: true); defer { f.cleanup() }
        let sheet = try f.request(); try f.save(sheet)
        f.main!.close(); f.main!.open(); f.failWrite = true
        try f.completion()(f.destination)
        XCTAssertTrue(f.writes.isEmpty, "Closing the window invalidates pending export even after reopen")
        XCTAssertNil(f.errorText); XCTAssertNil(f.presentedSheet)
    }

    func testComposedWindowExportsThroughInjectedEffects() throws {
        let f = try CSVExportFixture(composed: true); defer { f.cleanup() }
        let sheet = try f.request()
        try f.save(sheet); try f.completion()(f.destination)
        XCTAssertEqual(f.writes.count, 1, "The composed window exports")
        let data = try XCTUnwrap(f.writes.first?.0)
        XCTAssertFalse(data.isEmpty)
        XCTAssertNil(f.errorText)
    }

    func testNewerReadableHistoryExportsVisibleDataWithoutChangingHistory() throws {
        var newer = ReportsPageTests.sample; newer.version = ReportsHistory.currentVersion + 1
        let f = try CSVExportFixture(history: newer); defer { f.cleanup() }
        XCTAssertTrue(f.source.recorder.readOnly)
        let bytes = f.source.storage.data
        let sheet = try f.request(); try f.save(sheet); try f.completion()(f.destination)
        let exported = try XCTUnwrap(f.writes.first?.0)
        XCTAssertEqual(try CSVTestReader.records(exported).count, 6)
        XCTAssertEqual(f.source.storage.data, bytes)
    }

    func testUnreadableHistoryHasNoFictitiousExportAndKeepsWarning() throws {
        let f = ReportsPageTests.Fixture(); defer { f.cleanup() }
        f.storage.data = Data("synthetic unreadable history".utf8); f.recorder.start()
        let page = f.show()
        XCTAssertTrue(f.recorder.loadFailed)
        XCTAssertEqual(page.model?.note, "Couldn't read the saved history on this Mac. Clear Reports History in Settings to start again.")
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let button = try XCTUnwrap(all(page.view).first { $0.accessibilityIdentifier() == "reports.export" } as? NSButton, "Unreadable history still shows disabled Export")
        XCTAssertFalse(button.isEnabled)
    }

    func testUnsavedHistoryCanExportWithoutLosingSaveWarning() throws {
        let f = try CSVExportFixture(); defer { f.cleanup() }
        f.source.storage.failSave = true; f.source.read(cpu: 52); f.source.fire()
        let warning = "Couldn't save the history on this Mac. What's shown is kept until Haris quits."
        XCTAssertEqual(f.page.model?.note, warning)
        let sheet = try f.request(); try f.save(sheet); try f.completion()(f.destination)
        let rows = try CSVTestReader.records(try XCTUnwrap(f.writes.first?.0))
        XCTAssertEqual(rows.filter { $0["row_kind"] == "point" }.count, 5)
        XCTAssertEqual(f.page.model?.note, warning)
        XCTAssertTrue(f.source.recorder.saveFailed)
    }

    func testHeaderDoesNotClipOrOverlapAtAllRequiredWindowSizes() throws {
        let f = try CSVExportFixture(composed: true); defer { f.cleanup() }
        for size in [NSSize(width: 756, height: 620), NSSize(width: 856, height: 640),
                     NSSize(width: 1200, height: 620), NSSize(width: 1800, height: 1200)] {
            f.native.setContentSize(size)
            f.root.setFrameSize(size) // Size the window root, never just the page.
            f.root.layoutSubtreeIfNeeded()
            let page = try XCTUnwrap(f.main?.reportsPage?.view)
            XCTAssertGreaterThan(page.bounds.width, 400, "Non-vacuous page width at \(size)")
            XCTAssertGreaterThan(page.bounds.height, 400, "Non-vacuous page height at \(size)")
            let ids = ["reports.header.title", "reports.header.subtitle", "reports.period", "reports.export"]
            let controls = ids.compactMap { f.find($0) }
            for id in ids { XCTAssertNotNil(f.find(id), "Header control \(id) at \(size)") }
            guard controls.count == ids.count else { continue }
            let rects = controls.map { page.convert($0.bounds, from: $0) }
            for (view, rect) in zip(controls, rects) {
                XCTAssertGreaterThan(rect.width, 0); XCTAssertGreaterThan(rect.height, 0)
                XCTAssertTrue(page.bounds.insetBy(dx: -1, dy: -1).contains(rect), "Header control fits page at \(size): \(view.accessibilityIdentifier())")
                XCTAssertGreaterThanOrEqual(rect.width + 1, view.fittingSize.width, "Header text/control not clipped at \(size): \(view.accessibilityIdentifier())")
                XCTAssertGreaterThanOrEqual(rect.height + 1, view.fittingSize.height, "Header height fits at \(size)")
                if let label = view as? NSTextField {
                    if label.cell?.wraps == true {
                        let needed = label.attributedStringValue.boundingRect(with: NSSize(width: label.bounds.width, height: 1000),
                            options: [.usesLineFragmentOrigin, .usesFontLeading]).height
                        XCTAssertGreaterThanOrEqual(label.bounds.height + 1, needed, "Wrapped header text fits at \(size)")
                    } else {
                        XCTAssertGreaterThanOrEqual(label.bounds.width + 1, label.attributedStringValue.size().width,
                            "Full header text is visible at \(size), never ellipsized")
                    }
                }
            }
            for i in rects.indices { for j in rects.indices where j > i {
                XCTAssertFalse(rects[i].intersects(rects[j]), "Header controls \(i)/\(j) do not overlap at \(size)")
            } }
            XCTAssertGreaterThanOrEqual(rects[3].minX, rects[2].maxX, "Export is right of period at \(size)")
        }
    }
}

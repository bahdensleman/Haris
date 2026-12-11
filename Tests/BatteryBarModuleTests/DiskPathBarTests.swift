import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
@testable import BatteryBar

/// Issue #445 (B3): the path bar above the Disk page's columns. Identifiers: disk.path (the bar),
/// disk.path.back, disk.path.crumb.<level> (0 is the scanned scope) and disk.path.more (the "…" menu).
/// The file system is synthetic (`DiskFakeListing`); nothing real is read.
final class DiskPathBarTests: XCTestCase {
    /// /Home holds a chain of folders, each with the next folder and one file.
    private static let chain = ["Library", "Application Support", "Relocated Items", "Configuration", "private",
                                "Developer Tools Archive", "Shared Workspace Folders", "Long Project Name Here",
                                "Deepest Folder Of All"]

    private final class Fixture {
        let listing = DiskFakeListing()
        var ticks: [() -> Void] = []
        lazy var environment = DiskEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
            chooseFolder: { nil }, volumeUsage: { _ in nil },
            startTicker: { [unowned self] _, tick in ticks.append(tick); return {} },
            observeUnmount: { _ in {} }, inBackground: { $0() }, onMain: { $0() }, startTimer: { _, _ in {} })
        lazy var controller = DiskController(environment: environment)
        var window: MainWindowController?
        var root: NSView?

        init(withWindow: Bool = false) {
            listing.root("/Home")
            var path = "/Home"
            listing.folder(path, [listing.dir(DiskPathBarTests.chain[0]), listing.file("notes", 500_000)])
            for (index, name) in DiskPathBarTests.chain.enumerated() {
                path += "/" + name
                let next = index + 1 < DiskPathBarTests.chain.count ? [listing.dir(DiskPathBarTests.chain[index + 1])] : []
                listing.folder(path, next + [listing.file("file \(index + 1)", 100_000)])
            }
            if withWindow {
                let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
                window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { self.root = $0 },
                    showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                    diskEnvironment: { [unowned self] in environment })
            } else {
                controller.attach()
            }
        }
        var pageView: NSView { root ?? controller.view }
        /// The page's controller: the window's own when there is a window.
        var disk: DiskController { window?.diskPage ?? controller }
        func cleanup() { controller.shutdown(); window?.shutdown() }
    }

    // MARK: - Helpers

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find<T: NSView>(_ f: Fixture, _ id: String, as type: T.Type = T.self,
                                 file: StaticString = #filePath, line: UInt = #line) -> T? {
        let found = descendants(f.pageView).first { $0.accessibilityIdentifier() == id } as? T
        if found == nil { XCTFail("Missing \(T.self) \(id)", file: file, line: line) }
        return found
    }
    private func fire(_ control: NSControl?, file: StaticString = #filePath, line: UInt = #line) {
        guard let control, let action = control.action, let target = control.target as? NSObject else {
            return XCTFail("Control has no action", file: file, line: line)
        }
        _ = target.perform(action, with: control)
    }
    private func layout(_ f: Fixture, width: CGFloat) {
        f.pageView.frame = NSRect(x: 0, y: 0, width: width, height: 620)
        f.pageView.layoutSubtreeIfNeeded()
    }
    private func scan(_ f: Fixture, width: CGFloat = 856) {
        guard let popup = find(f, "disk.scope", as: NSPopUpButton.self) else { return }
        popup.selectItem(withTitle: "Home Folder")
        fire(popup)
        fire(find(f, "disk.scan", as: NSButton.self))
        XCTAssertTrue(f.disk.scan?.wait(timeout: 5) ?? false)
        f.ticks.last?()
        layout(f, width: width)
    }
    private func select(_ f: Fixture, column: Int, row name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let table = find(f, "disk.column.\(column)", as: DiskTable.self, file: file, line: line) else { return }
        guard let index = table.rows.firstIndex(where: { $0.name == name }) else {
            return XCTFail("No row \(name) in column \(column)", file: file, line: line)
        }
        table.selectRowIndexes([index], byExtendingSelection: false)
    }
    /// Opens the first `depth` folders of the chain, one column at a time.
    private func open(_ f: Fixture, _ depth: Int, width: CGFloat = 856) {
        for level in 0..<depth { select(f, column: level, row: Self.chain[level]) }
        layout(f, width: width)
    }
    private func bar(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        find(f, "disk.path", file: file, line: line)
    }
    /// The bar's own buttons and labels, not the parts a button draws itself with.
    private func parts(_ bar: NSView) -> [NSView] {
        func inButton(_ view: NSView) -> Bool {
            var next = view.superview
            while let current = next, current !== bar { if current is NSButton { return true }; next = current.superview }
            return false
        }
        return descendants(bar).filter { ($0 is NSButton || $0 is NSTextField) && !inButton($0) && !$0.isHiddenOrHasHiddenAncestor }
    }
    /// The bar's names, separators and "…", left to right, as shown.
    private func tokens(_ f: Fixture) -> [String] {
        guard let bar = bar(f) else { return [] }
        return parts(bar).filter { $0.accessibilityIdentifier() != "disk.path.back" }
            .compactMap { view -> (CGFloat, String)? in
                let x = view.convert(view.bounds, to: bar).minX
                if let button = view as? NSButton { return (x, button.title) }
                if let label = view as? NSTextField { return (x, label.stringValue) }
                return nil
            }
            .sorted { $0.0 < $1.0 }.map(\.1)
    }
    private func crumbs(_ f: Fixture) -> [DiskCrumbButton] {
        guard let bar = bar(f) else { return [] }
        return descendants(bar).compactMap { $0 as? DiskCrumbButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
            .sorted { $0.convert($0.bounds, to: bar).minX < $1.convert($1.bounds, to: bar).minX }
    }
    private func expected(_ depth: Int) -> [String] {
        (["Home Folder"] + Self.chain.prefix(depth)).flatMap { [$0, "›"] }.dropLast()
    }
    private func selectedName(_ f: Fixture, column: Int) -> String? {
        guard let table = find(f, "disk.column.\(column)", as: DiskTable.self), table.selectedRow >= 0 else { return nil }
        return table.rows[table.selectedRow].name
    }
    private func has(_ f: Fixture, _ id: String) -> Bool { descendants(f.pageView).contains { $0.accessibilityIdentifier() == id } }

    // MARK: - Criterion 1: the scope, then every open folder

    func testTheBarShowsTheScopeThenEachOpenFolder() {
        let f = Fixture(); defer { f.cleanup() }
        scan(f)
        XCTAssertEqual(tokens(f), ["Home Folder"])
        XCTAssertEqual(crumbs(f).map(\.isCurrent), [true], "the scope is current before any folder opens")
        XCTAssertEqual(crumbs(f).first?.symbol, "house")
        open(f, 2)
        XCTAssertEqual(tokens(f), expected(2))
        XCTAssertEqual(crumbs(f).map(\.isCurrent), [false, false, true], "only the deepest folder is current")
        XCTAssertEqual(crumbs(f).map(\.symbol), ["house", "folder", "folder"])
        XCTAssertTrue(crumbs(f).allSatisfy { $0.image != nil }, "every name has its icon")
        select(f, column: 2, row: "file 2")
        layout(f, width: 856)
        XCTAssertEqual(tokens(f), expected(2), "a selected file is not a folder in the path")
        select(f, column: 0, row: "notes")
        layout(f, width: 856)
        XCTAssertEqual(tokens(f), ["Home Folder"], "leaving the folders empties the path")
    }

    // MARK: - Criterion 2: a name brings the columns back to its folder

    func testClickingANameGoesBackToThatFolder() {
        let f = Fixture(); defer { f.cleanup() }
        scan(f, width: 756)
        open(f, 4, width: 756)
        let target = crumbs(f).first { $0.title == "Application Support" }
        XCTAssertNotNil(target, "the folder is shown at 756 pt")
        fire(target)
        layout(f, width: 756)
        XCTAssertEqual(tokens(f), expected(2))
        XCTAssertEqual(selectedName(f, column: 1), "Application Support", "the folder stays selected in its column")
        XCTAssertTrue(has(f, "disk.column.2"), "its own column stays")
        XCTAssertNil(selectedName(f, column: 2), "with nothing selected inside")
        XCTAssertFalse(has(f, "disk.column.3"), "deeper columns close")
        guard let scroll = find(f, "disk.columns", as: NSScrollView.self), let last = find(f, "disk.column.2")?.enclosingScrollView,
              let document = scroll.documentView else { return XCTFail("the columns' scroll view") }
        let frame = last.convert(last.bounds, to: document)
        XCTAssertTrue(scroll.contentView.bounds.intersects(frame), "the last column is in view: \(scroll.contentView.bounds) \(frame)")
        fire(crumbs(f).first)
        layout(f, width: 756)
        XCTAssertEqual(tokens(f), ["Home Folder"])
        XCTAssertNil(selectedName(f, column: 0), "the scope's name clears the selection")
        XCTAssertFalse(has(f, "disk.column.1"))
    }

    // MARK: - Criterion 3: back goes up one folder

    func testBackGoesUpOneFolderAndStopsAtTheScope() {
        let f = Fixture(); defer { f.cleanup() }
        scan(f)
        let back = find(f, "disk.path.back", as: NSButton.self)
        XCTAssertEqual(back?.isEnabled, false, "nothing to go back to at the scope")
        open(f, 3)
        XCTAssertEqual(back?.isEnabled, true)
        fire(back)
        layout(f, width: 856)
        XCTAssertEqual(tokens(f), expected(2))
        XCTAssertFalse(has(f, "disk.column.3"))
        fire(back); fire(back)
        layout(f, width: 856)
        XCTAssertEqual(tokens(f), ["Home Folder"])
        XCTAssertEqual(back?.isEnabled, false)
    }

    // MARK: - Criterion 4: a long path folds its middle into "…"

    func testALongPathFoldsTheMiddleIntoAMenu() {
        for width in [756, 856, 1096] as [CGFloat] {
            let f = Fixture(); defer { f.cleanup() }
            scan(f, width: width)
            open(f, Self.chain.count, width: width)
            let tag = "\(width)"
            let shown = tokens(f)
            XCTAssertEqual(shown.first, "Home Folder", "\(tag) keeps the scope")
            XCTAssertEqual(shown.last, Self.chain.last, "\(tag) keeps the deepest folder")
            XCTAssertEqual(shown.filter { $0 == "…" }.count, 1, "\(tag) folds the middle: \(shown)")
            guard let bar = bar(f), let more = find(f, "disk.path.more", as: NSButton.self) else { continue }
            let moreText = NSAttributedString(string: "…", attributes: [.font: more.font as Any]).size().width
            XCTAssertGreaterThanOrEqual(more.frame.width, ceil(moreText), "\(tag) the … is not cut off")
            // Everything shown fits in the bar, apart, at its own size.
            let parts = parts(bar).map { $0.convert($0.bounds, to: bar) }.sorted { $0.minX < $1.minX }
            for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX + 0.5, "\(tag) overlap \(a) \(b)") }
            XCTAssertLessThanOrEqual(parts.last?.maxX ?? .infinity, bar.bounds.width + 0.5, "\(tag) inside the bar")
            for crumb in crumbs(f) {
                XCTAssertGreaterThanOrEqual(crumb.frame.width, crumb.fittingSize.width - 0.5, "\(tag) \(crumb.title) cut off")
                let text = NSAttributedString(string: crumb.title, attributes: [.font: crumb.font as Any]).size().width
                XCTAssertGreaterThanOrEqual(crumb.frame.width, ceil(text) + (crumb.image?.size.width ?? 0), "\(tag) \(crumb.title) has room")
            }
            // The menu holds the folded names in order; together with the shown ones they are the whole path.
            let folded = more.menu?.items.map(\.title) ?? []
            let names = shown.filter { $0 != "›" }
            XCTAssertEqual(names.prefix(1) + folded + names.dropFirst(2), ["Home Folder"] + Self.chain, "\(tag) \(names) \(folded)")
            XCTAssertFalse(folded.isEmpty, "\(tag)")
            // Choosing a folded name goes to that folder.
            if let item = more.menu?.items.first, let action = item.action, let target = item.target as? NSObject {
                _ = target.perform(action, with: item)
                layout(f, width: width)
                XCTAssertEqual(tokens(f).filter { $0 != "›" }.last, item.title, "\(tag) the menu goes to \(item.title)")
            } else {
                XCTFail("\(tag) the folded names can be chosen")
            }
        }
    }

    func testAShortPathShowsNoEllipsis() {
        let f = Fixture(); defer { f.cleanup() }
        scan(f, width: 756)
        open(f, 2, width: 756)
        XCTAssertEqual(tokens(f), expected(2))
        XCTAssertFalse(find(f, "disk.path.more").map { !$0.isHiddenOrHasHiddenAncestor } ?? true)
    }

    // MARK: - Criterion 5: only in Columns with a result, and reachable with Tab

    func testTheBarShowsOnlyInColumnsWithAResult() {
        let f = Fixture(); defer { f.cleanup() }
        layout(f, width: 856)
        XCTAssertTrue(bar(f)?.isHiddenOrHasHiddenAncestor ?? false, "no result, no bar")
        scan(f)
        XCTAssertFalse(bar(f)?.isHiddenOrHasHiddenAncestor ?? true, "a result shows the bar")
        guard let mode = find(f, "disk.mode", as: NSSegmentedControl.self) else { return }
        mode.selectedSegment = 1
        fire(mode)
        XCTAssertTrue(bar(f)?.isHiddenOrHasHiddenAncestor ?? false, "Largest Files has no columns, so no bar")
        mode.selectedSegment = 0
        fire(mode)
        XCTAssertFalse(bar(f)?.isHiddenOrHasHiddenAncestor ?? true)
    }

    func testTheBarsControlsAreReachableWithTab() {
        let f = Fixture(withWindow: true); defer { f.cleanup() }
        f.window?.open()
        f.window?.select(.disk)
        scan(f)
        open(f, Self.chain.count)
        f.pageView.layoutSubtreeIfNeeded()
        XCTAssertFalse(bar(f)?.isHiddenOrHasHiddenAncestor ?? true)
        XCTAssertFalse(find(f, "disk.path.more")?.isHiddenOrHasHiddenAncestor ?? true, "the … is shown, so Tab must reach it")
        assertLabelledAndReachableWithTab(f.pageView, page: "disk", minimum: 13)
    }

    // MARK: - Review r1

    /// A name chosen from the keyboard keeps its place: the button that had focus stays in the bar.
    func testChoosingANameKeepsItsButton() {
        let f = Fixture(); defer { f.cleanup() }
        scan(f)
        open(f, 3)
        let before = crumbs(f)
        fire(before[safe: 1])
        layout(f, width: 856)
        let after = crumbs(f)
        XCTAssertEqual(tokens(f), expected(1))
        XCTAssertTrue(after.count == 2 && after[0] === before[0] && after[1] === before[1],
                      "the scope and the chosen name are the same buttons, so keyboard focus stays on them")
        XCTAssertTrue(before[safe: 1]?.superview === bar(f), "still in the bar")
        open(f, 3)
        XCTAssertTrue(crumbs(f).prefix(2).elementsEqual(before.prefix(2), by: ===), "opening deeper reuses them too")
    }

    /// Too long to fit even folded: the scope and the current folder share the room, neither vanishes.
    func testTooLongNamesShareTheRoom() {
        let long = String(repeating: "Very Long Folder Name ", count: 4)
        for path in [[DiskCrumb(name: long, symbol: "folder"), DiskCrumb(name: long + "B", symbol: "folder")],
                     [DiskCrumb(name: long, symbol: "folder"), DiskCrumb(name: "A", symbol: "folder"),
                      DiskCrumb(name: "B", symbol: "folder"), DiskCrumb(name: long + "C", symbol: "folder")]] {
            let bar = DiskPathBar()
            bar.frame = NSRect(x: 0, y: 0, width: 420, height: 26)
            bar.show(path)
            bar.layout()
            let shown = bar.crumbs.filter { !$0.isHidden }
            let tag = "\(path.count) names"
            XCTAssertEqual(shown.first?.title, long, tag)
            XCTAssertEqual(shown.last?.title, long + (path.count == 2 ? "B" : "C"), tag)
            for crumb in [shown.first, shown.last].compactMap({ $0 }) {
                XCTAssertGreaterThanOrEqual(crumb.frame.width, 60, "\(tag) \(crumb.title.prefix(6)) stays readable")
                XCTAssertLessThanOrEqual(crumb.frame.maxX, bar.bounds.width + 0.5, "\(tag) inside the bar")
            }
            let frames = bar.subviews.filter { !$0.isHidden }.map(\.frame).sorted { $0.minX < $1.minX }
            for (a, b) in zip(frames, frames.dropFirst()) { XCTAssertLessThanOrEqual(a.maxX, b.minX + 0.5, "\(tag) overlap \(a) \(b)") }
            XCTAssertGreaterThanOrEqual(shown.last?.frame.width ?? 0, (shown.first?.frame.width ?? 0) - 0.5,
                                        "\(tag) the current folder gets at least the scope's room")
        }
    }

    /// A short scope keeps its whole name; the long current folder takes the rest of the bar.
    func testAShortScopeKeepsItsNameBesideALongFolder() {
        let long = String(repeating: "Very Long Folder Name ", count: 4)
        let bar = DiskPathBar()
        bar.frame = NSRect(x: 0, y: 0, width: 420, height: 26)
        bar.show([DiskCrumb(name: "Home Folder", symbol: "house"), DiskCrumb(name: long, symbol: "folder")])
        bar.layout()
        guard bar.crumbs.count == 2 else { return XCTFail("two names") }
        let scope = bar.crumbs[0], current = bar.crumbs[1]
        XCTAssertGreaterThanOrEqual(scope.frame.width, scope.fittingSize.width - 0.5, "the scope is not shortened")
        XCTAssertEqual(current.frame.maxX, bar.bounds.width, accuracy: 1, "the current folder uses the rest")
        XCTAssertLessThan(current.frame.width, current.fittingSize.width, "and is shortened to fit")
        // The other way round: a long scope gives way to a short current folder.
        bar.show([DiskCrumb(name: long, symbol: "folder"), DiskCrumb(name: "Downloads", symbol: "folder")])
        bar.layout()
        XCTAssertGreaterThanOrEqual(bar.crumbs[1].frame.width, bar.crumbs[1].fittingSize.width - 0.5, "the short folder is whole")
        XCTAssertLessThanOrEqual(bar.crumbs[1].frame.maxX, bar.bounds.width + 0.5, "inside the bar")
        XCTAssertLessThan(bar.crumbs[0].frame.width, bar.crumbs[0].fittingSize.width, "the long scope is shortened")
    }

    /// A folder that can't be read opens no column, so it isn't a step in the path; a new scan starts over.
    func testAnUnreadableFolderIsNotInThePathAndANewScanStartsOver() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home", [f.listing.dir(Self.chain[0]), f.listing.file("notes", 500_000), f.listing.dir("locked")])
        f.listing.fail("/Home/locked", .denied)
        scan(f)
        select(f, column: 0, row: "locked")
        layout(f, width: 856)
        XCTAssertEqual(tokens(f), ["Home Folder"])
        open(f, 2)
        XCTAssertEqual(tokens(f), expected(2))
        scan(f)
        XCTAssertEqual(tokens(f), ["Home Folder"], "a new scan starts from the scope")
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

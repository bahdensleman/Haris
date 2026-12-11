import XCTest
import AppKit
@testable import BatteryBar

/// Issue #448 (B4): the Apps page's leftovers and files boxes. Rendering is offscreen
/// with synthetic rows; nothing on disk is read.
final class AppsBoxesTests: XCTestCase {
    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    private func find<T: NSView>(_ view: NSView, _ id: String, as type: T.Type = T.self) throws -> T {
        try XCTUnwrap(all(view).first { $0.accessibilityIdentifier() == id } as? T, id)
    }
    private func texts(_ view: NSView) -> [String] {
        all(view).compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
    }
    private func page(width: CGFloat = 756) -> (AppsView, AppsPageModel) {
        var model = AppsPageModel()
        model.leftovers = [
            AppsLeftoverRow(id: "com.microsoft.excel", name: "Microsoft Excel", detail: "Settings · 1 item", size: "49 KB"),
            AppsLeftoverRow(id: "com.spotify.client", name: "Spotify", detail: "Cache, settings and app data · 3 items", size: "1 GB",
                            ticked: true)]
        model.selectedLeftover = "com.spotify.client"
        model.filesTitle = "Left by Spotify"
        model.files = [
            AppsFileRow(path: "/Home/Library/Caches/com.spotify.client", shownPath: "~/Library/Caches/com.spotify.client",
                        size: "900 MB", kind: .temporary),
            AppsFileRow(path: "/Home/Library/HTTPStorages/com.spotify.client", shownPath: "~/Library/HTTPStorages/com.spotify.client",
                        size: "238 KB", kind: .web),
            AppsFileRow(path: "/Home/Library/Containers/com.spotify.client", shownPath: "~/Library/Containers/com.spotify.client",
                        size: "100 MB", kind: .data),
            AppsFileRow(path: "/Home/Library/Preferences/com.spotify.client.plist", shownPath: "~/Library/Preferences/com.spotify.client.plist",
                        size: "2 KB", kind: .settings)]
        let view = AppsView()
        view.frame = NSRect(x: 0, y: 0, width: width, height: 620)
        view.render(model)
        view.layoutSubtreeIfNeeded()
        return (view, model)
    }
    private func cell(_ view: NSView, _ id: String, _ row: Int) throws -> NSView {
        let table = try find(view, id, as: NSTableView.self)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true), "\(id) row \(row)")
        cell.layoutSubtreeIfNeeded()
        return cell
    }

    // MARK: - Readable names and file kinds

    func testLeftoverNamesAreReadableAndSayWhenTheyAreAGuess() {
        let cases: [(String, String, Bool)] = [
            ("com.microsoft.excel", "Microsoft Excel", true), ("com.spotify.client", "Spotify", true),
            ("com.figma.desktop", "Figma", true), ("com.juicy.juicy", "Juicy", true), ("com.getdropbox.dropbox", "Dropbox", true),
            ("org.sparkle-project.sparkle.launcher", "Sparkle", false), ("com.example.tool2", "Example Tool2", false),
            ("io.foo.bar.baz", "Foo Baz", false), ("com.ab.cd", "Ab Cd", false), ("com.foo._", "Foo", false), ("com._.-", "com._.-", false)]
        for (id, name, sure) in cases {
            let made = AppsText.leftoverName(id)
            XCTAssertEqual(made.name, name, id)
            XCTAssertEqual(made.sure, sure, id)
        }
    }

    func testEachFileIsKnownByTheFolderItSitsIn() {
        let home = "/Home/Library/"
        let cases: [(String, AppsFileKind)] = [
            ("Caches/com.a.b", .temporary), ("Logs/com.a.b", .temporary), ("Saved Application State/com.a.b.savedState", .temporary),
            ("HTTPStorages/com.a.b", .web), ("WebKit/com.a.b", .web), ("HTTPStorages/com.a.b.binarycookies", .web),
            ("Preferences/com.a.b.plist", .settings),
            ("Application Support/com.a.b", .data), ("Containers/com.a.b", .data), ("Group Containers/T.com.a.b", .data),
            ("Application Scripts/com.a.b", .data)]
        for (path, kind) in cases { XCTAssertEqual(AppsFileKind.of(home + path), kind, path) }
        // Review r1: a home folder inside a Library (a sandboxed home) still reads the file's own folder.
        XCTAssertEqual(AppsFileKind.of("/Users/a/Library/Containers/app/Data/Library/Caches/com.a.b"), .temporary)
        XCTAssertEqual(AppsFileKind.allCases.map(\.title), ["Temporary files", "Web data", "Settings", "App data"])
        XCTAssertEqual(AppsFileKind.allCases.map(\.detail),
                       ["Rebuilt when needed", "Sign-ins and cookies", "Your choices in the app", "Saved documents and data"])
        XCTAssertEqual(AppsFileKind.allCases.map(\.badge), ["Safe to remove", "May sign you out", "Resets the app", "Deletes saved data"])
    }

    // MARK: - Criterion 1: the leftovers box

    func testTheLeftoversBoxExplainsAndShowsReadableRows() throws {
        let (view, _) = page()
        XCTAssertEqual(try find(view, "apps.leftovers.title", as: NSTextField.self).stringValue, "Leftovers from removed apps")
        XCTAssertEqual(try find(view, "apps.leftovers.subtitle", as: NSTextField.self).stringValue,
                       "These apps aren't on your Mac anymore. Tick what you want to remove.")
        XCTAssertEqual(try find(view, "apps.leftovers.footer", as: NSTextField.self).stringValue,
                       "Files used by tools still on your Mac aren't listed.")
        let first = try cell(view, "apps.leftovers", 0)
        XCTAssertEqual(texts(first), ["Microsoft Excel", "Settings · 1 item", "49 KB"])
        XCTAssertTrue(all(first).contains { $0 is NSImageView }, "each row has an icon")
        let tick = try find(first, "apps.leftovers.tick.0", as: NSButton.self)
        XCTAssertEqual(tick.state, .off, "nothing is ticked unless the owner ticks it")
        XCTAssertEqual(try find(try cell(view, "apps.leftovers", 1), "apps.leftovers.tick.1", as: NSButton.self).state, .on)
    }

    func testTickingAsksTheController() throws {
        let (view, _) = page()
        var requests: [AppsPageRequest] = []
        view.onRequest = { requests.append($0) }
        let tick = try find(try cell(view, "apps.leftovers", 0), "apps.leftovers.tick.0", as: NSButton.self)
        tick.state = .on
        _ = (tick.target as? NSObject)?.perform(tick.action, with: tick)
        XCTAssertEqual(requests, [.tickLeftover("com.microsoft.excel", true)])
    }

    // MARK: - Criterion 3: the files box

    func testFilesShowTheirKindWithABadgeAndThePathOnHover() throws {
        let (view, model) = page()
        XCTAssertEqual(try find(view, "apps.files.footer", as: NSTextField.self).stringValue, "Point at a line to see where the file is.")
        XCTAssertEqual(try find(view, "apps.files.subtitle", as: NSTextField.self).stringValue, "Files this app left behind.")
        let colors: [NSColor] = [.systemGreen, .systemYellow, .systemRed, .systemBlue]
        for (row, file) in model.files.enumerated() {
            let cell = try cell(view, "apps.files", row)
            XCTAssertEqual(texts(cell), [file.kind.title, file.kind.detail, file.size], "row \(row)")
            let badge = all(cell).compactMap { $0 as? AppsBadge }.first
            XCTAssertEqual(badge?.text, file.kind.badge, "row \(row)")
            XCTAssertEqual(badge?.color, colors[row], "row \(row)")
            XCTAssertEqual(cell.toolTip, file.shownPath, "the path shows on hover")
        }
    }

    func testAnAppsFilesSayTheyAreKeptOutsideIt() throws {
        var (view, model) = page()
        model.selectedLeftover = nil
        model.selectedApp = "/Applications/Slack.app"
        model.filesTitle = "Slack's files"
        view.render(model)
        XCTAssertEqual(try find(view, "apps.files.subtitle", as: NSTextField.self).stringValue, "Files this app keeps outside itself.")
    }

    // MARK: - Criterion 4: no sideways scrolling, nothing cut off

    func testNeitherBoxScrollsSidewaysOrCutsItsText() throws {
        for width in [756, 1096] as [CGFloat] {
            let (view, model) = page(width: width)
            for id in ["apps.leftovers", "apps.files"] {
                let table = try find(view, id, as: NSTableView.self)
                XCTAssertNil(table.headerView, "\(width) \(id) has no column headers")
                XCTAssertEqual(table.enclosingScrollView?.hasHorizontalScroller, false, "\(width) \(id) never scrolls sideways")
                XCTAssertLessThanOrEqual(table.tableColumns.reduce(0) { $0 + $1.width }, table.enclosingScrollView?.contentSize.width ?? 0,
                                         "\(width) \(id) fits its box")
                let rows = id == "apps.leftovers" ? model.leftovers.count : model.files.count
                for row in 0..<rows {
                    let cell = try cell(view, id, row)
                    for field in all(cell).compactMap({ $0 as? NSTextField }) where !field.stringValue.isEmpty {
                        XCTAssertGreaterThanOrEqual(field.frame.width, field.fittingSize.width - 0.5, "\(width) \(id) \(field.stringValue) cut off")
                        XCTAssertLessThanOrEqual(field.convert(field.bounds, to: cell).maxX, cell.bounds.width + 0.5, "\(width) \(field.stringValue) inside")
                    }
                    for badge in all(cell).compactMap({ $0 as? AppsBadge }) {
                        let needed = ceil((badge.text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width)
                        XCTAssertGreaterThanOrEqual(badge.frame.width, needed, "\(width) badge \(badge.text) cut off")
                    }
                }
            }
        }
    }

    /// One list, one layout: every badge sits beside its size, or every badge sits under it.
    func testEveryBadgeInAListSitsTheSameWay() throws {
        for width in [756, 856, 1096] as [CGFloat] {
            let (view, model) = page(width: width)
            var beside: Set<Bool> = []
            for (row, file) in model.files.enumerated() {
                let cell = try cell(view, "apps.files", row)
                guard let badge = all(cell).compactMap({ $0 as? AppsBadge }).first,
                      let size = all(cell).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == file.size }) else {
                    return XCTFail("\(width) row \(row)")
                }
                beside.insert(abs(badge.frame.midY - size.frame.midY) < 1)
                XCTAssertFalse(badge.frame.intersects(size.frame), "\(width) row \(row) badge and size apart")
            }
            XCTAssertEqual(beside.count, 1, "\(width): \(beside)")
        }
    }

    // MARK: - Review r1: ticking from the keyboard

    /// Space on a selected leftover ticks it (arrows reach every row, even ones scrolled out of view).
    func testSpaceTicksTheSelectedLeftover() throws {
        let (view, _) = page()
        var requests: [AppsPageRequest] = []
        view.onRequest = { requests.append($0) }
        let table = try find(view, "apps.leftovers", as: NSTableView.self)
        table.selectRowIndexes([1], byExtendingSelection: false)
        requests.removeAll()
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                     characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        table.keyDown(with: space)
        XCTAssertEqual(requests, [.tickLeftover("com.spotify.client", false)], "Space flips the selected row's tick")
    }

    /// A tick that changes keeps its checkbox, so keyboard focus stays on it.
    func testATickChangeKeepsTheCheckbox() throws {
        var (view, model) = page()
        let before = try find(try cell(view, "apps.leftovers", 0), "apps.leftovers.tick.0", as: NSButton.self)
        model.leftovers[0].ticked = true
        view.render(model)
        view.layoutSubtreeIfNeeded()
        let after = try find(try cell(view, "apps.leftovers", 0), "apps.leftovers.tick.0", as: NSButton.self)
        XCTAssertTrue(before === after, "the same checkbox")
        XCTAssertEqual(after.state, .on)
    }
}

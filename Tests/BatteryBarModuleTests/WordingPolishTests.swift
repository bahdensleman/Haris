import XCTest
import AppKit
@testable import BatteryBar

/// HIG fix 3 (Issue #195): words people read and the space around them.
/// Views are built from synthetic state; nothing reads the owner's settings, apps or Trash.
final class WordingPolishTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ root: NSView, _ id: String) -> NSView? { descendants(root).first { $0.accessibilityIdentifier() == id } }
    /// Every word the page shows or speaks.
    private func words(_ root: NSView) -> [String] {
        descendants(root).flatMap { view -> [String] in
            var out = [view.accessibilityLabel() ?? ""]
            if let field = view as? NSTextField { out.append(field.stringValue) }
            if let button = view as? NSButton { out.append(button.title) }
            if let segments = view as? NSSegmentedControl {
                out += (0..<segments.segmentCount).compactMap { segments.label(forSegment: $0) }
            }
            return out
        }
    }

    // MARK: - S2: the page is called what macOS calls it

    func testTheMenuBarPageIsCalledMenuBar() throws {
        XCTAssertEqual(WindowPage.topbar.title, "Menu Bar")
        let page = TopbarView()
        XCTAssertEqual((find(page, "topbar.header.title") as? NSTextField)?.stringValue, "Menu Bar")
        let shown = words(page) + WindowPage.allCases.map(\.title)
        XCTAssertEqual(shown.filter { $0.localizedCaseInsensitiveContains("topbar") }, [], "No one reads \"Topbar\"")
    }

    func testTheBatteryItemIsSpelledOut() {
        XCTAssertEqual(TopbarView.items.first { $0.key == "battery" }?.title, "Battery", "B9: one charge icon")
        let shown = words(TopbarView())
        XCTAssertTrue(shown.contains("Battery"), "Shown on the page")
        XCTAssertFalse(shown.contains { $0.contains("capacity · cycles") })
        XCTAssertFalse(shown.contains { $0.contains("CAP") || $0.contains("CYC") })
    }

    // MARK: - S3: buttons use title case

    func testButtonsUseTitleCase() {
        XCTAssertEqual(OverviewBatteryCard().viewButton.title, "View Battery")
    }

    // MARK: - C5: room above View Battery

    func testViewBatteryKeepsRoomBelowTheLastRowAtEverySize() throws {
        for (w, h) in [(756.0, 620.0), (856.0, 640.0), (1100.0, 800.0), (1400.0, 1000.0)] {
            let view = OverviewView()
            view.frame = NSRect(x: 0, y: 0, width: w, height: h)
            view.layoutSubtreeIfNeeded()
            let card = try XCTUnwrap(descendants(view).compactMap { $0 as? OverviewBatteryCard }.first)
            let last = try XCTUnwrap(find(card, "overview.battery.temperature.label"))
            let rows = ["health", "cycles", "temperature"].compactMap { find(card, "overview.battery.\($0).label")?.frame }
            let gap = card.viewButton.frame.minY - last.frame.maxY
            XCTAssertGreaterThanOrEqual(gap, 12, "\(Int(w))×\(Int(h)): \(gap)")
            XCTAssertLessThanOrEqual(card.viewButton.frame.maxY, card.bounds.maxY, "\(Int(w))×\(Int(h)): button inside the card")
            for (upper, lower) in zip(rows, rows.dropFirst()) {
                XCTAssertLessThanOrEqual(upper.maxY, lower.minY, "\(Int(w))×\(Int(h)): rows don't overlap")
            }
        }
    }

    // MARK: - C6: the Trash card holds no empty space

    private func settings(log: String) -> SettingsView {
        let view = SettingsView()
        view.renderTrash(allowed: true, editable: true, log: log, canShow: true)
        view.frame = NSRect(x: 0, y: 0, width: 1100, height: 900)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testAShortTrashLogLeavesNoGapAboveShowTrash() throws {
        let view = settings(log: "Nothing moved to the Trash in the last 30 days")
        let log = try XCTUnwrap(find(view, "settings.trash.log")), show = try XCTUnwrap(find(view, "settings.trash.show"))
        let scroll = try XCTUnwrap(log.enclosingScrollView)
        let logBox = view.convert(scroll.bounds, from: scroll), showTop = view.convert(show.bounds, from: show)
        let gap = max(showTop.minY - logBox.maxY, logBox.minY - showTop.maxY)
        XCTAssertLessThanOrEqual(gap, 20, "Show Trash sits under the log, not under an empty box")
        XCTAssertLessThan(scroll.frame.height, 40, "One line takes one line's height")
    }

    func testALongTrashLogScrollsInsideAFixedBox() throws {
        let lines = (1...40).map { "Moved item \($0) to the Trash" }.joined(separator: "\n")
        let view = settings(log: lines)
        let log = try XCTUnwrap(find(view, "settings.trash.log") as? NSTextField)
        let scroll = try XCTUnwrap(log.enclosingScrollView), document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.frame.height, 120, accuracy: 0.5, "A long log stops at 120 pt and scrolls")
        let lineHeight = try XCTUnwrap(log.font).boundingRectForFont.height
        XCTAssertGreaterThanOrEqual(log.frame.height, 40 * lineHeight * 0.9, "The text keeps all 40 lines, none squeezed away")
        XCTAssertGreaterThanOrEqual(document.frame.height, log.frame.height, "The scrolled area holds the whole text")
        XCTAssertGreaterThan(document.frame.height, scroll.contentSize.height, "The last line is reached by scrolling")
        let fit = try XCTUnwrap(scroll.constraints.first { $0.firstItem === scroll && $0.secondItem === document
            && $0.firstAttribute == .height && $0.relation == .equal }, "The box follows the text's height")
        XCTAssertLessThan(fit.priority, log.contentCompressionResistancePriority(for: .vertical),
                          "Following the text never wins over keeping the text whole")
    }

    // MARK: - C12: the Apps table reads plainly

    func testAppsColumnsReadPlainlyAndHeadersAlignWithTheirValues() throws {
        let view = AppsView()
        let main = try XCTUnwrap(find(view, "apps.list") as? AppsTable)
        XCTAssertEqual(main.tableColumns.map(\.title), ["App", "App Size", "Related Files", "Total", "Last Used"])
        for id in ["apps.list"] {
            let table = try XCTUnwrap(find(view, id) as? AppsTable, id)
            XCTAssertNotEqual(table.tableColumns.first?.headerCell.alignment, .right, "\(id): names stay leading")
            for column in table.tableColumns.dropFirst() {
                XCTAssertEqual(column.headerCell.alignment, .right, "\(id) \(column.title): header over right-aligned values")
            }
        }
    }
}

import XCTest
import AppKit
@testable import BatteryBar

/// HIG fix 4 (Issue #198): destructive alerts, the window's place, the sidebar selection.
/// Alerts are built and inspected, never run; the window's autosave is injected, so
/// nothing is written to the owner's preferences.
final class WindowAlertsTests: XCTestCase {

    // MARK: - S1: no default button in a destructive alert

    private func assertDestructive(_ alert: NSAlert, action: String, _ tag: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(alert.buttons.map(\.title), [action, "Cancel"], "\(tag): the action leads, Cancel follows", file: file, line: line)
        let go = alert.buttons.first, cancel = alert.buttons.last
        XCTAssertTrue(go?.hasDestructiveAction == true, "\(tag): the action is drawn as destructive", file: file, line: line)
        XCTAssertEqual(go?.keyEquivalent, "", "\(tag): Return doesn't go ahead", file: file, line: line)
        XCTAssertEqual(cancel?.keyEquivalent, "\u{1b}", "\(tag): Esc cancels", file: file, line: line)
        XCTAssertFalse(alert.buttons.contains { $0.keyEquivalent == "\r" }, "\(tag): no default button", file: file, line: line)
        XCTAssertTrue(DestructiveAlert.actionButton(alert) === go, "\(tag): the action button is the one that goes ahead", file: file, line: line)
    }

    func testEveryDestructiveAlertHasNoDefaultButton() {
        assertDestructive(DiskActions.trashAlert(TrashQuestion(name: "Old Backups", path: "/Users/test/Old Backups", size: "12 GB")),
                          action: "Move to Trash", "Disk")
        assertDestructive(DestructiveAlert.make("Clear all Reports history?", action: "Delete"), action: "Delete", "Clear Reports")
        let items = [TrashReview.Item(shownPath: "~/Library/Caches/test", size: "1 MB", checked: true)]
        let review = TrashReview(title: "Uninstall Test?", items: items, bytes: [1_000_000], exact: [true],
                                 unit: .decimal, needsReviewMark: false, button: "Move to Trash")
        let panel = TrashReviewPanel(review)
        assertDestructive(TrashReviewSheet.alert(review, panel: panel), action: "Move to Trash", "Trash review")
    }

    func testTheAnswerIsReadFromTheActionButton() {
        XCTAssertTrue(DestructiveAlert.confirmed(.alertFirstButtonReturn), "The action is the first button")
        XCTAssertFalse(DestructiveAlert.confirmed(.alertSecondButtonReturn), "Cancel never goes ahead")
        XCTAssertFalse(DestructiveAlert.confirmed(.abort))
    }

    func testTheTrashReviewActionFollowsWhatIsChecked() throws {
        let items = [TrashReview.Item(shownPath: "~/Library/Caches/test", size: "1 MB", checked: true)]
        let review = TrashReview(title: "Uninstall Test?", items: items, bytes: [1_000_000], exact: [true],
                                 unit: .decimal, needsReviewMark: false, button: "Move to Trash")
        let panel = TrashReviewPanel(review)
        let alert = TrashReviewSheet.alert(review, panel: panel)
        let move = DestructiveAlert.actionButton(alert)
        XCTAssertEqual(move.title, "Move to Trash")
        XCTAssertTrue(move.isEnabled, "One item checked")
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let box = try XCTUnwrap(all(panel).first { $0.accessibilityIdentifier() == "trash.review.item.0" } as? NSButton)
        box.performClick(nil)
        XCTAssertFalse(move.isEnabled, "Nothing checked: nothing to move")
    }

    func testEveryLiveCallerReadsTheActionButton() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        XCTAssertTrue(try source("Sources/BatteryBar/Disk/DiskController.swift")
            .contains("confirmTrash: { DestructiveAlert.confirmed(trashAlert($0).runModal()) }"))
        XCTAssertTrue(try source("Sources/BatteryBar/DestructiveAlert.swift")
            .contains("confirmed(make(question, action: action).runModal())"))
        XCTAssertTrue(try source("Sources/BatteryBar/Trash/TrashReviewSheet.swift")
            .contains("guard DestructiveAlert.confirmed(alert.runModal()), panel.canMove else { return nil }"))
        let all = try ["Disk/DiskController.swift", "DestructiveAlert.swift", "Trash/TrashReviewSheet.swift"]
            .map { try source("Sources/BatteryBar/" + $0) }.joined()
        XCTAssertFalse(all.contains("alertSecondButtonReturn"), "No caller reads the second button as the action")
    }

    // MARK: - S4: the window comes back where it was left

    func testTheWindowRemembersItsFrameAfterItIsCentered() throws {
        var remembered: [(NSWindow, String)] = []
        let window = MainWindowController.makeWindow { window, name in
            XCTAssertEqual(window.contentMinSize, NSSize(width: 940, height: 620), "Restored frames keep the minimum size")
            remembered.append((window, name))
        }
        XCTAssertEqual(remembered.count, 1, "The frame is saved and restored under one name")
        XCTAssertTrue(remembered.first?.0 === window)
        XCTAssertEqual(remembered.first?.1, MainWindowController.frameAutosaveName)
        XCTAssertFalse(MainWindowController.frameAutosaveName.isEmpty)
        let fresh = MainWindowController.makeWindow { _, _ in }
        XCTAssertEqual(fresh.contentRect(forFrameRect: fresh.frame).size, NSSize(width: 1040, height: 640), "A first launch opens at 1040×640")
    }

    // MARK: - Issue #276: the window stays between 940×620 and 1280×860

    private func contentSize(_ window: NSWindow) -> NSSize { window.contentRect(forFrameRect: window.frame).size }

    func testTheWindowHasAMaximumSizeAndZoomsInsteadOfFullScreen() {
        let window = MainWindowController.makeWindow { _, _ in }
        XCTAssertEqual(window.contentMinSize, NSSize(width: 940, height: 620))
        XCTAssertEqual(window.contentMaxSize, NSSize(width: 1280, height: 860), "Resizing stops at 1280×860")
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenNone), "The green button zooms to the limit instead of filling the screen")
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenDisallowsTiling), "Nor can it fill half the screen in Split View")
        XCTAssertTrue(window.styleMask.contains(.resizable), "Still resizable within the range")
        XCTAssertEqual(contentSize(window), NSSize(width: 1040, height: 640), "A first launch still opens at 1040×640")
    }

    func testARememberedFrameLargerThanTheMaximumIsReduced() {
        let cases: [(NSSize, NSSize)] = [
            (NSSize(width: 1800, height: 1200), NSSize(width: 1280, height: 860)),
            (NSSize(width: 1800, height: 700), NSSize(width: 1280, height: 700)),
            (NSSize(width: 1000, height: 1100), NSSize(width: 1000, height: 860)),
            (NSSize(width: 1100, height: 760), NSSize(width: 1100, height: 760)),
        ]
        for (saved, expected) in cases {
            let window = MainWindowController.makeWindow { window, _ in
                // A frame saved before the limit existed, as setFrameAutosaveName restores it.
                window.setFrame(window.frameRect(forContentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: saved)), display: false)
            }
            XCTAssertEqual(contentSize(window), expected, "Saved \(saved)")
        }
    }

    func testAReducedFrameKeepsItsTopLeftCornerOnAnyScreen() {
        // The second origin is a screen to the left of and below the main one.
        for origin in [NSPoint(x: 100, y: 100), NSPoint(x: -1900, y: -400)] {
            var top = (left: CGFloat(0), top: CGFloat(0))
            let window = MainWindowController.makeWindow { window, _ in
                window.setFrame(window.frameRect(forContentRect: NSRect(origin: origin, size: NSSize(width: 1800, height: 1200))), display: false)
                top = (window.frame.minX, window.frame.maxY)
            }
            XCTAssertEqual(window.frame.minX, top.left, "Left edge kept at \(origin)")
            XCTAssertEqual(window.frame.maxY, top.top, "Top edge kept at \(origin)")
        }
    }

    func testTheLiveWindowUsesTheRememberingFactory() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/BatteryBar/MainWindow/MainWindowController.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("let window = MainWindowController.makeWindow()\n"), "The app's window is made by the factory with its default autosave")
        XCTAssertTrue(source.contains("remember: (NSWindow, String) -> Void = { _ = $0.setFrameAutosaveName($1) }"))
        let center = try XCTUnwrap(source.range(of: "        window.center()\n        remember(window, frameAutosaveName)\n"),
                                   "Centered first, so a saved frame wins")
        XCTAssertFalse(center.isEmpty)
    }

    // MARK: - S5: the selection follows the accent color

    private static let accents: [(String, NSColor)] = [
        ("blue", .systemBlue), ("purple", .systemPurple), ("pink", .systemPink), ("red", .systemRed),
        ("orange", .systemOrange), ("yellow", .systemYellow), ("green", .systemGreen), ("graphite", .systemGray)]

    private static func srgb(_ color: NSColor, _ name: NSAppearance.Name) -> NSColor {
        var out = color
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance { out = color.usingColorSpace(.sRGB)! }
        return out
    }
    private static func over(_ f: NSColor, _ b: NSColor) -> NSColor {
        let a = f.alphaComponent
        return NSColor(srgbRed: f.redComponent * a + b.redComponent * (1 - a), green: f.greenComponent * a + b.greenComponent * (1 - a),
                       blue: f.blueComponent * a + b.blueComponent * (1 - a), alpha: 1)
    }
    private static func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    private static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        func l(_ c: NSColor) -> CGFloat { 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent) }
        let x = l(a), y = l(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    func testTheSelectionIsTintedWithTheAccentColor() {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let dark = name == .darkAqua
            for (accentName, accent) in Self.accents {
                let fill = Self.srgb(SidebarNavButton.selectionFill(accent: accent, dark: dark), name)
                let base = Self.srgb(accent, name)
                XCTAssertEqual(fill.redComponent, base.redComponent, accuracy: 0.01, "\(accentName) \(name.rawValue)")
                XCTAssertEqual(fill.greenComponent, base.greenComponent, accuracy: 0.01, "\(accentName) \(name.rawValue)")
                XCTAssertEqual(fill.blueComponent, base.blueComponent, accuracy: 0.01, "\(accentName) \(name.rawValue)")
                XCTAssertGreaterThan(fill.alphaComponent, 0.05, "\(accentName): visible")
                XCTAssertLessThan(fill.alphaComponent, 0.5, "\(accentName): a tint, not a solid bar")
            }
        }
        let byDefault = Self.srgb(SidebarNavButton.selectionFill(dark: false), .aqua)
        let accent = Self.srgb(NSColor.controlAccentColor, .aqua)
        XCTAssertEqual(byDefault.redComponent, accent.redComponent, accuracy: 0.01, "By default the person's accent color")
        XCTAssertEqual(byDefault.greenComponent, accent.greenComponent, accuracy: 0.01)
        XCTAssertEqual(byDefault.blueComponent, accent.blueComponent, accuracy: 0.01)
    }

    func testTheSelectedTitleStaysReadableOnEveryAccent() {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let dark = name == .darkAqua
            let sidebar = Self.srgb(OverviewPalette.sidebar(dark), name)
            for (accentName, accent) in Self.accents {
                let row = Self.over(Self.srgb(SidebarNavButton.selectionFill(accent: accent, dark: dark), name), sidebar)
                let title = Self.over(Self.srgb(SidebarNavButton.titleColor(selected: true, dot: false, enabled: true), name), row)
                XCTAssertGreaterThanOrEqual(Self.contrast(title, row), 4.5, "\(accentName) \(name.rawValue): title")
            }
        }
    }

    func testTheSelectedIconFollowsTheAccentColor() {
        XCTAssertEqual(SidebarNavButton.iconColor(selected: true, dot: false, tint: .secondaryLabelColor), .controlAccentColor)
        XCTAssertEqual(SidebarNavButton.iconColor(selected: false, dot: false, tint: .secondaryLabelColor), .secondaryLabelColor)
        XCTAssertEqual(SidebarNavButton.titleColor(selected: true, dot: false, enabled: true), .labelColor)
        XCTAssertEqual(SidebarNavButton.titleColor(selected: false, dot: false, enabled: false), .disabledControlTextColor)
        XCTAssertEqual(SidebarNavButton.titleColor(selected: false, dot: true, enabled: true), .controlAccentColor, "The update dot follows the accent too")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = (try? String(contentsOf: root.appendingPathComponent("Sources/BatteryBar/MainWindow/MainWindowController.swift"), encoding: .utf8)) ?? ""
        XCTAssertFalse(source.contains("let accent = NSColor.systemBlue"), "No fixed blue in the sidebar")
        XCTAssertFalse(source.contains("OverviewPalette.selection("), "No fixed selection color")
        for drawn in ["Self.selectionFill(dark: dark).setFill()", "Self.iconColor(selected: selected, dot: dot, tint: tint)",
                      "Self.titleColor(selected: selected, dot: dot, enabled: isEnabled)"] {
            XCTAssertTrue(source.contains(drawn), "The row draws with the tested colors: \(drawn)")
        }
    }
}

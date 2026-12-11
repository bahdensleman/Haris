import XCTest
import AppKit
@testable import BatteryBar

/// Owner decisions, 2026-11-02 (#572): the fourteen cards follow topics, three to a row;
/// the whole page scrolls to the window edge with a scroller that hides itself; Back from
/// any tool puts focus on that tool's card. Fakes only: no controllers, network or files.
final class ExtensionsGalleryOrderTests: XCTestCase {
    static let order = ["healthReport", "driveHealth", "crashHistory",
                        "externalDisks", "diskSpeed", "downloads",
                        "networkSpeed", "connectionHistory", "openPorts",
                        "quitApps", "intelApps", "smartPower",
                        "screenTools", "idea"]
    static let buttons = order.map { $0 == "idea" ? "extensions.suggest" : "extensions.\($0).open" }

    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func cards(_ page: NSView) -> [NSView] { all(page).filter { $0.accessibilityIdentifier().hasPrefix("extensions.card.") } }
    private func cardID(_ card: NSView) -> String { String(card.accessibilityIdentifier().dropFirst("extensions.card.".count)) }

    /// Stands in for keyboard focus, which a plain test window gives buttons only with Full Keyboard Access.
    private final class FocusWindow: NSWindow {
        var focused: NSResponder?
        override var firstResponder: NSResponder? { focused }
        override func makeFirstResponder(_ responder: NSResponder?) -> Bool { focused = responder; return true }
    }

    func testCardsFollowTheOwnersTopicOrderThreeToARow() {
        let page = ExtensionsView(suggest: {})
        let shown = cards(page)
        XCTAssertEqual(shown.map(cardID), Self.order, "Reports, disks, network, apps, then the screen and your idea")
        var rows: [[String]] = []
        var row: NSView?
        for card in shown {
            if let row, card.superview === row { rows[rows.count - 1].append(cardID(card)) } else { rows.append([cardID(card)]); row = card.superview }
        }
        XCTAssertEqual(rows, [["healthReport", "driveHealth", "crashHistory"], ["externalDisks", "diskSpeed", "downloads"],
                              ["networkSpeed", "connectionHistory", "openPorts"], ["quitApps", "intelApps", "smartPower"],
                              ["screenTools", "idea"]])
    }

    func testTabEntersAtTheFirstCardAndFollowsTheCardOrder() throws {
        let page = ExtensionsView(suggest: {})
        let exit = NSButton(title: "Sidebar", target: nil, action: nil)
        page.exitKeyView = exit
        XCTAssertEqual(page.firstControl?.accessibilityIdentifier(), Self.buttons.first, "Tab enters the gallery at Mac Report")
        var chain: [String] = []
        var current: NSView? = page.firstControl
        while let item = current, item !== exit, chain.count < 20 { chain.append(item.accessibilityIdentifier()); current = item.nextKeyView }
        XCTAssertEqual(chain, Self.buttons)
        XCTAssertTrue(current === exit, "Your idea hands Tab back to the window")
    }

    func testNoTwoCardsShareAnIcon() throws {
        let page = ExtensionsView(suggest: {})
        func symbol(_ image: NSImage) -> Data? {
            image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [.black])))?.tiffRepresentation
        }
        var seen: [Data: String] = [:]
        for card in cards(page) {
            let id = cardID(card)
            let image = try XCTUnwrap(all(card).compactMap { $0 as? NSImageView }.first?.image, id)
            let data = try XCTUnwrap(symbol(image), "\(id) has a real SF Symbol")
            XCTAssertNil(seen[data], "\(id) repeats the icon of \(seen[data] ?? "")")
            seen[data] = id
        }
        XCTAssertEqual(seen.count, Self.order.count)
    }

    func testTheWholePageScrollsToTheWindowEdgeWithAScrollerThatHidesItself() throws {
        let page = ExtensionsView(suggest: {})
        page.frame.size = NSSize(width: 756, height: 620); page.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(all(page).compactMap { $0 as? NSScrollView }.first { $0.accessibilityIdentifier() == "extensions.gallery.scroll" })
        XCTAssertEqual(scroll.frame, page.bounds, "Edge to edge, like System Settings")
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertTrue(scroll.autohidesScrollers, "The scroller shows only while scrolling")
        let title = try XCTUnwrap(all(page).first { $0.accessibilityIdentifier() == "extensions.title" })
        XCTAssertTrue(title.isDescendant(of: try XCTUnwrap(scroll.documentView)), "The title scrolls with the cards")
    }

    func testBackFromEveryToolReturnsFocusToItsCard() throws {
        let page = ExtensionsView(suggest: {})
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = page
        defer { window.close() }
        let scroll = try XCTUnwrap(all(page).compactMap { $0 as? NSScrollView }.first { $0.accessibilityIdentifier() == "extensions.gallery.scroll" })
        let tools: [(String, () -> Void)] = [
            ("healthReport", page.showHealthReport), ("driveHealth", page.showDriveHealth), ("crashHistory", page.showCrashHistory),
            ("externalDisks", page.showExternalDisks), ("diskSpeed", page.showDiskSpeed), ("downloads", page.showDownloads),
            ("networkSpeed", page.showNetworkSpeed), ("connectionHistory", page.showConnectionHistory), ("openPorts", page.showOpenPorts),
            ("quitApps", page.showQuitApps), ("intelApps", page.showIntelApps), ("smartPower", page.showSmartPower),
            ("screenTools", page.showScreenTools)
        ]
        for (id, open) in tools {
            open()
            XCTAssertTrue(scroll.isHidden, "\(id) opens over the gallery")
            page.showGallery()
            XCTAssertFalse(scroll.isHidden, "\(id) returns to the gallery")
            XCTAssertEqual((window.focused as? NSView)?.accessibilityIdentifier(), "extensions.\(id).open", "Back from \(id) lands on its card")
        }
    }
}

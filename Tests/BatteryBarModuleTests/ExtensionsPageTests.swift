import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Owner, 2026-10-20: the AI Assistant leaves Haris for now (kept at the tags
/// assistant-v1 and assistant-v1-overview-ask); its sidebar place becomes a free
/// Extensions page. Fakes only: no network, mail, Keychain or owner files.
final class ExtensionsPageTests: XCTestCase {
    func testMacReportRouteCannotOverlayHistoryAndBackRestoresGallery() throws {
        let page = ExtensionsView(suggest: {})
        page.showConnectionHistory(); page.showHealthReport()
        XCTAssertNil(all(page).first { $0.accessibilityIdentifier() == "healthReport.root" })
        XCTAssertNotNil(all(page).first { $0.accessibilityIdentifier() == "connectionHistory.root" })
        let reportPage = ExtensionsView(suggest: {})
        let open = try XCTUnwrap(all(reportPage).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "extensions.healthReport.open" })
        open.performClick(nil)
        let back = try XCTUnwrap(all(reportPage).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "healthReport.back" })
        back.performClick(nil)
        XCTAssertNil(all(reportPage).first { $0.accessibilityIdentifier() == "healthReport.root" })
        XCTAssertFalse(open.isHiddenOrHasHiddenAncestor)
    }
    func testConnectionHistoryHasSeparateCardAndRoute() throws {
        let page = ExtensionsView(suggest: {})
        let button = try XCTUnwrap(all(page).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "extensions.connectionHistory.open" })
        button.performClick(nil)
        XCTAssertNotNil(all(page).first { $0.accessibilityIdentifier() == "connectionHistory.root" })
    }
    func testNetworkSpeedHasSeparateFreeCardAndRoute() throws {
        let page = ExtensionsView(suggest: {})
        let button = try XCTUnwrap(all(page).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "extensions.networkSpeed.open" })
        XCTAssertNil(all(page).first { $0.accessibilityIdentifier() == "extensions.networkSpeed.pro" })
        button.performClick(nil)
        XCTAssertNotNil(all(page).first { $0.accessibilityIdentifier() == "networkSpeed.root" })
    }
    func testGrowingGalleryScrollsToLastCard() throws {
        let page = ExtensionsView(suggest: {})
        page.frame.size = NSSize(width: 756, height: 620); page.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(all(page).compactMap { $0 as? NSScrollView }.first)
        let last = try XCTUnwrap(all(page).first { $0.accessibilityIdentifier() == "extensions.card.idea" })
        last.scrollToVisible(last.bounds)
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertFalse(last.visibleRect.isEmpty)
    }
    func testDiskSpeedHasSeparateCardAndRoute() throws {
        let page = ExtensionsView(suggest: {})
        let button = try XCTUnwrap(all(page).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "extensions.diskSpeed.open" })
        button.performClick(nil)
        XCTAssertNotNil(all(page).first { $0.accessibilityIdentifier() == "diskSpeed.root" })
    }
    private static let titles = ["Overview", "Menu Bar", "Battery", "Reports", "Disk", "Apps", "Extensions", "Alerts", "Settings"]
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private final class Fixture {
        var root: NSView?
        var suggestions = 0
        var supportMails = 0
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        var window: MainWindowController!
        init() {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                contactSupport: { [unowned self] in supportMails += 1 }, suggest: { [unowned self] in suggestions += 1 })
            window.open()
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
    }
    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func shown(_ f: Fixture) -> [NSView] { all(f.root).filter { !$0.isHiddenOrHasHiddenAncestor } }
    private func texts(_ f: Fixture) -> [String] { shown(f).compactMap { ($0 as? NSTextField)?.stringValue } }
    private var extensions: WindowPage? { WindowPage.allCases.first { $0.title == "Extensions" } }

    // MARK: - 3. The Extensions page

    func testTheSidebarHasExtensionsWhereTheAssistantWas() throws {
        XCTAssertEqual(WindowPage.allCases.map(\.title), Self.titles)
        let f = Fixture(); defer { f.cleanup() }
        let page = try XCTUnwrap(extensions)
        let item = shown(f).first { $0.accessibilityIdentifier() == "sidebar.item.\(page.rawValue)" }
        XCTAssertEqual(item?.accessibilityLabel(), "Extensions")
    }

    func testTheExtensionsPageInvitesSuggestions() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.select(try XCTUnwrap(extensions))
        let words = texts(f)
        // Issue #219: the placeholder became a gallery; its last card still invites suggestions.
        for line in ["Extensions", "Extra tools for your Mac.", "Tell us what Haris should do next."] {
            XCTAssertTrue(words.contains(line), "\(line) in \(words)")
        }
        let button = shown(f).compactMap { $0 as? NSButton }.first { $0.title == "Send a Suggestion" }
        let send = try XCTUnwrap(button, "Send a Suggestion")
        XCTAssertEqual(send.accessibilityIdentifier(), "extensions.suggest")
        XCTAssertTrue(send.isEnabled)
        if let action = send.action, let target = send.target as? NSObject { _ = target.perform(action, with: send) }
        XCTAssertEqual(f.suggestions, 1, "Opens a suggestion mail")
        XCTAssertEqual(f.supportMails, 0, "Not a support request")
    }

    func testTheSuggestionMailHasItsOwnSubject() throws {
        let system = OperatingSystemVersion(majorVersion: 15, minorVersion: 1, patchVersion: 0)
        let subject = { (url: URL) in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "subject" }?.value }
        XCTAssertEqual(subject(SupportMail.url(appVersion: "1.0", system: system)), "Haris support")
        XCTAssertEqual(subject(SupportMail.url(appVersion: "1.0", system: system, subject: "Haris suggestion")), "Haris suggestion")
        var opened: [URL] = []
        SupportMail.suggest(using: { opened.append($0) })
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened.first.flatMap(subject), "Haris suggestion")
        XCTAssertEqual(opened.first.map { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path }, SupportMail.address)
    }

    func testGalleryButtonsAndTabOrderIncludeDriveHealthBeforeSuggestion() throws {
        let f = Fixture(); defer { f.cleanup() }; f.window.select(.extensions)
        let gallery = try XCTUnwrap(shown(f).first { $0.accessibilityIdentifier() == "extensions.gallery" })
        let ids = ExtensionsGalleryOrderTests.buttons
        let buttons = all(gallery).compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(buttons.map { $0.accessibilityIdentifier() }, ids, "Gallery button list includes Drive Health once")
        XCTAssertEqual(buttons.map(\.title), Array(repeating: "Open", count: 13) + ["Send a Suggestion"])
        var chain: [String] = []
        var current: NSView? = buttons.first
        while let item = current, item.accessibilityIdentifier().hasPrefix("extensions."), chain.count < 20 {
            chain.append(item.accessibilityIdentifier()); current = item.nextKeyView
        }
        XCTAssertEqual(chain, ids, "Tab follows the cards in the owner's order")
        XCTAssertTrue(current?.accessibilityIdentifier().hasPrefix("sidebar.") == true, "Gallery exits to sidebar")
    }

    func testDriveHealthCardHasOrangeSymbol() throws {
        let f = Fixture(); defer { f.cleanup() }; f.window.select(.extensions)
        let card = try XCTUnwrap(shown(f).first { $0.accessibilityIdentifier() == "extensions.card.driveHealth" }, "Gallery includes the Drive Health card")
        let icon = try XCTUnwrap(all(card).compactMap { $0 as? NSImageView }.first)
        XCTAssertNotNil(icon.image, "Card has an SF Symbol")
        let reference = try XCTUnwrap(NSImage(systemSymbolName: "heart.text.square", accessibilityDescription: nil))
        func symbol(_ image: NSImage) -> Data? {
            image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [.black])))?.tiffRepresentation
        }
        XCTAssertEqual(icon.image.flatMap(symbol), symbol(reference), "Use the macOS 13 heart.text.square symbol")
        XCTAssertEqual(icon.contentTintColor, .systemOrange)
    }

    func testExternalDisksCardIsFreeAndReturnsToItsGalleryEntry() throws {
        let f = Fixture(); defer { f.cleanup() }; f.window.select(.extensions)
        let card = try XCTUnwrap(shown(f).first { $0.accessibilityIdentifier() == "extensions.card.externalDisks" })
        XCTAssertFalse(all(card).contains { $0.accessibilityIdentifier() == "extensions.externalDisks.pro" })
        let open = try XCTUnwrap(all(card).compactMap { $0 as? NSButton }.first)
        if let action = open.action, let target = open.target as? NSObject { _ = target.perform(action, with: open) }
        XCTAssertNotNil(shown(f).first { $0.accessibilityIdentifier() == "externalDisks.root" })
        let back = try XCTUnwrap(shown(f).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "externalDisks.back" })
        if let action = back.action, let target = back.target as? NSObject { _ = target.perform(action, with: back) }
        XCTAssertNotNil(shown(f).first { $0.accessibilityIdentifier() == "extensions.gallery" })
    }

    // MARK: - 1. No AI Assistant anywhere

    func testNoPageShowsTheAssistant() throws {
        let f = Fixture(); defer { f.cleanup() }
        // Disk and Apps need their own fakes and never had the assistant.
        for page in WindowPage.allCases where page != .disk && page != .apps {
            f.window.select(page)
            for view in shown(f) {
                let id = view.accessibilityIdentifier()
                XCTAssertFalse(id.hasPrefix("assistant.") || id.contains(".assistant") || id.contains("Assistant"), "\(page.title): \(id)")
            }
            for text in texts(f) + shown(f).compactMap({ ($0 as? NSButton)?.title }) {
                for word in ["Assistant", "Anthropic", "Claude"] {
                    XCTAssertFalse(text.contains(word), "\(page.title) shows \(text)")
                }
            }
        }
    }

    func testTheAppHasNoAssistantCode() throws {
        let sources = Self.root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 20)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in ["anthropic.com", "Anthropic", "ClaudeClient", "AssistantController", "ConversationStore"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent) still has \(word)")
            }
        }
    }

    // MARK: - 2. The Overview without the assistant card

    func testBatteryAndDiskTakeTheFreedSpace() {
        for size in [NSSize(width: 756, height: 620), OverviewView.referenceSize] {
            let view = OverviewView()
            view.frame = NSRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            XCTAssertNil(ovFind(view, "overview.card.assistant"), "No assistant card")
            for card in ["battery", "disk"] {
                guard let frame = ovFrame(view, "overview.card.\(card)") else { XCTFail("No \(card) card"); continue }
                XCTAssertGreaterThanOrEqual(frame.maxY, size.height - 24, "\(card) reaches the bottom at \(size)")
            }
        }
    }

    // MARK: - 5. Texts

    func testTheTextsNoLongerOfferTheAssistant() throws {
        let eula = try String(contentsOf: Self.root.appendingPathComponent("EULA.txt"), encoding: .utf8)
        XCTAssertFalse(eula.contains("AI Assistant") || eula.contains("Anthropic"), "EULA")
        // The support replies are private docs; PrivateDocsTests checks them (#584).
    }
}

final class ExternalToolsBadgeTests: XCTestCase {
    func testGalleryAndFreeToolPagesHaveNoFreeBadge() {
        func all(_ v:NSView)->[NSView]{[v]+v.subviews.flatMap(all)}
        let views:[NSView]=[ExtensionsView(suggest:{}),ExternalDisksView(controller:{nil},back:{}),NetworkSpeedView(controller:{nil},back:{})]
        for view in views { XCTAssertFalse(all(view).compactMap{($0 as? NSTextField)?.stringValue}.contains{$0.contains("FREE")}) }
    }
}

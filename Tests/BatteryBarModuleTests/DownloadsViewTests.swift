import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Issue #219: the Extensions gallery and the Downloads view, in the real window
/// with the fake downloads of DownloadsTests. No network, mail or owner files.
final class DownloadsViewTests: XCTestCase {
    private final class Fixture {
        var root: NSView?
        var suggestions = 0
        let downloads = DownloadsTests.Fixture()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        var window: MainWindowController!
        init(bind: Bool = true) {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                contactSupport: {}, suggest: { [unowned self] in suggestions += 1 })
            if bind { window.bindDownloads(downloads.manager) }
            window.open()
            window.select(.extensions)
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
        var manager: DownloadManager { downloads.manager }
    }
    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func shown(_ view: NSView?) -> [NSView] { all(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
    private func find(_ f: Fixture, _ id: String) -> NSView? { shown(f.root).first { $0.accessibilityIdentifier() == id } }
    private func texts(_ view: NSView?) -> [String] { shown(view).compactMap { ($0 as? NSTextField)?.stringValue } }
    private func button(_ view: NSView?, _ id: String) -> NSButton? {
        shown(view).first { $0.accessibilityIdentifier() == id } as? NSButton
    }
    private func press(_ button: NSButton?, file: StaticString = #filePath, line: UInt = #line) {
        guard let button else { return XCTFail("No button", file: file, line: line) }
        XCTAssertTrue(button.isEnabled, "\(button.title) is enabled", file: file, line: line)
        if let action = button.action, let target = button.target as? NSObject { _ = target.perform(action, with: button) }
    }
    private func row(_ f: Fixture, _ id: String) -> NSView? { find(f, "downloads.row.\(id)") }
    private func status(_ f: Fixture, _ id: String) -> String? {
        (shown(row(f, id)).first { $0.accessibilityIdentifier() == "downloads.status" } as? NSTextField)?.stringValue
    }
    private func openDownloads(_ f: Fixture) { press(button(f.root, "extensions.downloads.open")) }

    // MARK: - 1. The gallery

    func testTheGalleryHasFourteenCardsInTheOwnersTopicOrder() throws {
        let f = Fixture(); defer { f.cleanup() }
        // Owner, 2026-11-02 (#572): reports, disks, network, apps, then the screen and your idea.
        let cardIDs = ExtensionsGalleryOrderTests.order.map { "extensions.card.\($0)" }
        XCTAssertEqual(shown(f.root).map { $0.accessibilityIdentifier() }.filter { $0.hasPrefix("extensions.card.") }, cardIDs, "Fourteen cards in the owner's topic order")
        for id in cardIDs {
            XCTAssertNotNil(find(f, id), id)
        }
        let downloads = find(f, "extensions.card.downloads")
        for line in ["Downloads", "Download files with pause and resume."] {
            XCTAssertTrue(texts(downloads).contains(line), "\(line) in \(texts(downloads))")
        }
        XCTAssertEqual(button(downloads, "extensions.downloads.open")?.title, "Open")
        let power = find(f, "extensions.card.smartPower")
        XCTAssertTrue(texts(power).contains("Smart Power"))
        XCTAssertEqual(button(power, "extensions.smartPower.open")?.title, "Open", "Issue #225: Smart Power is live")
        let health = find(f, "extensions.card.driveHealth")
        for line in ["Drive Health", "Check what your startup drive reports about itself."] {
            XCTAssertTrue(texts(health).contains(line), "Drive Health card: \(line)")
        }
        XCTAssertEqual(button(health, "extensions.driveHealth.open")?.title, "Open")
        let idea = find(f, "extensions.card.idea")
        XCTAssertTrue(texts(idea).contains("Your idea"))
        XCTAssertTrue(texts(idea).contains("Tell us what Haris should do next."))
        press(button(idea, "extensions.suggest"))
        XCTAssertEqual(f.suggestions, 1)
        XCTAssertTrue(texts(f.root).contains("Extra tools for your Mac."))
        XCTAssertNil(find(f, "downloads.root"), "The Downloads view waits for Open")
    }

    func testOpenShowsDownloadsAndTheBackLinkReturns() {
        let f = Fixture(); defer { f.cleanup() }
        openDownloads(f)
        XCTAssertNotNil(find(f, "downloads.root"))
        XCTAssertNil(find(f, "extensions.gallery"), "The gallery steps aside")
        XCTAssertTrue(texts(f.root).contains("Downloads"))
        XCTAssertEqual(texts(find(f, "downloads.note")).first, "Finished files go to your Downloads folder.")
        XCTAssertEqual(texts(find(f, "downloads.empty")).first, "Downloads you start appear here.")
        press(button(f.root, "downloads.back"))
        XCTAssertNotNil(find(f, "extensions.gallery"))
        XCTAssertNil(find(f, "downloads.root"))
    }

    func testTabFollowsTheShownView() throws {
        let f = Fixture(); defer { f.cleanup() }
        let open = try XCTUnwrap(button(f.root, "extensions.downloads.open"))
        let first = try XCTUnwrap(button(f.root, "extensions.healthReport.open"), "Mac Report is the first card (#572)")
        let entry = try XCTUnwrap(all(f.root).first { $0.nextKeyView === first }, "The sidebar leads into the page")
        press(open)
        let back = try XCTUnwrap(button(f.root, "downloads.back"))
        XCTAssertTrue(entry.nextKeyView === back, "Tab goes into the Downloads view, not to the hidden Open")
        var seen: [String] = []
        var view: NSView? = back
        while let current = view, current.accessibilityIdentifier().hasPrefix("downloads."), seen.count < 10 {
            seen.append(current.accessibilityIdentifier())
            view = current.nextKeyView
        }
        XCTAssertEqual(seen, ["downloads.back", "downloads.link", "downloads.start"])
        XCTAssertTrue(view?.accessibilityIdentifier().hasPrefix("sidebar.") == true, "Then back to the sidebar")
        press(button(f.root, "downloads.back"))
        XCTAssertTrue(entry.nextKeyView === first, "And to the first card again")
    }

    // MARK: - 2. Paste a link

    func testPastingALinkStartsADownload() throws {
        let f = Fixture(); defer { f.cleanup() }
        openDownloads(f)
        let field = try XCTUnwrap(find(f, "downloads.link") as? NSTextField)
        XCTAssertTrue(field.isEditable)
        XCTAssertEqual(field.placeholderString, "https://example.com/file.zip")
        field.stringValue = "http://example.com/a.zip"
        press(button(f.root, "downloads.start"))
        XCTAssertTrue(f.manager.items.isEmpty)
        XCTAssertEqual(texts(find(f, "downloads.note")).first, "Paste a secure link that starts with https://.")
        XCTAssertEqual(field.stringValue, "http://example.com/a.zip", "Kept to fix")

        field.stringValue = "https://example.com/files/a.zip"
        press(button(f.root, "downloads.start"))
        XCTAssertEqual(f.manager.items.map(\.name), ["a.zip"])
        XCTAssertEqual(field.stringValue, "", "Ready for the next link")
        XCTAssertEqual(texts(find(f, "downloads.note")).first, "Finished files go to your Downloads folder.")
        XCTAssertNil(find(f, "downloads.empty"))
        XCTAssertTrue(texts(row(f, "d1")).contains("a.zip"))
    }

    // MARK: - 3. The list

    func testEachRowHasTheButtonsItsStateNeeds() throws {
        let f = Fixture(); defer { f.cleanup() }
        let d = f.downloads
        let running = d.started("https://example.com/a.zip", total: 400_000_000)
        d.transport.last?.send(.progress(100_000_000))
        let paused = d.started("https://example.com/b.zip")
        f.manager.pause(paused)
        let done = d.started("https://example.com/c.zip")
        d.transport.last?.send(.progress(10))
        d.transport.last?.send(.finished)
        let failed = d.started("https://example.com/e.zip")
        d.transport.last?.send(.failed("The server stopped answering"))
        openDownloads(f)

        func ids(_ id: String) -> Set<String> {
            Set(shown(row(f, id)).compactMap { ($0 as? NSButton)?.accessibilityIdentifier() }.filter { !$0.isEmpty })
        }
        XCTAssertEqual(ids(running), ["downloads.pause", "downloads.remove"])
        XCTAssertEqual(ids(paused), ["downloads.resume", "downloads.remove"])
        XCTAssertEqual(ids(done), ["downloads.reveal", "downloads.remove"])
        XCTAssertEqual(ids(failed), ["downloads.retry", "downloads.remove"])
        XCTAssertEqual(button(row(f, running), "downloads.remove")?.accessibilityLabel(), "Cancel")
        XCTAssertEqual(button(row(f, done), "downloads.remove")?.accessibilityLabel(), "Remove from the list")
        XCTAssertEqual(button(row(f, done), "downloads.reveal")?.title, "Show in Finder")
        XCTAssertEqual(status(f, running), "100 MB of 400 MB")
        XCTAssertEqual(status(f, done), "Done · 10 bytes")
        XCTAssertEqual(status(f, failed), "Stopped: The server stopped answering")
        let progress = shown(row(f, running)).first { $0.accessibilityIdentifier() == "downloads.progress" } as? NSProgressIndicator
        XCTAssertEqual(progress?.doubleValue ?? 0, 0.25, accuracy: 0.001)

        press(button(row(f, running), "downloads.pause"))
        XCTAssertEqual(d.item(running)?.state, .paused)
        XCTAssertEqual(ids(running), ["downloads.resume", "downloads.remove"], "The row follows")
        press(button(row(f, done), "downloads.reveal"))
        XCTAssertEqual(d.files.revealed, ["/Downloads/c.zip"])
        press(button(row(f, failed), "downloads.retry"))
        XCTAssertEqual(d.item(failed)?.state, .running)
        press(button(row(f, paused), "downloads.remove"))
        XCTAssertNil(row(f, paused))
        XCTAssertEqual(d.files.removed, [paused])
    }

    func testTheRowFollowsProgress() {
        let f = Fixture(); defer { f.cleanup() }
        let id = f.downloads.started("https://example.com/a.zip", total: 400_000_000)
        openDownloads(f)
        f.downloads.now = f.downloads.now.addingTimeInterval(1)
        f.downloads.transport.last?.send(.progress(8_200_000))
        XCTAssertEqual(status(f, id), "8.2 MB of 400 MB · 8.2 MB/s · 48 s left")
    }

    func testDownloadsBoundAfterThePageWasMadeAreShown() {
        let f = Fixture(bind: false); defer { f.cleanup() }
        openDownloads(f)
        f.downloads.started("https://example.com/a.zip")
        f.window.bindDownloads(f.manager)
        XCTAssertNotNil(row(f, "d1"))
    }
}

import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// B5 (Issue #453): the free Intel Apps extension and the Apps page's Intel tag.
/// Synthetic apps, architectures and running apps only; never the owner's apps.
final class IntelAppsTests: XCTestCase {
    private static let arm64 = 0x0100_000c, x86_64 = 0x0100_0007, i386 = 7

    private final class Fake {
        let listing = DiskFakeListing()
        var arch: [String: AppArchitecture] = [:]
        var info: [String: AppBundleInfo] = [:]
        var used: [String: Date] = [:]
        var translated: [String] = []
        /// Each bundle anything was read from: its executable, Info.plist, last use or icon.
        var readPaths: [String] = []
        var rosetta = true
        var silicon = true
        var revealed: [String] = []
        var archReads = 0
        var translatedReads = 0
        /// When set, background work waits here until run.
        var deferred: [() -> Void]?
        var watcher: (() -> Void)?
        var watchStops = 0
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        lazy var environment = IntelAppsEnvironment(
            listing: listing, appFolders: { ["/Applications", "/Home/Applications"] },
            architecture: { [unowned self] in archReads += 1; readPaths.append($0); return arch[$0] ?? .unknown },
            bundleInfo: { [unowned self] in readPaths.append($0); return info[$0] },
            lastUsed: { [unowned self] in readPaths.append($0); return used[$0] },
            translated: { [unowned self] in
                translatedReads += 1
                return translated.map { IntelAppsRunning(path: $0, name: (($0 as NSString).lastPathComponent as NSString).deletingPathExtension) }
            },
            rosettaInstalled: { [unowned self] in rosetta }, appleSilicon: { [unowned self] in silicon },
            now: { [unowned self] in now }, reveal: { [unowned self] in revealed.append($0) },
            icon: { [unowned self] in readPaths.append($0); return nil },
            watchApps: { [unowned self] callback in
                watcher = callback
                // Weak: a controller freed with its fake still stops its watch.
                return { [weak self] in self?.watchStops += 1; self?.watcher = nil }
            },
            inBackground: { [unowned self] work in if deferred != nil { deferred!.append(work) } else { work() } },
            onMain: { $0() })
        lazy var controller = IntelAppsController(environment: environment)
        var model: IntelAppsPageModel { controller.model }

        /// Three Intel-only apps (one running, one in a plain folder), four built for
        /// Apple silicon, a bundle with no readable executable, a file and a link.
        init() {
            listing.root("/Applications")
            listing.folder("/Applications", [listing.dir("OldScanner.app"), listing.dir("Label Maker.app"), listing.dir("Safari.app"),
                                             listing.dir("Xcode.app"), listing.dir("Script.app"), listing.dir("Utilities"),
                                             listing.file("notes.txt", 1_000), listing.link("Link.app")])
            listing.folder("/Applications/Utilities", [listing.dir("Font Tool.app"), listing.dir("Console.app")])
            listing.root("/Home/Applications")
            listing.folder("/Home/Applications", [listing.dir("Tool.app")])
            arch = ["/Applications/OldScanner.app": .intelOnly, "/Applications/Label Maker.app": .intelOnly,
                    "/Applications/Utilities/Font Tool.app": .intelOnly, "/Applications/Safari.app": .appleSilicon,
                    "/Applications/Xcode.app": .appleSilicon, "/Applications/Utilities/Console.app": .appleSilicon,
                    "/Home/Applications/Tool.app": .appleSilicon, "/Applications/Script.app": .unknown]
            info = ["/Applications/OldScanner.app": AppBundleInfo(bundleID: "com.old.scanner", name: "OldScanner", version: "2.1"),
                    "/Applications/Label Maker.app": AppBundleInfo(bundleID: "com.label.maker", name: "Label Maker", version: "5"),
                    "/Applications/Utilities/Font Tool.app": AppBundleInfo(bundleID: "com.font.tool", name: "Font Tool", version: "1.4"),
                    "/Applications/Safari.app": AppBundleInfo(bundleID: "com.apple.Safari", name: "Safari", version: "26.0")]
            used = ["/Applications/OldScanner.app": now.addingTimeInterval(-100 * 86_400),
                    "/Applications/Label Maker.app": now.addingTimeInterval(-245 * 86_400)]
            translated = ["/Applications/OldScanner.app"]
        }
        /// Runs the oldest waiting background work; a failure, not a crash, when none waits.
        func runNext(file: StaticString = #filePath, line: UInt = #line) {
            guard let work = deferred?.first else { return XCTFail("No background work waits", file: file, line: line) }
            deferred?.removeFirst()
            work()
        }
        func rows() -> [IntelAppsRow] { model.rows }
        func counts() -> [String] { [model.needRosetta, model.runningNow, model.appleSilicon] }
    }

    private static let macOS27Note = "Apple says macOS 27 is the last version with full Rosetta. Apps that need it may stop opening after that. Check each one for an update."

    // MARK: - Criterion 5: the architecture comes from the bundle's executable

    func testTheArchitectureComesFromTheExecutablesCPUTypes() {
        XCTAssertEqual(AppArchitecture.of([Self.x86_64]), .intelOnly)
        XCTAssertEqual(AppArchitecture.of([Self.x86_64, Self.i386]), .intelOnly, "Old Intel builds may carry 32-bit code too")
        XCTAssertEqual(AppArchitecture.of([Self.arm64]), .appleSilicon)
        XCTAssertEqual(AppArchitecture.of([Self.x86_64, Self.arm64]), .appleSilicon, "A universal app runs natively")
        XCTAssertEqual(AppArchitecture.of([]), .unknown, "No readable executable: never guessed")
        XCTAssertEqual(AppArchitecture.of([Self.i386]), .unknown, "32-bit only can't open on this macOS at all")
    }

    func testTheLiveReaderNeverReadsAMissingBundle() {
        XCTAssertEqual(AppArchitecture.read("/nonexistent-\(UUID().uuidString)/Nothing.app"), .unknown)
    }

    // MARK: - Criterion 3: the list, counts and Check again

    func testIntelOnlyAppsAreListedWithTheirVersionLastUseAndRunningState() {
        let f = Fake()
        f.controller.start()
        XCTAssertEqual(f.rows(), [
            IntelAppsRow(id: "/Applications/OldScanner.app", name: "OldScanner 2.1", detail: "Intel only · last used 3 months ago", running: true),
            IntelAppsRow(id: "/Applications/Utilities/Font Tool.app", name: "Font Tool 1.4", detail: "Intel only", running: false),
            IntelAppsRow(id: "/Applications/Label Maker.app", name: "Label Maker 5", detail: "Intel only · last used 8 months ago", running: false)],
            "Running first, then by name; apps one level into plain folders; unknown last use isn't guessed")
        XCTAssertEqual(f.counts(), ["3", "1", "4"], "Need Rosetta, running with it now, built for Apple silicon")
        XCTAssertEqual(f.model.note, Self.macOS27Note)
        XCTAssertNil(f.model.empty)
        XCTAssertFalse(f.model.checking)
    }

    func testLastUseReadsAsASentence() {
        let f = Fake()
        f.used["/Applications/Label Maker.app"] = f.now
        f.used["/Applications/OldScanner.app"] = f.now.addingTimeInterval(-86_400)
        f.controller.start()
        XCTAssertEqual(f.rows().map(\.detail), ["Intel only · last used yesterday", "Intel only", "Intel only · last used today"])
    }

    func testAppsRunningWithRosettaFromElsewhereOrByChoiceAreListedToo() {
        let f = Fake()
        f.translated = ["/Applications/Label Maker.app/Contents/Helpers/Print Helper.app", "/Home/Downloads/Old Game.app",
                        "/Applications/Safari.app", "/Home/Downloads/Old Game.app"]
        f.controller.start()
        XCTAssertEqual(f.rows(), [
            IntelAppsRow(id: "/Applications/Label Maker.app", name: "Label Maker 5", detail: "Intel only · last used 8 months ago", running: true),
            IntelAppsRow(id: "/Home/Downloads/Old Game.app", name: "Old Game", detail: "Runs with Rosetta", running: true),
            IntelAppsRow(id: "/Applications/Safari.app", name: "Safari 26.0", detail: "Set to open using Rosetta", running: true),
            IntelAppsRow(id: "/Applications/Utilities/Font Tool.app", name: "Font Tool 1.4", detail: "Intel only", running: false),
            IntelAppsRow(id: "/Applications/OldScanner.app", name: "OldScanner 2.1", detail: "Intel only · last used 3 months ago", running: false)],
            "A running helper counts for its app; an app from elsewhere is listed once, by macOS's name; a universal app set to use Rosetta too")
        XCTAssertEqual(f.counts(), ["3", "3", "4"], "An app from elsewhere isn't known to be Intel-only, only to run with Rosetta")
    }

    func testNothingIsReadFromAnAppRunningElsewhere() {
        let f = Fake()
        f.translated = ["/Home/Downloads/Old Game.app", "/Volumes/Stick/Tool.app"]
        f.controller.start()
        f.watcher?()
        XCTAssertEqual(f.rows().filter(\.running).map(\.name), ["Old Game", "Tool"])
        XCTAssertNil(f.controller.icon("/Home/Downloads/Old Game.app"), "macOS's own icon, none in this fake")
        XCTAssertEqual(f.readPaths.filter { !$0.hasPrefix("/Applications/") && !$0.hasPrefix("/Home/Applications/") }, [],
                       "Folders macOS protects (Downloads, other disks) are never read, so no permission prompt")
    }

    func testHelpersOfAnAppSetToUseRosettaFoldIntoIt() {
        let f = Fake()
        f.translated = ["/Applications/Safari.app/Contents/Helpers/Web Helper.app", "/Applications/Safari.app",
                        "/Applications/Safari.app/Contents/Helpers/GPU Helper.app"]
        f.controller.start()
        XCTAssertEqual(f.rows().filter(\.running).map(\.name), ["Safari 26.0"])
        XCTAssertEqual(f.model.runningNow, "1")
    }

    func testAnAppFromElsewhereLeavesTheListWhenItQuits() {
        let f = Fake()
        f.translated = ["/Home/Downloads/Old Game.app"]
        f.controller.start()
        XCTAssertTrue(f.rows().contains { $0.id == "/Home/Downloads/Old Game.app" })
        f.translated = []
        f.watcher?()
        XCTAssertFalse(f.rows().contains { $0.id == "/Home/Downloads/Old Game.app" })
        XCTAssertEqual(f.model.runningNow, "0")
    }

    func testWithNoIntelAppsThePageSaysSo() {
        let f = Fake()
        f.arch = f.arch.mapValues { $0 == .intelOnly ? .appleSilicon : $0 }
        f.translated = []
        f.controller.start()
        XCTAssertEqual(f.rows(), [])
        XCTAssertEqual(f.model.empty, "All your apps are built for Apple silicon.")
        XCTAssertEqual(f.counts(), ["0", "0", "7"])
    }

    func testTheNoteChangesWhenRosettaIsMissingOrTheMacHasAnIntelChip() {
        let missing = Fake()
        missing.rosetta = false
        missing.controller.start()
        XCTAssertEqual(missing.model.note, "Rosetta isn't installed, so these apps can't open.")

        let nothingToOpen = Fake()
        nothingToOpen.rosetta = false
        nothingToOpen.arch = nothingToOpen.arch.mapValues { $0 == .intelOnly ? .appleSilicon : $0 }
        nothingToOpen.translated = []
        nothingToOpen.controller.start()
        XCTAssertEqual(nothingToOpen.model.note, Self.macOS27Note, "No app needs it, so its absence changes nothing")

        let intel = Fake()
        intel.silicon = false
        intel.controller.start()
        XCTAssertEqual(intel.model.note, "This Mac has an Intel chip, so these apps run without Rosetta here.")
        XCTAssertEqual(intel.model.runningNow, "0", "Every app runs natively on an Intel Mac, none with Rosetta")
        XCTAssertFalse(intel.rows().contains { $0.running })
        XCTAssertEqual(intel.translatedReads, 0)
    }

    func testCheckingShowsProgressAndCheckAgainReadsEverythingAgain() {
        let f = Fake()
        f.deferred = []
        f.controller.start()
        XCTAssertTrue(f.model.checking)
        XCTAssertEqual(f.model.empty, "Checking your apps…")
        XCTAssertEqual(f.counts(), ["—", "—", "—"])
        f.controller.checkAgain()
        XCTAssertEqual(f.deferred?.count, 1, "One check at a time")
        f.runNext()
        XCTAssertFalse(f.model.checking)
        XCTAssertEqual(f.rows().count, 3)

        f.arch["/Applications/Label Maker.app"] = .appleSilicon
        let reads = f.archReads
        f.controller.checkAgain()
        XCTAssertTrue(f.model.checking)
        XCTAssertEqual(f.rows().count, 3, "The last result stays while checking")
        XCTAssertNil(f.model.empty)
        f.runNext()
        XCTAssertGreaterThan(f.archReads, reads)
        XCTAssertEqual(f.rows().map(\.name), ["OldScanner 2.1", "Font Tool 1.4"], "An updated app leaves the list")
        XCTAssertEqual(f.counts(), ["2", "1", "5"])
    }

    func testAppsOpeningOrQuittingUpdateTheRunningStateWithoutCheckingAgain() {
        let f = Fake()
        f.controller.start()
        let reads = f.archReads
        XCTAssertNotNil(f.watcher, "Follows apps opening and quitting while shown")
        f.translated = ["/Applications/Utilities/Font Tool.app"]
        f.watcher?()
        XCTAssertEqual(f.rows().map(\.name), ["Font Tool 1.4", "Label Maker 5", "OldScanner 2.1"])
        XCTAssertEqual(f.rows().map(\.running), [true, false, false])
        XCTAssertEqual(f.model.runningNow, "1")
        XCTAssertEqual(f.archReads, reads, "Only the running apps are read again")

        f.controller.stop()
        XCTAssertEqual(f.watchStops, 1)
        XCTAssertNil(f.watcher)
    }

    func testACheckFinishingAfterThePageClosedIsDropped() {
        let f = Fake()
        f.deferred = []
        f.controller.start()
        f.controller.stop()
        f.controller.start()
        XCTAssertEqual(f.deferred?.count, 2, "Opening again checks again")
        f.runNext()
        XCTAssertTrue(f.model.checking, "The older check's result is dropped")
        XCTAssertEqual(f.rows(), [])
        f.runNext()
        XCTAssertFalse(f.model.checking)
        XCTAssertEqual(f.rows().count, 3)
    }

    func testShowInFinderRevealsTheListedApp() {
        let f = Fake()
        f.controller.start()
        f.controller.reveal("/Applications/Label Maker.app")
        f.controller.reveal("/Applications/Not Listed.app")
        XCTAssertEqual(f.revealed, ["/Applications/Label Maker.app"], "Only an app on the list")
    }

    // MARK: - Criteria 1 and 2: the card and the page

    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func shown(_ view: NSView) -> [NSView] { all(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
    private func find(_ view: NSView, _ id: String) -> NSView? { shown(view).first { $0.accessibilityIdentifier() == id } }
    private func text(_ view: NSView, _ id: String) -> String? { (find(view, id) as? NSTextField)?.stringValue }
    private func press(_ button: NSButton?) {
        guard let button, let action = button.action, let target = button.target as? NSObject else { return XCTFail("No button") }
        _ = target.perform(action, with: button)
    }
    private func page(_ f: Fake) -> (ExtensionsView, NSWindow) {
        let view = ExtensionsView(suggest: {}, intelApps: { f.environment })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.attach()
        window.layoutIfNeeded()
        return (view, window)
    }

    func testTheGalleryHasAFreeIntelAppsCard() throws {
        let f = Fake()
        let (view, window) = page(f); defer { view.detach(); window.close() }
        let card = try XCTUnwrap(find(view, "extensions.card.intelApps"))
        let words = all(card).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(words.contains("Intel Apps") && words.contains("Find apps that still need Rosetta."), "\(words)")
        XCTAssertNil(all(card).first { $0.accessibilityIdentifier() == "extensions.intelApps.pro" }, "Free, no Pro tag")
        XCTAssertEqual(card.accessibilityLabel(), "Intel Apps")
        let icon = try XCTUnwrap(all(card).compactMap { $0 as? NSImageView }.first)
        func symbol(_ image: NSImage) -> Data? {
            image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [.black])))?.tiffRepresentation
        }
        let cpu = try XCTUnwrap(NSImage(systemSymbolName: "cpu", accessibilityDescription: nil))
        XCTAssertEqual(icon.image.flatMap(symbol), symbol(cpu))
        let open = try XCTUnwrap(find(view, "extensions.intelApps.open") as? NSButton)
        XCTAssertEqual(open.title, "Open")
        XCTAssertEqual(f.archReads, 0, "The gallery reads nothing")
        // Five cards share the page's width without squeezing a button.
        for id in ["downloads", "smartPower", "driveHealth", "intelApps", "idea"] {
            let card = try XCTUnwrap(find(view, "extensions.card.\(id)"))
            let frame = card.convert(card.bounds, to: view)
            XCTAssertGreaterThanOrEqual(frame.width, 200, "\(id) is \(frame.width) wide")
            XCTAssertLessThanOrEqual(frame.maxX, view.bounds.width - 31, id)
            for button in all(card).compactMap({ $0 as? NSButton }) {
                XCTAssertLessThanOrEqual(button.convert(button.bounds, to: card).maxX, card.bounds.width - 15, "\(id) button fits")
            }
        }
    }

    func testThePageShowsTheNoteCountsAndList() throws {
        let f = Fake()
        let (view, window) = page(f); defer { view.detach(); window.close() }
        press(find(view, "extensions.intelApps.open") as? NSButton)
        window.layoutIfNeeded()
        XCTAssertTrue(find(view, "extensions.gallery") == nil, "The page replaces the gallery")
        XCTAssertEqual((find(view, "intelApps.back") as? NSButton)?.title, "Extensions")
        XCTAssertEqual(text(view, "intelApps.title"), "Intel Apps")
        XCTAssertEqual(text(view, "intelApps.subtitle"), "Apps built for Intel Macs run through Rosetta.")
        XCTAssertEqual(text(view, "intelApps.note"), Self.macOS27Note)
        XCTAssertEqual(["need", "running", "native"].map { text(view, "intelApps.tile.\($0).label") },
                       ["Need Rosetta", "Running with it now", "Built for Apple silicon"])
        XCTAssertEqual(["need", "running", "native"].map { text(view, "intelApps.tile.\($0).value") }, ["3", "1", "4"])
        XCTAssertEqual((0..<3).map { text(view, "intelApps.row.\($0).name") }, ["OldScanner 2.1", "Font Tool 1.4", "Label Maker 5"])
        XCTAssertEqual(text(view, "intelApps.row.0.detail"), "Intel only · last used 3 months ago")
        XCTAssertNotNil(find(view, "intelApps.row.0.running"), "Running now badge")
        XCTAssertNil(find(view, "intelApps.row.1.running"))
        XCTAssertNil(find(view, "intelApps.empty"))
        XCTAssertEqual(text(view, "intelApps.footer"), "Checks Applications and your own Applications folder.")
        let reveal = try XCTUnwrap(find(view, "intelApps.row.2.reveal") as? NSButton)
        XCTAssertEqual(reveal.title, "Show in Finder")
        press(reveal)
        XCTAssertEqual(f.revealed, ["/Applications/Label Maker.app"])
        // Every row's control lies inside the page, and the rows don't overlap.
        let frames = (0..<3).compactMap { find(view, "intelApps.row.\($0).reveal") }.map { $0.convert($0.bounds, to: view) }
        XCTAssertEqual(frames.count, 3)
        for (a, b) in zip(frames, frames.dropFirst()) { XCTAssertLessThanOrEqual(a.maxY, b.minY) }
        XCTAssertTrue(frames.allSatisfy { $0.maxX <= view.bounds.width - 31 })
    }

    func testCheckAgainBackAndTabOrder() throws {
        let f = Fake()
        let (view, window) = page(f); defer { view.detach(); window.close() }
        press(find(view, "extensions.intelApps.open") as? NSButton)
        window.layoutIfNeeded()
        let reads = f.archReads
        let check = try XCTUnwrap(find(view, "intelApps.check") as? NSButton)
        XCTAssertEqual(check.title, "Check again")
        press(check)
        XCTAssertGreaterThan(f.archReads, reads)

        var chain: [String] = []
        var current: NSView? = find(view, "intelApps.back")
        while let item = current, item.accessibilityIdentifier().hasPrefix("intelApps."), chain.count < 10 {
            chain.append(item.accessibilityIdentifier()); current = item.nextKeyView
        }
        XCTAssertEqual(chain, ["intelApps.back", "intelApps.row.0.reveal", "intelApps.row.1.reveal", "intelApps.row.2.reveal", "intelApps.check"])

        press(find(view, "intelApps.back") as? NSButton)
        XCTAssertNotNil(find(view, "extensions.gallery"))
        XCTAssertNil(find(view, "intelApps.root"))
        XCTAssertEqual(f.watchStops, 1, "Closing the page stops following apps")
    }

    /// Stands in for keyboard focus, which a plain test window gives buttons only with Full Keyboard Access.
    private final class FocusWindow: NSWindow {
        var focused: NSResponder?
        override var firstResponder: NSResponder? { focused }
        override func makeFirstResponder(_ responder: NSResponder?) -> Bool { focused = responder; return true }
    }

    func testFocusOnARowThatGoesMovesToTheLastRowLeft() throws {
        let f = Fake()
        f.translated = ["/Applications/OldScanner.app", "/Home/Downloads/Old Game.app"]
        let view = ExtensionsView(suggest: {}, intelApps: { f.environment })
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.attach(); defer { view.detach(); window.close() }
        view.showIntelApps()
        window.layoutIfNeeded()
        XCTAssertEqual(text(view, "intelApps.row.3.name"), "Label Maker 5")
        let lastRow = try XCTUnwrap(find(view, "intelApps.row.3.reveal"))
        window.focused = lastRow
        f.translated = ["/Applications/OldScanner.app"]
        try XCTUnwrap(f.watcher, "The page follows apps quitting")()
        XCTAssertNil(find(view, "intelApps.row.3.reveal"))
        XCTAssertEqual((window.focused as? NSView)?.accessibilityIdentifier(), "intelApps.row.2.reveal")
        let kept = try XCTUnwrap(find(view, "intelApps.row.0.reveal"))
        window.focused = kept
        f.translated = []
        f.watcher?()
        XCTAssertTrue(window.focused === kept, "A row that stays keeps its focus")
    }

    func testThePageSaysWhenNoAppNeedsRosetta() throws {
        let f = Fake()
        f.arch = f.arch.mapValues { $0 == .intelOnly ? .appleSilicon : $0 }
        f.translated = []
        let (view, window) = page(f); defer { view.detach(); window.close() }
        press(find(view, "extensions.intelApps.open") as? NSButton)
        window.layoutIfNeeded()
        XCTAssertEqual(text(view, "intelApps.empty"), "All your apps are built for Apple silicon.")
        XCTAssertNil(find(view, "intelApps.row.0.name"))
        XCTAssertEqual(find(view, "intelApps.back")?.nextKeyView?.accessibilityIdentifier(), "intelApps.check")
    }

    func testTheWindowOpensIntelAppsFromTheGalleryBeforeTheSuggestion() throws {
        let f = Fake()
        var root: NSView?
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
            intelAppsEnvironment: { f.environment }, suggest: {})
        window.open(); defer { window.shutdown(); runtime.shutdown() }
        window.select(.extensions)
        let shownRoot = try XCTUnwrap(root)
        let open = try XCTUnwrap(find(shownRoot, "extensions.intelApps.open") as? NSButton)
        var key = open.nextKeyView
        for id in ["extensions.smartPower.open", "extensions.screenTools.open", "extensions.suggest"] {
            XCTAssertEqual(key?.accessibilityIdentifier(), id)
            key = key?.nextKeyView
        }
        press(open)
        XCTAssertEqual(text(shownRoot, "intelApps.title"), "Intel Apps")
        XCTAssertEqual(text(shownRoot, "intelApps.row.0.name"), "OldScanner 2.1", "The page checks the window's apps")
    }

    // MARK: - Criterion 4: the Apps page's Intel tag

    func testTheAppsPageTagsIntelOnlyApps() throws {
        let listing = DiskFakeListing()
        listing.root("/Applications")
        listing.folder("/Applications", [listing.dir("OldScanner.app"), listing.dir("Safari.app")])
        listing.folder("/Applications/OldScanner.app", [listing.file("OldScanner", 1_000_000)])
        listing.folder("/Applications/Safari.app", [listing.file("Safari", 9_000_000)])
        listing.root("/Home/Library")
        listing.folder("/Home/Library", [])
        var environment = AppsEnvironment(
            listing: listing, workers: 1, clock: { 0 }, homePath: { "/Home" }, appFolders: { ["/Applications"] },
            bundleInfo: { _ in nil }, lastUsed: { _ in nil }, isRegistered: { _ in false }, now: { Date(timeIntervalSince1970: 1_800_000_000) },
            reveal: { _ in })
        environment.architecture = { $0 == "/Applications/OldScanner.app" ? .intelOnly : .appleSilicon }
        let controller = AppsController(environment: environment, commands: { nil })
        defer { controller.shutdown() }
        controller.attach()
        XCTAssertEqual(controller.view.model?.apps.map(\.name), ["Safari", "OldScanner"])
        XCTAssertEqual(controller.view.model?.apps.map(\.intel), [false, true])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 856, height: 640), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = controller.view
        window.layoutIfNeeded()
        let table = try XCTUnwrap(all(controller.view).first { $0.accessibilityIdentifier() == "apps.list" } as? NSTableView)
        func tag(_ row: Int) -> NSView? {
            all(table.view(atColumn: 0, row: row, makeIfNecessary: true)).first { $0.accessibilityIdentifier() == "apps.list.intel.\(row)" }
        }
        XCTAssertNil(tag(0))
        let badge = try XCTUnwrap(tag(1) as? AppsBadge)
        XCTAssertEqual(badge.text, "Intel")
        XCTAssertEqual(badge.color, .systemYellow)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTableCellView)
        cell.layoutSubtreeIfNeeded()
        let name = try XCTUnwrap(cell.textField)
        XCTAssertGreaterThanOrEqual(badge.frame.minX, name.frame.minX + (name.attributedStringValue.size().width), "Beside the name, not over it")
        XCTAssertLessThanOrEqual(badge.frame.maxX, cell.bounds.width)
    }
}

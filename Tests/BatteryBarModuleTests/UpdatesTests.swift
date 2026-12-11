import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Sales task 5: updates through Sparkle. Owner choices: a Check for Updates button
/// above Settings in the sidebar and above Settings… in the menus, and the automatic
/// check in the Startup card. The window, menus and Settings talk to a fake updater;
/// nothing here reaches the network, Sparkle or the owner's preferences.
final class UpdatesTests: XCTestCase {
    final class FakeUpdates: AppUpdates {
        var automaticallyChecks = true
        var canCheck = true
        var updateFound = false
        var checks = 0
        private var observers: [UInt64: () -> Void] = [:]
        private var next: UInt64 = 0
        func checkNow() { checks += 1 }
        func observe(_ changed: @escaping () -> Void) -> UInt64 { next += 1; observers[next] = changed; return next }
        func removeObserver(_ token: UInt64) { observers[token] = nil }
        /// Sparkle changed something on its own.
        func changed() { observers.values.forEach { $0() } }
    }
    private final class Fixture {
        let updates = FakeUpdates()
        var root: NSView?
        var window: MainWindowController!
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })

        init(bound: Bool = true) {
            window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 },
                showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() })
            if bound { window.bindUpdates(updates) }
            window.open()
        }
        func cleanup() { window.shutdown(); runtime.shutdown() }
    }

    private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
    private func find(_ f: Fixture, _ id: String) -> NSView? {
        all(f.root).first { $0.accessibilityIdentifier() == id && !$0.isHiddenOrHasHiddenAncestor }
    }
    private func press(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) {
        guard let action = button.action, let target = button.target as? NSObject else {
            return XCTFail("\(button.title) does nothing", file: file, line: line)
        }
        _ = target.perform(action, with: button)
    }
    private func updateButton(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton {
        try XCTUnwrap(find(f, "sidebar.updates") as? NSButton, "No Check for Updates in the sidebar", file: file, line: line)
    }

    // MARK: - Criterion 2: the sidebar button above Settings

    func testTheSidebarOffersCheckForUpdatesRightAboveSettings() throws {
        let f = Fixture(); defer { f.cleanup() }
        let button = try updateButton(f)
        XCTAssertEqual(button.title, "Check for Updates")
        XCTAssertEqual(button.accessibilityLabel(), "Check for Updates")
        XCTAssertTrue(button.isEnabled)
        let root = try XCTUnwrap(f.root)
        root.frame = NSRect(x: 0, y: 0, width: 940, height: 620)
        root.layoutSubtreeIfNeeded()
        let settings = try XCTUnwrap(find(f, "sidebar.item.\(WindowPage.settings.rawValue)"))
        let mine = button.convert(button.bounds, to: root), theirs = settings.convert(settings.bounds, to: root)
        XCTAssertFalse(mine.intersects(theirs))
        XCTAssertEqual(mine.midX, theirs.midX, accuracy: 1, "In line with Settings")
        // Flipped or not, the button sits next to Settings on its upper side.
        let gap = root.isFlipped ? theirs.minY - mine.maxY : mine.minY - theirs.maxY
        XCTAssertGreaterThanOrEqual(gap, 0, "Above Settings")
        XCTAssertLessThanOrEqual(gap, 12, "Right above Settings")
        XCTAssertTrue(settings.nextKeyView === button, "Tab goes on from Settings to the button")
        press(button)
        XCTAssertEqual(f.updates.checks, 1, "The button looks for an update")
    }

    func testTheButtonSaysUpdateAvailableWhenADailyCheckFoundOne() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.updates.updateFound = true
        f.updates.changed()
        let button = try updateButton(f)
        XCTAssertEqual(button.title, "Update Available")
        XCTAssertEqual(button.accessibilityLabel(), "Update Available")
        XCTAssertEqual((button as? SidebarNavButton)?.dot, true, "A blue dot follows the title")
        press(button)
        XCTAssertEqual(f.updates.checks, 1, "Clicking it shows the update")
        f.updates.updateFound = false
        f.updates.changed()
        XCTAssertEqual(button.title, "Check for Updates", "Back once the update was looked at")
        XCTAssertEqual((button as? SidebarNavButton)?.dot, false)
    }

    /// Owner try of #178: after a click the button looked like the selected page, its bold title
    /// touched the edge, and the dot sat on the last letter of "Update Available".
    func testAClickedButtonDoesNotLookSelectedAndTheDotClearsTheTitle() throws {
        let f = Fixture(); defer { f.cleanup() }
        let button = try XCTUnwrap(try updateButton(f) as? SidebarNavButton)
        let root = try XCTUnwrap(f.root)
        root.frame = NSRect(x: 0, y: 0, width: 940, height: 620)
        root.layoutSubtreeIfNeeded()
        button.performClick(nil)
        XCTAssertEqual(f.updates.checks, 1)
        XCTAssertEqual(button.state, .off, "Not drawn like the selected page after a click")
        XCTAssertTrue(button.bounds.contains(button.titleFrame), "Check for Updates fits in the button")
        f.updates.updateFound = true
        f.updates.changed()
        let dot = try XCTUnwrap(button.dotFrame)
        XCTAssertFalse(dot.intersects(button.titleFrame), "The dot doesn't cover the title")
        XCTAssertTrue(button.bounds.contains(dot), "The dot is inside the button")
    }

    func testTheButtonWaitsWhileACheckIsUnderWay() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.updates.canCheck = false
        f.updates.changed()
        XCTAssertFalse(try updateButton(f).isEnabled)
        f.updates.canCheck = true
        f.updates.changed()
        XCTAssertTrue(try updateButton(f).isEnabled)
    }

    func testWithoutAnUpdaterThereIsNoButton() {
        let f = Fixture(bound: false); defer { f.cleanup() }
        XCTAssertNil(find(f, "sidebar.updates"))
    }

    func testNothingInTheSidebarOverlapsInTheSmallestWindow() throws {
        let f = Fixture(); defer { f.cleanup() }
        let root = try XCTUnwrap(f.root)
        root.frame = NSRect(x: 0, y: 0, width: 940, height: 620)
        root.layoutSubtreeIfNeeded()
        let ids = ["sidebar.item.\(WindowPage.alerts.rawValue)", "sidebar.taskstrip", "sidebar.updates",
                   "sidebar.item.\(WindowPage.settings.rawValue)"]
        let frames = ids.compactMap { id in find(f, id).map { (id, $0.convert($0.bounds, to: root)) } }
        XCTAssertGreaterThanOrEqual(frames.count, 3, "Alerts, the update button and Settings are shown")
        for (i, a) in frames.enumerated() {
            for b in frames[(i + 1)...] {
                XCTAssertFalse(a.1.intersects(b.1), "\(a.0) overlaps \(b.0)")
            }
            XCTAssertTrue(root.bounds.contains(a.1), "\(a.0) is inside the window")
        }
    }

    /// The sidebar has no room for the task strip as well at 940×620 (Codex review of #178).
    /// The live window never shows it; wiring a real task into it means re-fitting the footer first.
    func testTheLiveWindowKeepsTheTaskStripHiddenNextToTheButton() throws {
        let f = Fixture(); defer { f.cleanup() }
        let strip = try XCTUnwrap(all(f.root).first { $0.accessibilityIdentifier() == "sidebar.taskstrip" })
        let message = "A shown task strip overlaps Alerts at 940×620: re-fit the sidebar footer before wiring a task"
        XCTAssertNotNil(find(f, "sidebar.updates"))
        XCTAssertTrue(strip.isHiddenOrHasHiddenAncestor, message)
        f.updates.updateFound = true
        f.updates.changed()
        XCTAssertTrue(strip.isHiddenOrHasHiddenAncestor, message)
        f.window.close()
        f.window.open()
        XCTAssertTrue(strip.isHiddenOrHasHiddenAncestor, message)
    }

    // MARK: - Criterion 3: the automatic check in the Startup card

    func testTheStartupCardTurnsTheDailyCheckOnAndOff() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.window.openSettings()
        let box = try XCTUnwrap(find(f, "settings.updates.auto") as? NSButton, "No automatic-check box")
        XCTAssertEqual(box.title, "Check for updates automatically")
        var parent = box.superview
        while let view = parent, view.accessibilityIdentifier() != "settings.card.startup" { parent = view.superview }
        XCTAssertNotNil(parent, "The box is in the Startup card")
        XCTAssertEqual(box.state, .on)
        box.state = .off
        press(box)
        XCTAssertFalse(f.updates.automaticallyChecks, "Turned off")
        f.updates.automaticallyChecks = true
        f.updates.changed()
        XCTAssertEqual(box.state, .on, "A change made in Sparkle's own window reaches Settings")
    }

    func testWithoutAnUpdaterTheStartupCardHasNoBox() {
        let f = Fixture(bound: false); defer { f.cleanup() }
        f.window.openSettings()
        XCTAssertNotNil(find(f, "settings.card.startup"))
        XCTAssertNil(find(f, "settings.updates.auto"))
    }

    // MARK: - Criterion 2: the menus

    private func updateItem(_ menu: NSMenu, file: StaticString = #filePath, line: UInt = #line) throws -> NSMenuItem {
        menu.delegate?.menuNeedsUpdate?(menu)
        let titles = menu.items.map(\.title)
        let index = try XCTUnwrap(titles.firstIndex { $0 == "Check for Updates…" || $0 == "Update Available…" },
                                  "No update item in \(titles)", file: file, line: line)
        XCTAssertEqual(titles[index - 1], "About Haris", file: file, line: line)
        XCTAssertEqual(titles[index + 1], "Contact Support…", file: file, line: line)
        return menu.items[index]
    }
    private func menus(_ updates: FakeUpdates, _ runtime: MenuMonitoringRuntime) -> (menus: [NSMenu], stop: () -> Void) {
        let separate = AppDelegate.makeModules(driver: runtime, identify: nil).map {
            ModuleController(module: $0, runtime: runtime, ui: ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in }),
                             updates: { updates })
        }
        let combined = CombinedStatusItemController(modules: AppDelegate.makeModules(driver: runtime, identify: nil), runtime: runtime,
            ui: .init(setVisible: { _ in }, apply: { _, _ in }),
            actions: .init(openMainWindow: {}, openSettings: {}, refreshAll: {}, quit: {}, updates: { updates }))
        return (separate.map(\.statusMenu) + [combined.menu], { separate.forEach { $0.shutdown() }; combined.shutdown() })
    }

    func testEveryMenuOffersCheckForUpdatesAboveSettings() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let updates = FakeUpdates()
        let (all, stop) = menus(updates, runtime); defer { stop() }
        XCTAssertEqual(all.count, 8)
        for menu in all {
            let item = try updateItem(menu)
            XCTAssertEqual(item.title, "Check for Updates…")
            XCTAssertTrue(item.isEnabled)
            guard let action = item.action, let target = item.target as? NSObject else { XCTFail("Does nothing"); continue }
            _ = target.perform(action, with: item)
        }
        XCTAssertEqual(updates.checks, 8)
        updates.updateFound = true
        updates.canCheck = false
        for menu in all {
            let item = try updateItem(menu)
            XCTAssertEqual(item.title, "Update Available…")
            XCTAssertFalse(item.isEnabled, "Waits while a check is under way")
        }
        updates.canCheck = true
        stop()
        for menu in all {
            XCTAssertFalse(try updateItem(menu).isEnabled, "Nothing to check once Haris is quitting")
        }
    }

    // MARK: - Criterion 1: when Sparkle shows a found update itself

    func testADailyFindLightsTheButtonUnlessSparkleShowsItRightAway() {
        XCTAssertTrue(UpdateNotice.sparkleShowsScheduledUpdate(immediateFocus: true), "Right after Haris starts")
        XCTAssertFalse(UpdateNotice.sparkleShowsScheduledUpdate(immediateFocus: false), "Otherwise no window pops up")
        var notice = UpdateNotice()
        notice.willShow(userInitiated: false, shownBySparkle: false)
        XCTAssertTrue(notice.found)
        notice.userLooked()
        XCTAssertFalse(notice.found)
        notice.willShow(userInitiated: false, shownBySparkle: false)
        notice.sessionEnded()
        XCTAssertFalse(notice.found)
        notice.willShow(userInitiated: true, shownBySparkle: false)
        XCTAssertFalse(notice.found, "A check the user asked for shows its answer at once")
        notice.willShow(userInitiated: false, shownBySparkle: true)
        XCTAssertFalse(notice.found, "Sparkle already showed it")
    }

    // MARK: - Criterion 4: only the launched app ever makes the real updater

    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private func swiftFiles(_ folder: String) -> [URL] {
        let enumerator = FileManager.default.enumerator(at: repo.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        return (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
    }

    func testOnlyOneFileTalksToSparkleAndOnlyTheLaunchMakesIt() throws {
        // Split, so this file doesn't find itself.
        let importLine = "import " + "Sparkle", making = "SparkleUpdates" + "("
        var importers: [String] = [], makers: [String] = []
        for file in swiftFiles("Sources") + swiftFiles("Tests") {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(importLine) { importers.append(file.lastPathComponent) }
            if text.contains(making) { makers.append(file.lastPathComponent) }
        }
        XCTAssertEqual(importers, ["SparkleUpdates.swift"])
        XCTAssertEqual(makers, ["AppDelegate.swift"])
        let app = try String(contentsOf: repo.appendingPathComponent("Sources/BatteryBar/AppDelegate.swift"), encoding: .utf8)
        let launch = try XCTUnwrap(app.range(of: "func applicationDidFinishLaunching"))
        XCTAssertGreaterThan(try XCTUnwrap(app.range(of: making)).lowerBound, launch.lowerBound,
                             "Made only in the live launch, never in the injected composition tests use")
    }

    // MARK: - Criterion 1 and 5: what build.sh writes into the app

    private func run(_ script: String, _ arguments: [String], env: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = repo.appendingPathComponent(script)
        process.arguments = arguments
        process.currentDirectoryURL = repo
        // No swift on PATH: printing the settings must never build.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()].merging(env) { $1 }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out; process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self) + String(decoding: errors, as: UTF8.self))
    }
    private func plist(_ env: [String: String] = [:]) throws -> [String: Any] {
        let result = try run("build.sh", ["--plist-only"], env: env)
        XCTAssertEqual(result.status, 0, result.output)
        let data = Data(result.output.utf8)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], result.output)
    }

    func testTheAppTellsSparkleWhereToLookAndHowCarefully() throws {
        let info = try plist()
        XCTAssertEqual(info["SUFeedURL"] as? String, "https://haris.bysamra.com/appcast.xml", "A fixed address that never changes")
        let key = try XCTUnwrap(info["SUPublicEDKey"] as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32, "The owner's EdDSA public key")
        XCTAssertEqual(info["SUEnableAutomaticChecks"] as? Bool, true, "On from the start, no question asked")
        XCTAssertEqual(info["SUScheduledCheckInterval"] as? Int, 86_400, "About once a day")
        XCTAssertEqual(info["SUAllowsAutomaticUpdates"] as? Bool, false, "Nothing installs without a click")
        XCTAssertEqual(info["SUEnableSystemProfiling"] as? Bool, false, "Nothing about the Mac is sent")
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "com.bysamra.Haris")
    }

    func testTheReleaseVersionIs200() throws {
        let info = try plist()
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "2.0.0", "Release 2.0: Haris becomes free for everyone (D-057)")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "2.0.0", "Sparkle compares this build number")
    }

    func testTheReleaseBuildIsNewerThanThePublished150ForSparkle() throws {
        let info = try plist()
        let build = try XCTUnwrap(info["CFBundleVersion"] as? String)
        // The published 1.5.0 used CFBundleVersion "1.5.0" (1.4.0, 1.3.0, 1.2.0 and
        // 1.1.0 before it used theirs). Compare numeric components, not a decimal number or a
        // lexicographic string.
        XCTAssertNotNil(build.range(of: #"^[0-9]+(?:\.[0-9]+){0,2}$"#, options: .regularExpression),
                        "The release build must be a numeric bundle version: \(build)")
        XCTAssertTrue(build.compare("1.5.0", options: .numeric) == .orderedDescending,
                      "CFBundleVersion \(build) must be higher than the published 1.5.0 build")
    }

    func testALocalTryCanUseATestFeedAndVersion() throws {
        let info = try plist(["HARIS_FEED": "http://127.0.0.1:8000/appcast.xml", "HARIS_VERSION": "1.0.2"])
        XCTAssertEqual(info["SUFeedURL"] as? String, "http://127.0.0.1:8000/appcast.xml")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "1.0.2")
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "1.0.2")
        let bad = try run("build.sh", ["--plist-only"], env: ["HARIS_VERSION": "1.0.1</string>"])
        XCTAssertNotEqual(bad.status, 0, "Only plain version numbers")
        let elsewhere = try run("build.sh", ["--plist-only"], env: ["HARIS_FEED": "http://example.com/appcast.xml"])
        XCTAssertNotEqual(elsewhere.status, 0, "A test feed lives on this Mac only")
    }

    func testTheAppCarriesSparkleAndItsNotice() throws {
        let build = try String(contentsOf: repo.appendingPathComponent("build.sh"), encoding: .utf8)
        XCTAssertTrue(build.contains("Contents/Frameworks/Sparkle.framework"), "Sparkle is inside the app")
        XCTAssertTrue(build.contains("@executable_path/../Frameworks"), "Haris finds it there")
        XCTAssertTrue(build.contains(#"cp "Third-Party Notices.txt" "$APP/Contents/Resources/""#))
        let dmg = try String(contentsOf: repo.appendingPathComponent("make-dmg.sh"), encoding: .utf8)
        XCTAssertTrue(dmg.contains(#"cp "Third-Party Notices.txt" "$STAGING/""#), "The DMG holds the notices")
        let notices = try String(contentsOf: repo.appendingPathComponent("Third-Party Notices.txt"), encoding: .utf8)
        let flat = { (s: String) in s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        for phrase in ["Sparkle", "Andy Matuschak", "Permission is hereby granted", "bsdiff", "ed25519"] {
            XCTAssertTrue(flat(notices).contains(phrase), "The notices should include: \(phrase)")
        }
    }

    // MARK: - Criterion 5: the appcast a release publishes

    func testTheAppcastNamesTheVersionItsSignatureAndWhereToGetIt() throws {
        let result = try run("make-appcast.sh", ["1.0.1", #"sparkle:edSignature="QUJDREVGRw==" length="1234""#])
        XCTAssertEqual(result.status, 0, result.output)
        let xml = try XMLDocument(xmlString: result.output)
        let item = try XCTUnwrap(try xml.nodes(forXPath: "/rss/channel/item").first as? XMLElement)
        let child = { (name: String) in item.elements(forName: name).first?.stringValue }
        XCTAssertEqual(child("sparkle:version"), "1.0.1")
        XCTAssertEqual(child("sparkle:shortVersionString"), "1.0.1")
        XCTAssertEqual(child("sparkle:minimumSystemVersion"), "13.0.0")
        let enclosure = try XCTUnwrap(item.elements(forName: "enclosure").first)
        XCTAssertEqual(enclosure.attribute(forName: "url")?.stringValue, "https://haris.bysamra.com/download/Haris-1.0.1.zip")
        XCTAssertEqual(enclosure.attribute(forName: "sparkle:edSignature")?.stringValue, "QUJDREVGRw==")
        XCTAssertEqual(enclosure.attribute(forName: "length")?.stringValue, "1234")
        let local = try run("make-appcast.sh", ["1.0.1", #"sparkle:edSignature="QUJD" length="9""#, "http://127.0.0.1:8000"])
        XCTAssertEqual(local.status, 0, local.output)
        XCTAssertTrue(local.output.contains(#"url="http://127.0.0.1:8000/Haris-1.0.1.zip""#), local.output)
    }

    /// 1.1.1 T6: the update window shows that version's own notes page from the same site.
    func testTheAppcastLinksThatVersionsReleaseNotes() throws {
        for (folder, notes) in [(nil, "https://haris.bysamra.com/releases/1.0.1.html"),
                                ("http://127.0.0.1:8000", "http://127.0.0.1:8000/releases/1.0.1.html")] {
            let result = try run("make-appcast.sh", ["1.0.1", #"sparkle:edSignature="QUJD" length="9""#] + (folder.map { [$0] } ?? []))
            XCTAssertEqual(result.status, 0, result.output)
            let xml = try XMLDocument(xmlString: result.output)
            let item = try XCTUnwrap(try xml.nodes(forXPath: "/rss/channel/item").first as? XMLElement)
            XCTAssertEqual(item.elements(forName: "sparkle:releaseNotesLink").map(\.stringValue), [notes], "\(folder ?? "site")")
        }
    }

    func testTheAppcastRefusesAnythingButASignatureFromSignUpdate() throws {
        for (version, signature) in [("1.0.1", #"sparkle:edSignature="QUJD" length="12"/><evil"#),
                                     ("1.0.1", "no signature"), ("1.0.1<", #"sparkle:edSignature="QUJD" length="12""#)] {
            let result = try run("make-appcast.sh", [version, signature])
            XCTAssertNotEqual(result.status, 0, "\(version) \(signature)")
            XCTAssertFalse(result.output.contains("<rss"), result.output)
        }
        for folder in ["https://haris.example.com/download", "http://192.168.1.5:8000", "https://haris.bysamra.com.evil.net"] {
            let result = try run("make-appcast.sh", ["1.0.1", #"sparkle:edSignature="QUJD" length="12""#, folder])
            XCTAssertNotEqual(result.status, 0, folder)
            XCTAssertFalse(result.output.contains("<rss"), result.output)
        }
    }

    // MARK: - Criterion 6: the agreement says what a check sends

    func testTheAgreementSaysWhatAnUpdateCheckSends() throws {
        let eula = try String(contentsOf: repo.appendingPathComponent("EULA.txt"), encoding: .utf8)
        let flat = eula.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        for phrase in ["haris.bysamra.com", "about once a day", "Haris's name and version", "only when you click Install",
                       "Startup card in Settings"] {
            XCTAssertTrue(flat.contains(phrase), "the agreement should say: \(phrase)")
        }
    }
}

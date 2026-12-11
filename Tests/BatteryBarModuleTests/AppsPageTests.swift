import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
@testable import BatteryBar

/// Task 8 (Issue140): the Apps page, step 1, read-only. Synthetic apps, bundle
/// information and file system only; never the owner's real apps or files.
final class AppsPageTests: XCTestCase {
    private static let gb: UInt64 = 1_000_000_000
    private static let mb: UInt64 = 1_000_000

    private final class Fixture {
        let listing = DiskFakeListing()
        var info: [String: AppBundleInfo] = [:]
        var used: [String: Date] = [:]
        var registered: Set<String> = []
        var revealed: [String] = []
        var infoReads = 0
        var iconReads = 0
        var deferred: [() -> Void]?
        /// When set, background work runs here and main-thread work on the main queue.
        var background: ((@escaping () -> Void) -> Void)?
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var owner: (any TopbarCommands)?
        lazy var environment = AppsEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" },
            appFolders: { ["/Applications", "/Home/Applications"] },
            bundleInfo: { [unowned self] in infoReads += 1; return info[$0] }, lastUsed: { [unowned self] in used[$0] },
            isRegistered: { [unowned self] in registered.contains($0) }, now: { [unowned self] in now },
            reveal: { [unowned self] in revealed.append($0) },
            icon: { [unowned self] _ in iconReads += 1; return nil },
            inBackground: { [unowned self] work in
                if let background { background(work) } else if deferred != nil { deferred!.append(work) } else { work() }
            },
            onMain: { [unowned self] work in if background != nil { DispatchQueue.main.async(execute: work) } else { work() } })
        lazy var controller = AppsController(environment: environment, commands: { [unowned self] in owner })
        var window: MainWindowController?
        var root: NSView?

        /// Four apps, their files in the home Library, and files left by Spotify (removed).
        init(containersDenied: Bool = false, xcodeDenied: Bool = false, shipItDenied: Bool = false,
             utilitiesDenied: Bool = false, withBeta: Bool = false, withSecondFolder: Bool = false) {
            let gb = AppsPageTests.gb, mb = AppsPageTests.mb
            listing.root("/Applications")
            listing.folder("/Applications", [listing.dir("Slack.app"), listing.dir("Xcode.app"), listing.dir("Utilities"),
                                             listing.file("notes.txt", 1_000), listing.link("Link.app")]
                                            + (withBeta ? [listing.dir("SlackBeta.app"), listing.dir("Zed.app")] : []))
            listing.folder("/Applications/Zed.app", [listing.file("Zed", 1 * mb)])
            listing.folder("/Applications/SlackBeta.app", [listing.file("SlackBeta", 100 * mb)])
            listing.folder("/Applications/Slack.app", [listing.dir("Contents")])
            listing.folder("/Applications/Slack.app/Contents", [listing.file("Slack", 500 * mb)])
            if xcodeDenied { listing.fail("/Applications/Xcode.app", .denied) }
            else { listing.folder("/Applications/Xcode.app", [listing.file("Xcode", 11 * gb)]) }
            listing.folder("/Applications/Utilities", [listing.dir("Console.app")])
            if utilitiesDenied { listing.fail("/Applications/Utilities", .denied) }
            if withSecondFolder {
                listing.folder("/Applications", [listing.dir("Slack.app"), listing.dir("Xcode.app"), listing.dir("Utilities"), listing.dir("Zfolder")])
                listing.folder("/Applications/Zfolder", [])
            }
            listing.folder("/Applications/Utilities/Console.app", [listing.file("Console", 10 * mb)])
            listing.root("/Home/Applications")
            listing.folder("/Home/Applications", [listing.dir("Tool.app")])
            listing.folder("/Home/Applications/Tool.app", [listing.file("Tool", 2 * mb)])

            let library = "/Home/Library"
            listing.root(library)
            listing.folder(library, ["Caches", "Preferences", "Application Support", "Containers", "Saved Application State"].map { listing.dir($0) })
            listing.folder(library + "/Caches", [listing.dir("com.tinyspeck.slackmacgap"), listing.dir("com.tinyspeck.slackmacgap.ShipIt"),
                                                 listing.dir("com.apple.Safari"), listing.dir("com.spotify.client"),
                                                 listing.dir("us.zoom.xos.ShipIt")]
                                                + (withBeta ? [listing.dir("com.tinyspeck.slackmacgap.beta")] : []))
            listing.folder(library + "/Caches/us.zoom.xos.ShipIt", [listing.file("update", 7 * mb)])
            listing.folder(library + "/Caches/com.tinyspeck.slackmacgap.beta", [listing.file("cache", 5 * mb)])
            listing.folder(library + "/Caches/com.tinyspeck.slackmacgap", [listing.file("cache", 1_300 * mb)])
            listing.folder(library + "/Caches/com.tinyspeck.slackmacgap.ShipIt", [listing.file("update", 1 * mb)])
            if shipItDenied { listing.fail(library + "/Caches/com.tinyspeck.slackmacgap.ShipIt", .denied) }
            listing.folder(library + "/Caches/com.apple.Safari", [listing.file("cache", 5 * mb)])
            listing.folder(library + "/Caches/com.spotify.client", [listing.file("cache", 900 * mb)])
            listing.folder(library + "/Preferences", [listing.file("com.tinyspeck.slackmacgap.plist", 4_000),
                                                      listing.file("com.spotify.client.plist", 2_000),
                                                      listing.file("loginwindow.plist", 8_000), listing.file("us.zoom.xos.plist", 3_000)]
                                                     + (withBeta ? [listing.file("com.tinyspeck.slackmacgap.beta.plist", 1_000)] : []))
            listing.folder(library + "/Application Support", [listing.dir("Slack"), listing.dir("Spotify")])
            listing.folder(library + "/Application Support/Slack", [listing.file("data", 1_200 * mb)])
            listing.folder(library + "/Application Support/Spotify", [listing.file("data", 50 * mb)])
            if containersDenied { listing.fail(library + "/Containers", .denied) }
            else {
                listing.folder(library + "/Containers", [listing.dir("com.spotify.client")])
                listing.folder(library + "/Containers/com.spotify.client", [listing.file("data", 100 * mb)])
            }
            listing.folder(library + "/Saved Application State", [listing.dir("com.apple.dt.Xcode.savedState")])
            listing.folder(library + "/Saved Application State/com.apple.dt.Xcode.savedState", [listing.file("state", 1 * mb)])

            info["/Applications/Slack.app"] = AppBundleInfo(bundleID: "com.tinyspeck.slackmacgap", name: "Slack", version: "4.41")
            info["/Applications/Xcode.app"] = AppBundleInfo(bundleID: "com.apple.dt.Xcode", name: "Xcode", version: "26.1")
            info["/Applications/Utilities/Console.app"] = AppBundleInfo(bundleID: "com.apple.Console", name: "Console", version: "1.1")
            info["/Applications/SlackBeta.app"] = AppBundleInfo(bundleID: "com.tinyspeck.slackmacgap.beta", name: "Slack Beta", version: "5.0")
            // Its identifier is a prefix of Slack's: it must not take Slack's files.
            info["/Applications/Zed.app"] = AppBundleInfo(bundleID: "com.tinyspeck", name: "Zed", version: "1.0")
            used["/Applications/Xcode.app"] = now
            used["/Applications/Slack.app"] = now.addingTimeInterval(-86_400)
            used["/Home/Applications/Tool.app"] = now.addingTimeInterval(-100 * 86_400)
            registered = ["us.zoom.xos"]
        }
        var model: AppsPageModel? { controller.view.model }
        /// Adds items to a folder, keeping what it already holds; a folder new to
        /// the home Library is listed there too. Call before `show()`.
        func add(_ folder: String, _ items: [DiskEntry]) {
            let library = "/Home/Library"
            if (folder as NSString).deletingLastPathComponent == library, (try? listing.entry(at: folder)) == nil {
                let siblings = (try? listing.children(of: library, expecting: listing.sharedIdentity())) ?? []
                listing.folder(library, siblings + [listing.dir((folder as NSString).lastPathComponent)])
            }
            let existing = (try? listing.children(of: folder, expecting: listing.sharedIdentity())) ?? []
            listing.folder(folder, existing + items)
        }
        /// Seconds since 1970, `days` before the fixture's now.
        func ago(days: Double) -> Double { now.timeIntervalSince1970 - days * 86_400 }
        /// The leftovers' identifiers in name order, so a check is about what is listed, not its order.
        func leftoverIDs() -> [String]? { model?.leftovers.map(\.id).sorted() }
        func names() -> [String] { model?.apps.map(\.name) ?? [] }
        func app(_ name: String) -> AppsRow? { model?.apps.first { $0.name == name } }
        func request(_ request: AppsPageRequest) { controller.view.onRequest(request) }
        func show() { controller.attach() }
        func cleanup() { controller.shutdown(); window?.shutdown() }
    }

    // MARK: - Criterion 1: the apps, their sizes and last use

    func testThePageListsTheAppsWithTheirSizesAndLastUse() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        XCTAssertEqual(f.names(), ["Xcode", "Slack", "Console", "Tool"], "Biggest total first; apps in subfolders and ~/Applications too")
        XCTAssertEqual(f.app("Slack"), AppsRow(id: "/Applications/Slack.app", name: "Slack", version: "4.41",
                                               appSize: "500 MB", filesSize: "2.5 GB", total: "3 GB", lastUsed: "Yesterday"))
        XCTAssertEqual(f.app("Xcode")?.lastUsed, "Today")
        XCTAssertEqual(f.app("Xcode")?.filesSize, "1 MB", "Its saved state")
        XCTAssertEqual(f.app("Console")?.lastUsed, "—", "Unknown, never guessed")
        XCTAssertEqual(f.app("Console")?.filesSize, "0 bytes")
        XCTAssertEqual(f.app("Tool"), AppsRow(id: "/Home/Applications/Tool.app", name: "Tool", version: "",
                                              appSize: "2 MB", filesSize: "0 bytes", total: "2 MB", lastUsed: "3 months ago"),
                       "No bundle information: the file name, no version")
        XCTAssertFalse(f.names().contains("notes.txt") || f.names().contains("Link"), "Only app bundles; links aren't followed")
        XCTAssertEqual(f.model?.status, "4 apps · 14.01 GB with their files")
    }

    func testAppsAreSearchedByNameAndSortedByNameOrLastUse() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        f.request(.sort(.name))
        XCTAssertEqual(f.names(), ["Console", "Slack", "Tool", "Xcode"])
        f.request(.sort(.lastUsed))
        XCTAssertEqual(f.names(), ["Xcode", "Slack", "Tool", "Console"], "Most recent first; unknown last")
        f.request(.search("sl"))
        XCTAssertEqual(f.names(), ["Slack"], "Search ignores letter case")
        f.request(.search(""))
        f.request(.sort(.totalSize))
        XCTAssertEqual(f.names(), ["Xcode", "Slack", "Console", "Tool"])
    }

    // MARK: - Criterion 2: the selected app's files

    func testSelectingAnAppListsItsFilesAndShowInFinderRevealsOne() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        f.request(.selectApp("/Applications/Slack.app"))
        XCTAssertEqual(f.model?.filesTitle, "Slack's files")
        XCTAssertEqual(f.model?.files.map(\.shownPath), [
            "~/Library/Caches/com.tinyspeck.slackmacgap", "~/Library/Application Support/Slack",
            "~/Library/Caches/com.tinyspeck.slackmacgap.ShipIt", "~/Library/Preferences/com.tinyspeck.slackmacgap.plist"],
            "Biggest first; matched by the app's identifier or its name")
        XCTAssertEqual(f.model?.files.map(\.size), ["1.3 GB", "1.2 GB", "1 MB", "4 KB"])
        f.request(.selectFile(1))
        f.request(.reveal)
        XCTAssertEqual(f.revealed, ["/Home/Library/Application Support/Slack"])
        f.request(.selectApp("/Applications/Xcode.app"))
        XCTAssertEqual(f.model?.files.map(\.shownPath), ["~/Library/Saved Application State/com.apple.dt.Xcode.savedState"])
    }

    // MARK: - Criterion 3: leftovers from removed apps

    func testLeftoversListOnlyFilesOfAppsNoLongerOnThisMac() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        XCTAssertEqual(f.model?.leftovers, [AppsLeftoverRow(id: "com.spotify.client", name: "Spotify", detail: "Cache, settings and app data · 3 items", size: "1 GB")],
                       "Not Apple's, not an installed app's (or its helpers), not one installed elsewhere, not a plain name")
        f.request(.selectLeftover("com.spotify.client"))
        XCTAssertEqual(f.model?.filesTitle, "Left by Spotify")
        XCTAssertEqual(f.model?.files.map(\.shownPath), ["~/Library/Caches/com.spotify.client", "~/Library/Containers/com.spotify.client",
                                                          "~/Library/Preferences/com.spotify.client.plist"])
        XCTAssertEqual(f.model?.files.map(\.kind), [.temporary, .data, .settings], "each file by what it is for")
        XCTAssertNil(f.model?.selectedApp, "One selection at a time")
        f.request(.selectFile(0))
        f.request(.reveal)
        XCTAssertEqual(f.revealed, ["/Home/Library/Caches/com.spotify.client"])
    }

    // MARK: - Criterion 4: read only, in the background, honest about denied places

    func testAPlaceMacOSDeniesSaysNoAccessInsteadOfANumber() {
        let f = Fixture(containersDenied: true, xcodeDenied: true); defer { f.cleanup() }
        f.show()
        XCTAssertEqual(f.app("Xcode")?.appSize, "No access")
        XCTAssertEqual(f.app("Xcode")?.total, "No access", "A total with an unknown part is not shown as a number")
        XCTAssertEqual(f.model?.notes, ["No access to ~/Library/Containers; files kept there aren't counted."])
        XCTAssertEqual(f.model?.leftovers.first?.detail, "Cache and settings · 2 items")
    }

    func testTheWorkRunsInTheBackgroundAndThePageNeverChangesAFile() {
        let f = Fixture(); defer { f.cleanup() }
        f.deferred = []
        f.show()
        XCTAssertEqual(f.model?.status, "Measuring apps…", "The page shows at once while the work waits")
        XCTAssertEqual(f.names(), [])
        while let work = f.deferred?.first { f.deferred!.removeFirst(); work() }
        XCTAssertEqual(f.names(), ["Xcode", "Slack", "Console", "Tool"])
        f.controller.detach(); f.show()
        XCTAssertEqual(f.deferred?.count, 0, "Coming back to the page doesn't measure again")
        f.request(.refresh)
        XCTAssertEqual(f.deferred?.count, 1, "Refresh measures again")
        XCTAssertEqual(f.revealed, [])
    }

    // MARK: - Codex r1

    /// P2: an unreadable part keeps a sum from looking complete.
    func testAnUnreadableFileMakesTheSumsAtLeast() {
        let f = Fixture(shipItDenied: true); defer { f.cleanup() }
        f.show()
        XCTAssertEqual(f.app("Slack")?.filesSize, "at least 2.5 GB")
        XCTAssertEqual(f.app("Slack")?.total, "at least 3 GB")
        XCTAssertEqual(f.model?.status, "4 apps · at least 14.01 GB with their files")
        f.request(.selectApp("/Applications/Slack.app"))
        XCTAssertEqual(f.model?.files.last?.size, "No access")
    }

    /// P2: an entry goes to the app it is most precisely named after, whatever the order.
    func testAFileGoesToTheAppItIsMostPreciselyNamedAfter() {
        let f = Fixture(withBeta: true); defer { f.cleanup() }
        f.show()
        f.request(.selectApp("/Applications/SlackBeta.app"))
        XCTAssertEqual(f.model?.files.map(\.shownPath), ["~/Library/Caches/com.tinyspeck.slackmacgap.beta",
                                                          "~/Library/Preferences/com.tinyspeck.slackmacgap.beta.plist"],
                       "The longer identifier wins, also for a suffixed name")
        f.request(.selectApp("/Applications/Slack.app"))
        XCTAssertEqual(f.model?.files.count, 4, "Slack keeps its own four")
        XCTAssertFalse(f.model?.files.contains { $0.shownPath.contains(".beta") } ?? true)
        f.request(.selectApp("/Applications/Zed.app"))
        XCTAssertEqual(f.model?.files, [], "A shorter identifier takes nothing more precisely named after another app")
    }

    /// P2: a folder macOS denies is named, not silently left out.
    func testADeniedAppFolderIsNamed() {
        let f = Fixture(utilitiesDenied: true); defer { f.cleanup() }
        f.show()
        XCTAssertEqual(f.names(), ["Xcode", "Slack", "Tool"])
        XCTAssertEqual(f.model?.notes, ["No access to /Applications/Utilities; apps there aren't listed."])
    }

    /// P2: a helper of an app installed elsewhere isn't a leftover.
    func testAHelperOfAnAppInstalledElsewhereIsNotALeftover() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        XCTAssertEqual(f.model?.leftovers.map(\.id), ["com.spotify.client"], "us.zoom.xos.ShipIt belongs to Zoom")
    }

    /// P2: icons are read once per app, and progress alone doesn't reload the lists.
    func testIconsAreReadOncePerApp() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        let first = f.iconReads
        XCTAssertEqual(first, 4)
        f.request(.selectApp("/Applications/Slack.app"))
        f.request(.sort(.name))
        f.request(.selectFile(0))
        XCTAssertEqual(f.iconReads, first)
    }

    /// P2: a stopped or replaced measurement does no more work and never shows.
    func testAStoppedMeasurementDoesNoMoreWork() {
        let f = Fixture(); defer { f.cleanup() }
        f.deferred = []
        f.show()
        f.request(.refresh)
        XCTAssertEqual(f.deferred?.count, 2)
        let first = f.deferred!.removeFirst(), second = f.deferred!.removeFirst()
        second()
        XCTAssertEqual(f.infoReads, 4)
        first()
        XCTAssertEqual(f.infoReads, 4, "The replaced run reads nothing")
        XCTAssertEqual(f.names(), ["Xcode", "Slack", "Console", "Tool"])

        let g = Fixture(); defer { g.cleanup() }
        g.deferred = []
        g.show()
        g.controller.shutdown()
        g.deferred?.forEach { $0() }
        XCTAssertEqual(g.infoReads, 0, "Quit before the work started: nothing is read")
    }

    /// Codex r2 P2: stopping while a plain folder is read reads no further folder.
    func testStoppingDuringDiscoveryReadsNoFurtherFolder() {
        let f = Fixture(withSecondFolder: true); defer { f.listing.release("/Applications/Zfolder"); f.cleanup() }
        let done = DispatchSemaphore(value: 0)
        f.background = { work in DispatchQueue.global().async { work(); done.signal() } }
        f.listing.hold("/Applications/Utilities")
        f.listing.hold("/Applications/Zfolder")
        f.show()
        let reached = Date().addingTimeInterval(5)
        while !f.listing.isWaiting("/Applications/Utilities") && Date() < reached { usleep(1_000) }
        XCTAssertTrue(f.listing.isWaiting("/Applications/Utilities"), "The work is reading the first folder")
        f.controller.shutdown()
        f.listing.release("/Applications/Utilities")
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success, "The stopped work ends without reading the next folder")
        XCTAssertFalse(f.listing.isWaiting("/Applications/Zfolder"))
        XCTAssertEqual(f.infoReads, 0)
    }

    /// P3: Today and Yesterday follow calendar days.
    func testTodayAndYesterdayFollowCalendarDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 10, day: 18))!
        let text = AppsText(unit: .decimal, now: midnight.addingTimeInterval(600), home: "/Home", calendar: calendar)
        XCTAssertEqual(text.lastUsed(midnight.addingTimeInterval(-600)), "Yesterday", "23:50 yesterday, seen at 00:10")
        XCTAssertEqual(text.lastUsed(midnight.addingTimeInterval(60)), "Today")
        XCTAssertEqual(text.lastUsed(midnight.addingTimeInterval(-2 * 86_400 - 600)), "3 days ago")
    }

    // MARK: - Issue #420: data of tools still in use

    /// A Library entry changed in the last 14 days belongs to something still in
    /// use; every file of its identifier stays off the list, while old data does not.
    func testARecentlyChangedEntryIsNotALeftoverButAnOldOneStillIs() {
        let f = Fixture(); defer { f.cleanup() }
        let mb = AppsPageTests.mb, library = "/Home/Library"
        f.add(library + "/Caches", [f.listing.dir("org.swift.swiftpm", modified: f.ago(days: 2))])
        f.listing.folder(library + "/Caches/org.swift.swiftpm", [f.listing.file("manifest", 3 * mb, modified: f.ago(days: 2))])
        f.add(library + "/Preferences", [f.listing.file("org.swift.swiftpm.plist", 1_000, modified: f.ago(days: 300))])
        f.add(library + "/Logs", [f.listing.dir("com.example.oldtool", modified: f.ago(days: 200))])
        f.listing.folder(library + "/Logs/com.example.oldtool", [f.listing.file("log", 1 * mb, modified: f.ago(days: 200))])
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.example.oldtool", "com.spotify.client"],
                       "A tool whose cache changed 2 days ago is in use: none of its files, not even an old one, is a leftover; old data still is")
    }

    /// An old folder with a recently changed file directly inside it is still in use.
    func testARecentFileInsideAnOldFolderKeepsItOffTheLeftovers() {
        let f = Fixture(); defer { f.cleanup() }
        let mb = AppsPageTests.mb, library = "/Home/Library"
        f.add(library + "/Logs", [f.listing.dir("com.example.runner", modified: f.ago(days: 90))])
        f.listing.folder(library + "/Logs/com.example.runner", [f.listing.file("old.log", 1 * mb, modified: f.ago(days: 90)),
                                                                 f.listing.file("today.log", 1 * mb, modified: f.ago(days: 0.04))])
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.spotify.client"],
                       "A log written an hour ago inside an old folder means the tool still runs")
    }

    /// A file changed in the last 14 days is in use by itself, with nothing inside it to look at.
    func testARecentlyWrittenFileOnItsOwnIsNotALeftover() {
        let f = Fixture(); defer { f.cleanup() }
        f.add("/Home/Library/Preferences", [f.listing.file("com.example.cli.plist", 1_000, modified: f.ago(days: 1))])
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.spotify.client"], "Settings a tool wrote yesterday aren't a leftover")
    }

    /// A tool in use keeps its helpers' data off the list too, as an installed app does.
    func testAHelperOfAToolInUseIsNotALeftover() {
        let f = Fixture(); defer { f.cleanup() }
        let mb = AppsPageTests.mb, library = "/Home/Library"
        f.add(library + "/Caches", [f.listing.dir("com.example.tool", modified: f.ago(days: 1))])
        f.listing.folder(library + "/Caches/com.example.tool", [f.listing.file("cache", 1 * mb, modified: f.ago(days: 1))])
        f.add(library + "/Logs", [f.listing.dir("com.example.tool.helper", modified: f.ago(days: 200)),
                                  f.listing.dir("com.example.toolbox", modified: f.ago(days: 200))])
        f.listing.folder(library + "/Logs/com.example.tool.helper", [f.listing.file("log", 1 * mb, modified: f.ago(days: 200))])
        f.listing.folder(library + "/Logs/com.example.toolbox", [f.listing.file("log", 1 * mb, modified: f.ago(days: 200))])
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.example.toolbox", "com.spotify.client"],
                       "com.example.tool is in use, so its helper's old data stays; a name that only shares letters is still a leftover")
    }

    /// A launchd job named after the identifier means the tool is still installed,
    /// however old its files are; names match ignoring case, exactly or by a dotted suffix.
    func testAToolWithALaunchdJobIsNotALeftoverHoweverOld() {
        let f = Fixture(); defer { f.cleanup() }
        let mb = AppsPageTests.mb, library = "/Home/Library", old = f.ago(days: 400)
        f.add(library + "/Logs", [f.listing.dir("actions.runner.owner-repo.runner-name", modified: old),
                                  f.listing.dir("com.example.agentx", modified: old)])
        f.listing.folder(library + "/Logs/actions.runner.owner-repo.runner-name", [f.listing.file("Runner.log", 2 * mb, modified: old)])
        f.listing.folder(library + "/Logs/com.example.agentx", [f.listing.file("log", 1 * mb, modified: old)])
        f.add(library + "/Caches", [f.listing.dir("org.swift.swiftpm", modified: old), f.listing.dir("com.example.agent.cache", modified: old)])
        f.listing.folder(library + "/Caches/org.swift.swiftpm", [f.listing.file("manifest", 3 * mb, modified: old)])
        f.listing.folder(library + "/Caches/com.example.agent.cache", [f.listing.file("data", 1 * mb, modified: old)])
        f.add(library + "/LaunchAgents", [f.listing.file("actions.runner.owner-repo.runner-name.plist", 1_000, modified: old)])
        f.listing.root("/Library/LaunchDaemons")
        f.listing.folder("/Library/LaunchDaemons", [f.listing.file("Org.Swift.SwiftPM.Helper.plist", 1_000, modified: old)])
        f.listing.root("/Library/LaunchAgents")
        f.listing.folder("/Library/LaunchAgents", [f.listing.file("com.example.agent.plist", 1_000, modified: old)])
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.example.agentx", "com.spotify.client"],
                       "Jobs in ~/Library/LaunchAgents, /Library/LaunchDaemons and /Library/LaunchAgents keep their tools off the list "
                       + "(exact, any case, or one name the other plus a dotted suffix); a name that only shares letters is still a leftover")
    }

    /// The 14-day window: 13 days is recent, 15 days is not, and an unknown date never counts as recent.
    func testOldAndUndatedEntriesAreStillLeftovers() {
        let f = Fixture(); defer { f.cleanup() }
        let mb = AppsPageTests.mb, library = "/Home/Library"
        f.add(library + "/Logs", [f.listing.dir("com.example.fifteen", modified: f.ago(days: 15)),
                                  f.listing.dir("com.example.thirteen", modified: f.ago(days: 13)),
                                  f.listing.dir("com.example.undated")])
        f.listing.folder(library + "/Logs/com.example.fifteen", [f.listing.file("log", 1 * mb, modified: f.ago(days: 15))])
        f.listing.folder(library + "/Logs/com.example.thirteen", [f.listing.file("log", 1 * mb, modified: f.ago(days: 13))])
        f.listing.folder(library + "/Logs/com.example.undated", [f.listing.file("log", 1 * mb)])
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.example.fifteen", "com.example.undated", "com.spotify.client"],
                       "Changed 15 days ago or at an unknown time: still a leftover; changed 13 days ago: in use")
        XCTAssertEqual(f.model?.leftovers.first { $0.id == "com.spotify.client" }, AppsLeftoverRow(id: "com.spotify.client", name: "Spotify", detail: "Cache, settings and app data · 3 items", size: "1 GB"),
                       "A genuinely removed app's old files are listed exactly as before")
    }

    /// A launchd folder that is missing or denied only means no job is known there:
    /// the page names no new place and nothing fails.
    func testMissingOrDeniedLaunchdFoldersChangeNothingElse() {
        let mb = AppsPageTests.mb, library = "/Home/Library"
        let f = Fixture(); defer { f.cleanup() }
        f.add(library + "/Logs", [f.listing.dir("actions.runner.owner-repo.runner-name", modified: f.ago(days: 400))])
        f.listing.folder(library + "/Logs/actions.runner.owner-repo.runner-name", [f.listing.file("Runner.log", 2 * mb, modified: f.ago(days: 400))])
        f.add(library + "/LaunchAgents", [f.listing.file("actions.runner.owner-repo.runner-name.plist", 1_000, modified: f.ago(days: 400))])
        f.listing.root("/Library/LaunchAgents")
        f.listing.fail("/Library/LaunchAgents", .denied)
        // /Library/LaunchDaemons is missing.
        f.show()
        XCTAssertEqual(f.leftoverIDs(), ["com.spotify.client"], "The job in ~/Library/LaunchAgents still counts when the system folders can't be read")
        XCTAssertEqual(f.model?.notes, [], "A denied launchd folder isn't named on the page")
        XCTAssertEqual(f.model?.status, "4 apps · 14.01 GB with their files")

        let g = Fixture(containersDenied: true); defer { g.cleanup() }
        g.add(library + "/Logs", [g.listing.dir("actions.runner.owner-repo.runner-name", modified: g.ago(days: 400))])
        g.listing.folder(library + "/Logs/actions.runner.owner-repo.runner-name", [g.listing.file("Runner.log", 2 * mb, modified: g.ago(days: 400))])
        g.add(library + "/LaunchAgents", [])
        g.listing.fail(library + "/LaunchAgents", .denied)
        g.listing.root("/Library/LaunchDaemons")
        g.listing.fail("/Library/LaunchDaemons", .denied)
        g.show()
        XCTAssertEqual(g.leftoverIDs(), ["actions.runner.owner-repo.runner-name", "com.spotify.client"],
                       "With no launchd folder readable, nothing proves the old tool is in use")
        XCTAssertEqual(g.model?.notes, ["No access to ~/Library/Containers; files kept there aren't counted."],
                       "Only the existing note; denied launchd folders add none")
    }

    // MARK: - The real controls

    func testThePageIsDrivenThroughItsOwnControls() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        let root = f.controller.view
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func find<T: NSView>(_ id: String, _ type: T.Type) throws -> T {
            try XCTUnwrap(all(root).first { $0.accessibilityIdentifier() == id } as? T, id)
        }
        func spoken(_ table: NSTableView) -> [String] {
            (0..<table.numberOfRows).map { table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel() ?? "" }
        }
        func fire(_ control: NSControl) { _ = (control.target as? NSObject)?.perform(control.action, with: control) }
        let apps = try find("apps.list", NSTableView.self)
        XCTAssertEqual(spoken(apps).first, "Xcode 26.1, 11 GB in all, last used Today")
        XCTAssertEqual(apps.numberOfRows, 4)

        let search = try find("apps.search", NSSearchField.self)
        search.stringValue = "slack"; fire(search)
        XCTAssertEqual(spoken(apps), ["Slack 4.41, 3 GB in all, last used Yesterday"])
        search.stringValue = ""; fire(search)
        let sort = try find("apps.sort", NSSegmentedControl.self)
        sort.selectedSegment = 1; fire(sort)
        XCTAssertEqual(f.names(), ["Console", "Slack", "Tool", "Xcode"])

        let reveal = try find("apps.reveal", NSButton.self)
        XCTAssertFalse(reveal.isEnabled, "Nothing selected, nothing to show")
        apps.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertEqual(f.model?.selectedApp, "/Applications/Slack.app")
        let files = try find("apps.files", NSTableView.self)
        XCTAssertEqual(spoken(files).first, "Temporary files, Safe to remove, 1.3 GB, ~/Library/Caches/com.tinyspeck.slackmacgap")
        files.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(reveal.isEnabled)
        fire(reveal)
        XCTAssertEqual(f.revealed, ["/Home/Library/Caches/com.tinyspeck.slackmacgap"])

        let leftovers = try find("apps.leftovers", NSTableView.self)
        XCTAssertEqual(spoken(leftovers), ["Spotify, Cache, settings and app data · 3 items, 1 GB"])
        leftovers.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(f.model?.selectedLeftover, "com.spotify.client")
        XCTAssertEqual(apps.selectedRow, -1, "One selection at a time")
        XCTAssertEqual(try find("apps.files.title", NSTextField.self).stringValue, "Left by Spotify")
        XCTAssertTrue(try find("apps.refresh", NSButton.self).isEnabled)
    }

    // MARK: - Owner's try: columns fit their text and can be widened

    func testColumnsFitTheirTextAndCanBeWidened() throws {
        var model = AppsPageModel()
        model.apps = [AppsRow(id: "/Applications/Google Chrome.app", name: "Google Chrome", version: "141.0.7390.54 (build 2026.10.18)",
                              appSize: "1.4 GB", filesSize: "at least 532.7 MB", total: "at least 1.93 GB", lastUsed: "8 months ago")]
        let view = AppsView()
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 640)
        view.render(model)
        view.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func table(_ id: String) throws -> NSTableView {
            try XCTUnwrap(all(view).first { $0.accessibilityIdentifier() == id } as? NSTableView, id)
        }
        func needed(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        let apps = try table("apps.list")
        let nameFont = NSFont.systemFont(ofSize: 13), digits = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        XCTAssertGreaterThanOrEqual(apps.tableColumns[0].width, needed("Google Chrome", nameFont) + 26,
                                    "The whole name fits next to its icon, even in a narrow window")
        XCTAssertGreaterThanOrEqual(apps.tableColumns[0].width, needed("141.0.7390.54 (build 2026.10.18)", .systemFont(ofSize: 11)) + 26,
                                    "The version shows whole on its own line under the name")
        let cell = apps.view(atColumn: 0, row: 0, makeIfNecessary: true)
        let lines = cell.map { all($0).compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        XCTAssertEqual(lines, ["Google Chrome", "141.0.7390.54 (build 2026.10.18)"])
        XCTAssertGreaterThanOrEqual(apps.tableColumns[2].width, needed("at least 532.7 MB", digits))
        XCTAssertGreaterThanOrEqual(apps.tableColumns[3].width, needed("at least 1.93 GB", digits))
        XCTAssertTrue(apps.enclosingScrollView?.hasHorizontalScroller ?? false, "Scrolls sideways instead of cutting text")
        XCTAssertTrue(apps.tableColumns.allSatisfy { $0.resizingMask.contains(.userResizingMask) }, "Each column can be widened by hand")

        apps.tableColumns[0].width = 500
        NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: apps,
                                        userInfo: ["NSTableColumn": apps.tableColumns[0], "NSOldWidth": CGFloat(300)])
        view.render(model)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(apps.tableColumns[0].width, 500, "A width chosen by hand is kept")
    }

    // MARK: - Sizes follow the storage choice (task 7)

    func testSizesFollowTheStorageChoice() throws {
        let f = Fixture(); defer { f.cleanup() }
        let sources = SourceID.allCases.map(FakeSource.init)
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let store = PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema()))
        try store.open()
        let owner = TopbarController(store: store, runtime: runtime, projectVisibility: { _ in })
        defer { owner.shutdown() }
        f.owner = owner
        f.show()
        XCTAssertEqual(f.app("Slack")?.appSize, "500 MB")
        try owner.setStorageUnit(.binary, expectedRevision: owner.snapshot.revision)
        XCTAssertEqual(f.app("Slack")?.appSize, "476.8 MB")
        XCTAssertEqual(f.app("Slack")?.total, "2.79 GB")
    }

    // MARK: - The page in the window, under Disk

    func testTheAppsPageSitsUnderDiskInTheWindow() {
        let f = Fixture(); defer { f.cleanup() }
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        f.window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { f.root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
            appsEnvironment: { f.environment })
        f.window?.open()
        XCTAssertEqual(WindowPage.allCases.map(\.title), ["Overview", "Menu Bar", "Battery", "Reports", "Disk", "Apps", "Extensions", "Alerts", "Settings"])
        f.window?.select(.apps)
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let page = f.root.flatMap { all($0).first { $0.accessibilityIdentifier() == "apps.root" } }
        XCTAssertNotNil(page, "The Apps page is shown")
        XCTAssertTrue(f.root.map { all($0).contains { ($0 as? NSTextField)?.stringValue == "Slack" } } ?? false
                      || f.window?.appsPage?.view.model?.apps.contains { $0.name == "Slack" } == true)
    }

    func testEveryControlHasAVoiceOverNameAndTabReachesIt() {
        let f = Fixture(); defer { f.cleanup() }
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        f.window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { f.root = $0 },
            showAndActivate: {}, hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
            appsEnvironment: { f.environment })
        f.window?.open()
        f.window?.select(.apps)
        f.root?.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let ticks = f.root.map { all($0).filter { $0.accessibilityIdentifier().hasPrefix("apps.leftovers.tick.") } } ?? []
        XCTAssertFalse(ticks.isEmpty, "the leftovers' checkboxes are on the page, so Tab must reach them")
        assertLabelledAndReachableWithTab(f.root, page: "apps", minimum: 9)
    }

    // MARK: - Issue #448: ticking leftovers

    func testOnlyTickedLeftoversCanBeMoved() {
        let f = Fixture(); defer { f.cleanup() }
        f.show()
        f.request(.selectLeftover("com.spotify.client"))
        XCTAssertEqual(f.model?.canTrashLeftover, false, "selecting shows the files; it doesn't choose them")
        f.request(.tickLeftover("com.spotify.client", true))
        XCTAssertEqual(f.model?.leftovers.map(\.ticked), [true])
        XCTAssertEqual(f.model?.canTrashLeftover, true)
        f.request(.selectApp("/Applications/Slack.app"))
        XCTAssertEqual(f.model?.canTrashLeftover, true, "a tick stays while another row is selected")
        f.request(.tickLeftover("com.spotify.client", false))
        XCTAssertEqual(f.model?.leftovers.map(\.ticked), [false])
        XCTAssertEqual(f.model?.canTrashLeftover, false)
        f.request(.tickLeftover("com.not.listed", true))
        XCTAssertEqual(f.model?.canTrashLeftover, false, "only a listed leftover can be ticked")
    }

    func testAnUncertainNameKeepsTheIdentifierInSight() {
        let f = Fixture(); defer { f.cleanup() }
        f.add("/Home/Library/Preferences", [f.listing.file("com.example.tool2.plist", 3_000)])
        f.show()
        let row = f.model?.leftovers.first { $0.id == "com.example.tool2" }
        XCTAssertEqual(row?.name, "Example Tool2")
        XCTAssertEqual(row?.detail, "com.example.tool2 · Settings · 1 item")
    }
}

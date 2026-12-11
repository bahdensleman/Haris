import XCTest
import AppKit
@testable import DiskScanCore
import BatteryBarCore
@testable import BatteryBar

/// Task 10: uninstall apps and leftovers through one safe Trash. Synthetic
/// files, apps and a fake Trash only; nothing touches the owner's files, apps,
/// Trash or settings.
final class SafeTrashTests: XCTestCase {
    static let mb: UInt64 = 1_000_000
    static let gb: UInt64 = 1_000_000_000

    final class Storage: TrashPersistence {
        var data: Data?
        var saves = 0
        func load() throws -> Data? { data }
        func save(_ data: Data) throws { saves += 1; self.data = data }
        var saved: TrashState? { data.flatMap { try? JSONDecoder().decode(TrashState.self, from: $0) } }
    }

    final class Fixture {
        let listing = DiskFakeListing()
        let storage = Storage()
        var moved: [String] = []
        var refuse: [String: Error] = [:]
        var duringMove: ((String) -> Void)?
        var trashShown = 0
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        /// When set, background work waits here until run.
        var background: [() -> Void]?
        /// When set, main-thread follow-ups wait here until run.
        var mainQueue: [() -> Void]?
        var running: Set<String> = []
        var reviews: [TrashReview] = []
        var answer: (TrashReview) -> Set<Int>? = { review in Set(review.items.indices.filter { review.items[$0].checked }) }
        var info: [String: AppBundleInfo] = [:]

        lazy var environment = TrashEnvironment(
            listing: listing, homePath: { "/Home" }, appFolders: { ["/Applications", "/Home/Applications"] },
            moveToTrash: { [unowned self] path in
                duringMove?(path)
                if let error = refuse[path] { throw error }
                moved.append(path)
                listing.remove(path)
            },
            showTrash: { [unowned self] in trashShown += 1 },
            now: { [unowned self] in now },
            inBackground: { [unowned self] work in if background != nil { background!.append(work) } else { work() } },
            onMain: { [unowned self] work in if mainQueue != nil { mainQueue!.append(work) } else { work() } })
        lazy var trash = SafeTrash(environment: environment, persistence: storage)

        lazy var appsEnvironment = AppsEnvironment(
            listing: listing, workers: 2, clock: { 0 }, homePath: { "/Home" },
            appFolders: { ["/Applications", "/Home/Applications"] },
            bundleInfo: { [unowned self] in info[$0] }, lastUsed: { _ in nil }, isRegistered: { _ in false },
            now: { [unowned self] in now }, reveal: { _ in },
            isRunning: { [unowned self] in running.contains($0) },
            review: { [unowned self] review in reviews.append(review); return answer(review) })
        lazy var apps = AppsController(environment: appsEnvironment, trash: { [unowned self] in trash })

        /// Slack (and its files), Safari (Apple's), and files Spotify left behind.
        init(bigApp: Bool = false, partSize: Bool = false, unreadablePlist: Bool = false, unreadableCache: Bool = false) {
            let mb = SafeTrashTests.mb
            listing.root("/Applications")
            listing.folder("/Applications", [listing.dir("Slack.app"), listing.dir("Safari.app")] + (bigApp ? [listing.dir("Big.app")] : []))
            listing.folder("/Applications/Slack.app", [listing.file("Slack", 500 * mb)])
            listing.folder("/Applications/Safari.app", [listing.file("Safari", 100 * mb)])
            listing.folder("/Applications/Big.app", [listing.file("Big", 11 * SafeTrashTests.gb)])
            listing.root("/Home")
            listing.folder("/Home", [listing.dir("Library"), listing.dir("Documents"), listing.dir(".Trash")])
            listing.folder("/Home/Documents", [listing.file("report.pdf", 1 * mb)])
            listing.folder("/Home/.Trash", [listing.file("old.zip", 1 * mb)])
            let library = "/Home/Library"
            listing.folder(library, ["Caches", "Preferences", "Application Support", "Containers"].map { listing.dir($0) })
            listing.folder(library + "/Caches", [listing.dir("com.tinyspeck.slackmacgap"), listing.dir("com.spotify.client")])
            listing.folder(library + "/Caches/com.tinyspeck.slackmacgap", [listing.file("cache", 1_300 * mb)])
            // Listed and identified, but its contents can't be read: no size at all.
            if unreadableCache { listing.fail(library + "/Caches/com.tinyspeck.slackmacgap", .denied) }
            listing.folder(library + "/Caches/com.spotify.client", [listing.file("cache", 900 * mb)])
            listing.folder(library + "/Preferences", [listing.file("com.tinyspeck.slackmacgap.plist", 4_000),
                                                      listing.file("com.spotify.client.plist", 2_000)])
            listing.folder(library + "/Application Support", [listing.dir("Slack")])
            listing.folder(library + "/Application Support/Slack", [listing.file("data", 1_200 * mb)] + (partSize ? [listing.dir("locked")] : []))
            if partSize { listing.fail(library + "/Application Support/Slack/locked", .denied) }
            if unreadablePlist { listing.forget(library + "/Preferences/com.tinyspeck.slackmacgap.plist") }
            listing.folder(library + "/Containers", [listing.dir("com.spotify.client")])
            listing.folder(library + "/Containers/com.spotify.client", [listing.file("data", 100 * mb)])
            info["/Applications/Slack.app"] = AppBundleInfo(bundleID: "com.tinyspeck.slackmacgap", name: "Slack", version: "4.41")
            info["/Applications/Safari.app"] = AppBundleInfo(bundleID: "com.apple.Safari", name: "Safari", version: "26.0")
            info["/Applications/Big.app"] = AppBundleInfo(bundleID: "com.example.big", name: "Big", version: "1.0")
        }
        func runBackground() { while let next = background?.first { background?.removeFirst(); next() } }
        func runMain() { while let next = mainQueue?.first { mainQueue?.removeFirst(); next() } }
        func candidate(_ path: String, size: UInt64? = nil) -> TrashCandidate {
            let entry = try! listing.entry(at: path)
            return TrashCandidate(path: path, name: (path as NSString).lastPathComponent, identity: entry.identity, size: size ?? entry.allocated)
        }
        func allow() { trash.open(); try! trash.setAllowed(true) }
        var model: AppsPageModel? { apps.view.model }
        func request(_ request: AppsPageRequest) { apps.view.onRequest(request) }
        func showApps() { apps.attach() }
        func cleanup() { apps.shutdown(); trash.shutdown() }
    }

    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    static func find<T: NSView>(_ root: NSView, _ id: String, as type: T.Type = T.self) -> T? {
        descendants(root).first { $0.accessibilityIdentifier() == id } as? T
    }
    static func click(_ button: NSButton?) {
        if let button, let action = button.action { _ = button.target?.perform(action, with: button) }
    }

    // MARK: - Criterion 1: the switch

    func testNothingMovesUntilTheOwnerAllowsItAndTheChoiceIsKept() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.trash.open()
        XCTAssertFalse(f.trash.allowed, "Off by default")
        var results: [TrashResult] = []
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client")]) { results = $0 }
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(results.map(\.outcome), [.refused("Move to Trash is off in Settings")])
        try f.trash.setAllowed(true)
        XCTAssertEqual(f.storage.saved?.allowed, true)
        let reopened = SafeTrash(environment: f.environment, persistence: f.storage)
        reopened.open()
        XCTAssertTrue(reopened.allowed, "The choice is kept")
    }

    func testANewerSettingsFileIsShownButNeverChanged() {
        let f = Fixture(); defer { f.cleanup() }
        var newer = TrashState(); newer.version = TrashState.currentVersion + 1; newer.allowed = true
        f.storage.data = try! JSONEncoder().encode(newer)
        f.trash.open()
        XCTAssertTrue(f.trash.readOnly)
        XCTAssertFalse(f.trash.allowed, "Nothing moves under settings this version can't read")
        XCTAssertThrowsError(try f.trash.setAllowed(true))
        f.trash.record(name: "x", path: "/Home/x", size: 1, moved: true, reason: nil)
        XCTAssertEqual(f.storage.saves, 0)
    }

    // MARK: - Criterion 4: each item checked right before it moves

    func testEachItemIsCheckedRightBeforeItMoves() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        let cache = f.candidate("/Home/Library/Caches/com.spotify.client")
        let changed = f.candidate("/Home/Library/Containers/com.spotify.client")
        f.listing.change("/Home/Library/Containers/com.spotify.client", newItem: true)
        let items = [cache, changed, f.candidate("/Home/Documents/report.pdf"), f.candidate("/Home/Library/Caches"),
                     f.candidate("/Home/.Trash/old.zip"), f.candidate("/Applications/Slack.app"), f.candidate("/Home/Library")]
        var results: [TrashResult] = []
        f.trash.move(items) { results = $0 }
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.spotify.client", "/Applications/Slack.app"])
        XCTAssertEqual(results.map(\.outcome), [
            .moved, .refused("it changed since it was measured"), .refused("it isn't in your Library or an apps folder"),
            .refused("it is one of your main folders"), .refused("it is already in the Trash"), .moved,
            .refused("it is one of your main folders")])
    }

    func testAnAppMovesOnlyFromAnAppsFolder() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.listing.root("/System/Applications")
        f.listing.folder("/System/Applications", [f.listing.dir("Notes.app")])
        f.listing.folder("/Home/Documents", [f.listing.dir("Copy.app")])
        f.listing.folder("/Applications", [f.listing.dir("Slack.app"), f.listing.dir("Utilities")])
        f.listing.folder("/Applications/Utilities", [f.listing.dir("Tool.app")])
        f.listing.folder("/Applications/Slack.app", [f.listing.dir("Helper.app")])
        var results: [TrashResult] = []
        f.trash.move([f.candidate("/System/Applications/Notes.app"), f.candidate("/Home/Documents/Copy.app"),
                      f.candidate("/Applications/Slack.app/Helper.app"), f.candidate("/Applications/Utilities/Tool.app")]) { results = $0 }
        XCTAssertEqual(f.moved, ["/Applications/Utilities/Tool.app"], "An app one plain folder down may move")
        XCTAssertEqual(results.map(\.outcome), Array(repeating: .refused("it isn't in your Library or an apps folder"), count: 3) + [.moved],
                       "Not from /System, a plain folder or inside another app")
    }

    func testWhatMacOSRefusesIsNamedAndTheRestStillMoves() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.refuse["/Home/Library/Caches/com.spotify.client"] = CocoaError(.fileWriteNoPermission)
        var results: [TrashResult] = []
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client"),
                      f.candidate("/Home/Library/Containers/com.spotify.client")]) { results = $0 }
        XCTAssertEqual(f.moved, ["/Home/Library/Containers/com.spotify.client"])
        XCTAssertEqual(results.first?.outcome, .failed(CocoaError(.fileWriteNoPermission).localizedDescription))
        XCTAssertEqual(results.last?.outcome, .moved)
    }

    // MARK: - Criterion 5: the log

    func testEveryOutcomeIsLoggedAndKeptFor30Days() {
        let f = Fixture(); defer { f.cleanup() }
        var saved = TrashState()
        saved.allowed = true
        saved.log = [TrashLogEntry(at: f.now.addingTimeInterval(-31 * 86_400), name: "old", path: "/Home/old", size: 1, moved: true),
                     TrashLogEntry(at: f.now.addingTimeInterval(-2 * 86_400), name: "recent", path: "/Home/recent", size: 2, moved: true)]
        f.storage.data = try! JSONEncoder().encode(saved)
        f.trash.open()
        XCTAssertEqual(f.trash.state.log.map(\.name), ["recent"])
        f.listing.change("/Home/Library/Containers/com.spotify.client", newItem: false)
        let changed = f.candidate("/Home/Library/Containers/com.spotify.client")
        f.listing.change("/Home/Library/Containers/com.spotify.client", newItem: true)
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client", size: 900 * Self.mb), changed]) { _ in }
        f.trash.record(name: "draft", path: "/Home/draft", size: 3, moved: true, reason: nil)
        let log = f.trash.state.log
        XCTAssertEqual(log.map(\.name), ["recent", "com.spotify.client", "com.spotify.client", "draft"])
        XCTAssertEqual(log.map(\.moved), [true, true, false, true])
        XCTAssertEqual(log.count > 2 ? log[2].reason : nil, "it changed since it was measured")
        XCTAssertEqual(log.count > 1 ? log[1].size : nil, 900 * Self.mb)
        XCTAssertEqual(f.storage.saved?.log, log, "Saved on this Mac")
    }

    // MARK: - Quit waits for the item moving

    func testQuitWaitsForTheItemMovingAndCallsOffTheRest() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        var ended = 0, results: [TrashResult] = []
        f.trash.whenMovesEnd { ended += 1 }
        XCTAssertEqual(ended, 1, "Nothing moving: Quit goes on at once")
        f.duringMove = { _ in
            guard ended == 1 else { return }
            f.trash.whenMovesEnd { ended += 1 }
            XCTAssertEqual(ended, 1, "Waits for the item moving")
        }
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client"),
                      f.candidate("/Home/Library/Containers/com.spotify.client"),
                      f.candidate("/Home/Library/Preferences/com.spotify.client.plist")]) { results = $0 }
        XCTAssertEqual(ended, 2)
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.spotify.client"])
        XCTAssertEqual(results.map(\.outcome), [.moved, .notStarted, .notStarted])
    }

    func testQuitWaitsUntilTheOutcomeIsSaved() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.mainQueue = []
        var ended = 0
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client")]) { _ in }
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.spotify.client"], "setup: moved; the outcome isn't back yet")
        f.trash.whenMovesEnd { ended += 1 }
        XCTAssertEqual(ended, 0, "The outcome isn't saved yet")
        f.runMain()
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(f.storage.saved?.log.map(\.name), ["com.spotify.client"], "Saved before Quit goes on")
    }

    func testTurningTheSwitchOffStopsTheItemsNotYetMoved() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.duringMove = { _ in if f.trash.allowed { try? f.trash.setAllowed(false) } }
        var results: [TrashResult] = []
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client"),
                      f.candidate("/Home/Library/Containers/com.spotify.client"),
                      f.candidate("/Home/Library/Preferences/com.spotify.client.plist")]) { results = $0 }
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.spotify.client"])
        XCTAssertEqual(results.map(\.outcome), [.moved, .refused(SafeTrash.offReason), .refused(SafeTrash.offReason)])
    }

    func testAStopReasonHoldsForTheRestOfTheBatch() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        var answers: [String?] = [nil, "Slack was opened; quit it first", nil]
        var results: [TrashResult] = []
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client"),
                      f.candidate("/Home/Library/Containers/com.spotify.client"),
                      f.candidate("/Home/Library/Preferences/com.spotify.client.plist")],
                     stopIf: { answers.isEmpty ? nil : answers.removeFirst() }) { results = $0 }
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.spotify.client"], "Closed again before the third: still stopped")
        XCTAssertEqual(results.map(\.outcome), [.moved, .refused("Slack was opened; quit it first"), .refused("Slack was opened; quit it first")])
    }

    func testQuitBeforeAMoveStartsMovesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.background = []
        var results: [TrashResult] = [], ended = 0
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client")]) { results = $0 }
        XCTAssertTrue(f.trash.isMoving)
        f.trash.whenMovesEnd { ended += 1 }
        XCTAssertEqual(ended, 1, "Not started: called off at once")
        f.runBackground()
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(results.map(\.outcome), [.notStarted])
        XCTAssertFalse(f.trash.isMoving)
    }

    // MARK: - Criterion 2: uninstall an app

    func testUninstallReviewsTheAppAndAllItsFilesAndMovesWhatIsChecked() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        XCTAssertEqual(f.model?.canUninstall, true)
        f.answer = { _ in [0, 1, 2] }
        f.request(.uninstall)
        let review = f.reviews.first
        XCTAssertEqual(review?.title, "Uninstall Slack?")
        XCTAssertEqual(review?.items.map(\.shownPath), ["/Applications/Slack.app", "~/Library/Caches/com.tinyspeck.slackmacgap",
                                                        "~/Library/Application Support/Slack", "~/Library/Preferences/com.tinyspeck.slackmacgap.plist"])
        XCTAssertEqual(review?.items.map(\.checked), [true, true, true, true], "Everything that belongs to the app is checked")
        XCTAssertEqual(review?.needsReviewMark, false)
        XCTAssertEqual(f.moved, ["/Applications/Slack.app", "/Home/Library/Caches/com.tinyspeck.slackmacgap",
                                 "/Home/Library/Application Support/Slack"])
        let size = DiskText.size(3_000 * Self.mb, unit: .decimal)
        XCTAssertEqual(f.model?.message, "Moved 3 items (\(size)) to the Trash. The space is freed when you empty the Trash.")
        XCTAssertEqual(f.model?.showTrashShown, true)
        XCTAssertFalse(f.model?.apps.contains { $0.name == "Slack" } ?? true, "Measured again afterwards")
        f.request(.showTrash)
        XCTAssertEqual(f.trashShown, 1)
    }

    func testCancelMovesNothing() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.answer = { _ in nil }
        f.request(.uninstall)
        XCTAssertEqual(f.reviews.count, 1)
        XCTAssertEqual(f.moved, [])
        XCTAssertNil(f.model?.message)
    }

    func testTheSwitchAppleAppsAndRunningAppsAreRefusedBeforeAnyReview() {
        let f = Fixture(); defer { f.cleanup() }
        f.trash.open()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.request(.uninstall)
        XCTAssertEqual(f.model?.message, "Turn on “Allow Move to Trash” in Settings to remove apps and files.")
        try? f.trash.setAllowed(true)
        f.request(.selectApp("/Applications/Safari.app"))
        XCTAssertEqual(f.model?.canUninstall, false, "Apple's apps are never offered")
        f.request(.uninstall)
        XCTAssertEqual(f.model?.message, "Apple's apps can't be removed here.")
        f.running = ["/Applications/Slack.app"]
        f.request(.selectApp("/Applications/Slack.app"))
        f.request(.uninstall)
        XCTAssertEqual(f.model?.message, "Quit Slack first, then try again.")
        XCTAssertEqual(f.reviews, [])
        XCTAssertEqual(f.moved, [])
    }

    func testAnAppStartedDuringTheReviewIsNotRemoved() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.answer = { review in f.running = ["/Applications/Slack.app"]; return Set(review.items.indices) }
        f.request(.uninstall)
        XCTAssertEqual(f.moved, [])
        XCTAssertEqual(f.model?.message, "Quit Slack first, then try again.")
    }

    func testAnAppOpenedDuringTheMoveStopsTheRest() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.answer = { _ in [1, 2, 3] }
        f.duringMove = { _ in f.running = ["/Applications/Slack.app"] }
        f.request(.uninstall)
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.tinyspeck.slackmacgap"], "Nothing more once Slack is open")
        XCTAssertTrue(f.model?.message?.contains("Couldn't move Slack: Slack was opened; quit it first.") ?? false, f.model?.message ?? "")
    }

    func testWhenNoSizeIsKnownTheResultSaysSo() {
        let f = Fixture(unreadableCache: true); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.answer = { review in Set(review.items.indices.filter { review.items[$0].shownPath.contains("/Caches/") }) }
        f.request(.uninstall)
        XCTAssertEqual(f.moved, ["/Home/Library/Caches/com.tinyspeck.slackmacgap"])
        XCTAssertEqual(f.model?.message, "Moved 1 item (size unknown) to the Trash. The space is freed when you empty the Trash.")
    }

    func testAPartSizeStaysAtLeastInTheReviewAndTheResult() {
        let f = Fixture(partSize: true); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.request(.uninstall)
        let review = f.reviews.first
        XCTAssertEqual(review?.items[2].size, "at least " + DiskText.size(1_200 * Self.mb, unit: .decimal))
        XCTAssertEqual(review?.bytes, [500 * Self.mb, 1_300 * Self.mb, 1_200 * Self.mb, 4_000])
        XCTAssertEqual(review?.exact, [true, true, false, true])
        let size = DiskText.size(3_000 * Self.mb + 4_000, unit: .decimal)
        XCTAssertEqual(f.model?.message, "Moved 4 items (at least \(size)) to the Trash. The space is freed when you empty the Trash.")
        XCTAssertNil(f.trash.state.log.first { $0.name == "Slack" }?.size, "The log doesn't show a part size as the whole")
    }

    func testAnItemThatCouldNotBeReadIsShownAndStays() {
        let f = Fixture(unreadablePlist: true); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.request(.uninstall)
        let review = f.reviews.first
        XCTAssertEqual(review?.items.last?.shownPath, "~/Library/Preferences/com.tinyspeck.slackmacgap.plist")
        XCTAssertEqual(review?.items.last?.enabled, false, "Shown, and can't be checked")
        XCTAssertEqual(review?.items.last?.checked, false)
        XCTAssertEqual(f.moved.count, 3)
        XCTAssertTrue(f.model?.message?.contains("Couldn't move com.tinyspeck.slackmacgap.plist: it couldn't be read.") ?? false,
                      f.model?.message ?? "no message")
    }

    func testManyRefusalsPointToTheFullListInSettings() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        for path in ["/Home/Library/Caches/com.tinyspeck.slackmacgap", "/Home/Library/Application Support/Slack",
                     "/Home/Library/Preferences/com.tinyspeck.slackmacgap.plist"] {
            f.refuse[path] = CocoaError(.fileWriteNoPermission)
        }
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.request(.uninstall)
        let size = DiskText.size(500 * Self.mb, unit: .decimal)
        XCTAssertEqual(f.model?.message, "Moved 1 item (\(size)) to the Trash. The space is freed when you empty the Trash. "
                       + "Couldn't move 3 items; Settings › Move to Trash lists each one with the reason.")
    }

    func testALargeRemovalNeedsTheReviewMark() {
        let f = Fixture(bigApp: true); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Big.app"))
        f.answer = { _ in nil }
        f.request(.uninstall)
        XCTAssertEqual(f.reviews.first?.needsReviewMark, true, "More than 10 GB")
    }

    func testAnItemChangedAfterMeasuringStaysAndIsNamed() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectApp("/Applications/Slack.app"))
        f.listing.change("/Home/Library/Caches/com.tinyspeck.slackmacgap", newItem: true)
        f.request(.uninstall)
        XCTAssertEqual(f.moved.count, 3)
        XCTAssertFalse(f.moved.contains("/Home/Library/Caches/com.tinyspeck.slackmacgap"))
        XCTAssertTrue(f.model?.message?.contains("Couldn't move com.tinyspeck.slackmacgap: it changed since it was measured.") ?? false,
                      f.model?.message ?? "no message")
    }

    // MARK: - Criterion 3: leftovers the owner ticked (Issue #448)

    func testTickedLeftoversAreReviewedCheckedAndOnlyCheckedItemsMove() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.selectLeftover("com.spotify.client"))
        XCTAssertEqual(f.model?.canTrashLeftover, false, "nothing ticked yet")
        f.request(.tickLeftover("com.spotify.client", true))
        XCTAssertEqual(f.model?.canTrashLeftover, true)
        f.answer = { _ in [1] }
        f.request(.trashLeftover)
        let review = f.reviews.first
        XCTAssertEqual(review?.title, "Move Spotify's files to the Trash?")
        XCTAssertEqual(review?.items.count, 3)
        XCTAssertEqual(review?.items.map(\.checked), [true, true, true], "the owner already chose them; any can still be unticked")
        XCTAssertEqual(f.moved, ["/Home/Library/Containers/com.spotify.client"])
    }

    /// Review r1: once reviewed, a leftover is unticked, so a file the owner kept isn't offered checked again.
    func testAReviewedLeftoverIsUntickedAfterTheMove() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        f.request(.tickLeftover("com.spotify.client", true))
        f.answer = { _ in [1] }
        f.request(.trashLeftover)
        XCTAssertEqual(f.moved, ["/Home/Library/Containers/com.spotify.client"])
        XCTAssertEqual(f.model?.leftovers.first { $0.id == "com.spotify.client" }?.ticked, false, "the kept files stay listed, unticked")
        XCTAssertEqual(f.model?.canTrashLeftover, false)
    }

    /// Review r1: when the name is a guess, the review names the identifier.
    func testAGuessedNameIsNotUsedInTheReviewTitle() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home/Library/Preferences", [f.listing.file("com.tinyspeck.slackmacgap.plist", 4_000),
                                                       f.listing.file("com.spotify.client.plist", 2_000),
                                                       f.listing.file("com.example.tool2.plist", 1_000)])
        f.allow()
        f.showApps()
        f.request(.tickLeftover("com.example.tool2", true))
        f.answer = { _ in nil }
        f.request(.trashLeftover)
        XCTAssertEqual(f.reviews.first?.title, "Move com.example.tool2's files to the Trash?")
    }

    func testSeveralTickedLeftoversAreReviewedTogether() {
        let f = Fixture(); defer { f.cleanup() }
        f.listing.folder("/Home/Library/Preferences", [f.listing.file("com.tinyspeck.slackmacgap.plist", 4_000),
                                                       f.listing.file("com.spotify.client.plist", 2_000),
                                                       f.listing.file("com.example.oldtool.plist", 1_000)])
        f.allow()
        f.showApps()
        f.request(.tickLeftover("com.spotify.client", true))
        f.request(.tickLeftover("com.example.oldtool", true))
        f.answer = { _ in nil }
        f.request(.trashLeftover)
        let review = f.reviews.first
        XCTAssertEqual(review?.title, "Move the files of 2 removed apps to the Trash?")
        XCTAssertEqual(Set(review?.items.map(\.shownPath) ?? []), ["~/Library/Caches/com.spotify.client", "~/Library/Containers/com.spotify.client",
            "~/Library/Preferences/com.spotify.client.plist", "~/Library/Preferences/com.example.oldtool.plist"])
        XCTAssertTrue(f.moved.isEmpty, "Cancel moves nothing")
    }

    // MARK: - The page's controls

    func testThePageButtonsFollowTheSelection() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        f.showApps()
        let uninstall: NSButton? = Self.find(f.apps.view, "apps.uninstall")
        let leftover: NSButton? = Self.find(f.apps.view, "apps.leftover.trash")
        XCTAssertEqual(uninstall?.isEnabled, false)
        XCTAssertEqual(leftover?.isEnabled, false)
        f.request(.selectApp("/Applications/Slack.app"))
        XCTAssertEqual(uninstall?.isEnabled, true)
        XCTAssertEqual(uninstall?.title, "Uninstall Slack…")
        f.answer = { _ in nil }
        Self.click(uninstall)
        XCTAssertEqual(f.reviews.count, 1, "The button asks for the review")
        f.request(.selectLeftover("com.spotify.client"))
        XCTAssertEqual(leftover?.isEnabled, false, "a selected leftover isn't ticked")
        XCTAssertEqual(uninstall?.isEnabled, false)
        f.request(.tickLeftover("com.spotify.client", true))
        XCTAssertEqual(leftover?.isEnabled, true)
    }

    // MARK: - The review list itself

    func testTheReviewListCountsWhatIsCheckedAndGuardsALargeRemoval() {
        let items = (0..<3).map { TrashReview.Item(shownPath: "~/Library/Caches/item\($0)", size: "1 GB", checked: $0 != 1) }
        let review = TrashReview(title: "Uninstall Big?", items: items, bytes: [Self.gb, Self.gb, Self.gb], exact: [true, true, true],
                                 unit: .decimal, needsReviewMark: true, button: "Move to Trash")
        let panel = TrashReviewPanel(review)
        let boxes = (0..<3).compactMap { Self.find(panel, "trash.review.item.\($0)", as: NSButton.self) }
        XCTAssertEqual(boxes.map(\.state), [.on, .off, .on], "As the review says")
        guard boxes.count == 3 else { return XCTFail("One checkbox per item") }
        XCTAssertEqual(panel.chosen, [0, 2])
        let total: NSTextField? = Self.find(panel, "trash.review.total")
        XCTAssertEqual(total?.stringValue, "2 of 3 items · \(DiskText.size(2 * Self.gb, unit: .decimal))")
        XCTAssertFalse(panel.canMove, "A large removal waits for the review mark")
        let mark: NSButton? = Self.find(panel, "trash.review.mark")
        mark?.state = .on
        Self.click(mark)
        XCTAssertTrue(panel.canMove)
        boxes[1].state = .on
        Self.click(boxes[1])
        XCTAssertEqual(panel.chosen, [0, 1, 2])
        XCTAssertEqual(total?.stringValue, "3 of 3 items · \(DiskText.size(3 * Self.gb, unit: .decimal))")
        for box in boxes { box.state = .off; Self.click(box) }
        XCTAssertFalse(panel.canMove, "Nothing checked, nothing to move")
        let small = TrashReviewPanel(TrashReview(title: "t", items: [items[0]], bytes: [0], exact: [false], unit: .decimal,
                                                 needsReviewMark: false, button: "Move to Trash"))
        XCTAssertNil(Self.find(small, "trash.review.mark", as: NSButton.self))
        XCTAssertTrue(small.canMove)
        XCTAssertEqual((Self.find(small, "trash.review.total", as: NSTextField.self))?.stringValue, "1 of 1 item · size unknown")
        let part = TrashReviewPanel(TrashReview(title: "t", items: [items[0], items[2]], bytes: [Self.gb, Self.gb], exact: [true, false],
                                                unit: .decimal, needsReviewMark: false, button: "Move to Trash"))
        XCTAssertEqual((Self.find(part, "trash.review.total", as: NSTextField.self))?.stringValue,
                       "2 of 2 items · at least \(DiskText.size(2 * Self.gb, unit: .decimal))", "A part size keeps its known part")
        let locked = TrashReviewPanel(TrashReview(title: "t", items: [TrashReview.Item(shownPath: "~/x", size: "No access", checked: false, enabled: false)],
                                                  bytes: [0], exact: [false], unit: .decimal, needsReviewMark: false, button: "Move to Trash"))
        XCTAssertEqual((Self.find(locked, "trash.review.item.0", as: NSButton.self))?.isEnabled, false)
    }

    // MARK: - Settings: the switch, the log and Show Trash

    func testSettingsHasTheSwitchTheLogAndShowTrash() {
        let f = Fixture(); defer { f.cleanup() }
        f.trash.open()
        let settings = SettingsPageController(commands: { nil }, login: { nil },
                                              trash: { f.trash }, confirm: { _, _ in true })
        settings.attach()
        let allow: NSButton? = Self.find(settings.view, "settings.trash.allow")
        let log: NSTextField? = Self.find(settings.view, "settings.trash.log")
        XCTAssertEqual(allow?.state, .off)
        XCTAssertEqual(log?.stringValue, "Nothing moved to the Trash in the last 30 days")
        allow?.state = .on
        Self.click(allow)
        XCTAssertTrue(f.trash.allowed)
        f.trash.record(name: "Slack.app", path: "/Applications/Slack.app", size: 500 * Self.mb, moved: true, reason: nil)
        XCTAssertTrue(log?.stringValue.contains("Slack.app") ?? false, log?.stringValue ?? "")
        XCTAssertTrue(log?.stringValue.contains(DiskText.size(500 * Self.mb, unit: .decimal)) ?? false, log?.stringValue ?? "")
        for index in 0..<12 {
            f.trash.record(name: "item\(index)", path: "/Home/item\(index)", size: Self.mb, moved: true, reason: nil)
        }
        f.trash.record(name: "kept.plist", path: "/Home/Library/kept.plist", size: nil, moved: false, reason: "it changed since it was measured")
        for index in 0..<12 { XCTAssertTrue(log?.stringValue.contains("item\(index)") ?? false, "Every item of the 30 days is listed") }
        XCTAssertTrue(log?.stringValue.contains("kept.plist · not moved: it changed since it was measured") ?? false, log?.stringValue ?? "")
        XCTAssertNotNil(log?.enclosingScrollView, "The full list scrolls")
        Self.click(Self.find(settings.view, "settings.trash.show"))
        XCTAssertEqual(f.trashShown, 1)
        allow?.state = .off
        Self.click(allow)
        XCTAssertFalse(f.trash.allowed)
    }

    // MARK: - The window and the app

    func testTheWindowsDiskPageAsksTheSwitchAndLogsItsMoves() throws {
        let f = Fixture(); defer { f.cleanup() }
        f.trash.open()
        var logged: [String] = []
        let disk = DiskEnvironment(listing: f.listing, workers: 1, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
                                   chooseFolder: { nil }, volumeUsage: { _ in nil }, startTicker: { _, _ in {} },
                                   observeUnmount: { _ in {} }, log: { logged.append($0) })
        let guarded = MainWindowController.guardedDisk(disk, trash: { f.trash })
        XCTAssertFalse(guarded.trashAllowed(), "Off in Settings")
        XCTAssertFalse(MainWindowController.guardedDisk(disk, trash: { nil }).trashAllowed(), "No SafeTrash: nothing moves")
        XCTAssertEqual(guarded.trashGate?()(), false)
        try f.trash.setAllowed(true)
        XCTAssertTrue(guarded.trashAllowed())
        let gate = guarded.trashGate?()
        XCTAssertEqual(gate?(), true)
        try f.trash.setAllowed(false)
        XCTAssertEqual(gate?(), false, "A gate taken at the question sees the switch turned off")
        try f.trash.setAllowed(true)
        guarded.recordTrash("old.zip", "/Home/old.zip", 2 * Self.mb, true, nil)
        XCTAssertEqual(f.trash.state.log.map(\.name), ["old.zip"])
    }

    func testQuitWaitsForTheTrashThroughTheWindow() {
        let f = Fixture(); defer { f.cleanup() }
        f.allow()
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let window = MainWindowController.compose(host: .init(configureAccessory: {}, createWindow: { _ in }, showAndActivate: {},
                                                              hideWindow: {}), runtime: runtime, clock: { 0 }, deliverOnMain: { $0() })
        defer { window.shutdown() }
        window.bindTrash(f.trash)
        var ended = 0
        f.duringMove = { _ in window.whenFileActionsEnd { ended += 1 } ; XCTAssertEqual(ended, 0) }
        f.trash.move([f.candidate("/Home/Library/Caches/com.spotify.client")]) { _ in }
        XCTAssertEqual(ended, 1, "Quit went on once the item was moved")
    }

    func testTheAppOpensTheTrashSettingsAtLaunch() throws {
        let f = Fixture(); defer { f.cleanup() }
        var saved = TrashState(); saved.allowed = true
        f.storage.data = try JSONEncoder().encode(saved)
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let app = AppDelegate(preferences: PreferencesStore(persistence: FakePreferencesStorage(PreferencesSchema())),
                              runtime: runtime, controllers: [], trash: f.trash)
        try app.startMonitoring()
        defer { (app.topbarCommands as? TopbarController)?.shutdown() }
        XCTAssertTrue(f.trash.allowed, "The saved switch is read at launch")
    }
}

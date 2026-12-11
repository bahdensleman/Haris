import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import DiskScanCore
@testable import BatteryBar

/// Issue #577 (owner decision D-057): Haris is free for everyone. Every feature works
/// with no license and no trial, nothing in the window speaks of paying, and the app
/// keeps no payment code: it never contacts Polar and never touches the Keychain, so
/// what past buyers have saved there is never read, changed or deleted.
/// Fakes and synthetic data only: no Keychain, network, owner files, preferences or Polar.
final class FreeForEveryoneTests: XCTestCase {

    // MARK: - Criterion 1: the formerly gated tools work for everyone

    func testDiskSpeedMeasuresForEveryone() {
        var preparations = 0
        let environment = DiskSpeedEnvironment(prepare: { _, _ in preparations += 1 }, execute: { _, _, _, _ in })
        let tool = madeForEveryone(DiskSpeedController.init, environment, DiagnosticLease())
        let folder = URL(fileURLWithPath: "/synthetic")
        tool.select(folder)
        XCTAssertEqual(tool.folder, folder, "Anyone can choose the folder to measure")
        XCTAssertNil(tool.startReason, "Nothing stands between a person and Start")
        XCTAssertTrue(tool.canStart, "Start is available to everyone")
        XCTAssertTrue(tool.start(), "Disk Speed starts for everyone")
        XCTAssertEqual(preparations, 1, "The measurement really begins")
        XCTAssertNil(Self.paymentReason(tool.message), tool.message)
    }

    func testConnectionHistoryRecordsForEveryone() {
        var observers: [(ConnectionPathState) -> Void] = []
        var preference = false
        var saves = 0
        let environment = ConnectionHistoryEnvironment(
            load: { $0(ConnectionHistory()) }, save: { _, done in saves += 1; done(true) },
            clear: { $0(ConnectionHistory()) }, flush: { $0() },
            recordingEnabled: { preference }, setRecording: { preference = $0 },
            observe: { observers.append($0); return {} },
            now: { Date(timeIntervalSince1970: 100) }, monotonic: { 0 })
        let tool = madeForEveryone(ConnectionHistoryController.init, environment)
        tool.start()
        tool.setEnabled(true)
        XCTAssertTrue(tool.enabled, "Anyone can turn recording on")
        XCTAssertTrue(preference, "The choice is kept")
        XCTAssertTrue(tool.recording, "Recording runs for everyone")
        XCTAssertEqual(observers.count, 1, "The connection is followed")
        observers.last?(.available)
        XCTAssertEqual(tool.history.records.count, 1, "An observed change is recorded")
        XCTAssertGreaterThan(saves, 0, "and saved")
        XCTAssertNil(Self.paymentReason(tool.message), tool.message)
        tool.shutdown()
    }

    func testMacReportPreviewsAndSavesForEveryone() {
        var commits = 0
        let environment = HealthReportEnvironment(
            capture: HealthReportSnapshotTests.snapshot, render: { _ in Data([1]) },
            prepareWrite: { _, _, done in done(HealthReportStagedWrite(commit: { commits += 1; return true }, discard: {})) })
        let tool = madeForEveryone(HealthReportController.init, environment)
        tool.open()
        XCTAssertNotNil(tool.preview, "Everyone gets a preview")
        XCTAssertNotNil(tool.data, "with its PDF")
        XCTAssertTrue(tool.canSave, "and can save it")
        tool.save { choose in choose(URL(fileURLWithPath: "/synthetic/report.pdf")); return {} }
        XCTAssertEqual(commits, 1, "The report is written")
        XCTAssertEqual(tool.message, "Saved the preview as PDF.")
        tool.close()
    }

    /// Guard: the controller's own default already lets everyone scan.
    func testCrashHistoryScansWithItsDefaultSetUp() {
        var scans: [(CrashHistoryScan) -> Void] = []
        let tool = CrashHistoryController(environment: .init(scan: { scans.append($0); return {} }, watchSleep: { _ in {} }))
        tool.attach(); defer { tool.detach() }
        XCTAssertNil(Self.paymentReason(tool.message), tool.message)
        tool.scan()
        XCTAssertEqual(scans.count, 1, "Scan Reports reads for everyone")
        let report = CrashReport(id: "synthetic", name: "Sample Editor", date: Date(timeIntervalSince1970: 1_793_448_000), kind: .app)
        scans.last?(CrashHistoryScan(reports: [report], readableLocations: 1))
        XCTAssertEqual(tool.result?.reports, [report], "The result is shown")
    }

    /// Guard: the controller's own default already lets everyone refresh.
    func testOpenPortsRefreshesWithItsDefaultSetUp() {
        let quit = QuitAppsControllerTests.Fixture()
        var scans: [(OpenPortsScan) -> Void] = []
        let tool = OpenPortsController(environment: .init(uid: 501, now: { 100 }, scan: { scans.append($0); return {} },
                                                          watchSleep: { _ in {} }), quitApps: quit.owner)
        tool.attach(); defer { tool.detach() }
        XCTAssertNil(Self.paymentReason(tool.message), tool.message)
        tool.refresh()
        XCTAssertEqual(scans.count, 1, "Refresh Ports reads for everyone")
        let row = OpenPortRecord(id: "11-4-TCP", pid: 11, uid: 501, name: "Sample Server", port: 3000, transport: "TCP",
                                 scope: "This Mac only", quitIdentity: nil)
        scans.last?(OpenPortsScan(records: [row]))
        XCTAssertEqual(tool.result?.records, [row], "The snapshot is shown")
    }

    /// Guard: the manager's own default already lets everyone download.
    func testDownloadsStartAndResumeWithTheirDefaultSetUp() {
        let transport = DownloadsTests.Transport()
        let notifications = AlertsControllerTests.FakeNotifications()
        notifications.current = .authorized
        var next = 0
        let tool = DownloadManager(environment: DownloadsEnvironment(
            transport: transport, files: DownloadsTests.Files(), persistence: DownloadsTests.Memory(), notifications: notifications,
            now: { Date(timeIntervalSince1970: 2_000_000_000) }, newID: { next += 1; return "d\(next)" }))
        XCTAssertEqual(tool.add("https://example.com/files/a.zip"), .started, "A download starts for everyone")
        XCTAssertEqual(transport.calls.count, 1)
        tool.pause("d1")
        XCTAssertEqual(tool.items.first?.state, .paused)
        XCTAssertTrue(tool.resume("d1"), "and resumes for everyone")
        XCTAssertEqual(transport.calls.count, 2)
        tool.shutdown()
    }

    /// Guard: the controller's own default already keeps the Mac awake for everyone.
    func testSmartPowerKeepsTheMacAwakeWithItsDefaultSetUp() {
        let blocker = SmartPowerTests.Blocker()
        let power = SmartPowerTests.Power()
        power.state = PowerState(percent: 80, onCharger: true)
        let tool = SmartPowerController(blocker: blocker, power: power, storage: SmartPowerTests.Storage(),
                                        now: { Date(timeIntervalSince1970: 1_000_000) }, after: { _, _ in {} })
        tool.start(); defer { tool.shutdown() }
        XCTAssertTrue(tool.keepAwake(for: 3_600), "Keep Awake works for everyone")
        XCTAssertTrue(blocker.holding, "The (fake) Mac is kept awake")
        XCTAssertEqual(tool.status, .awake(until: Date(timeIntervalSince1970: 1_003_600), display: false))
    }

    /// Guard: with the controller's own default every rule reads what it needs.
    func testAnAlertRuleReadsWithTheDefaultSetUp() throws {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let storage = AlertsControllerTests.Storage()
        var saved = AlertSettings.withoutChargerGlow
        saved.heat.enabled = true
        storage.data = try JSONEncoder().encode(saved)
        let alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: storage),
                                      notifications: AlertsControllerTests.FakeNotifications(), clock: { 0 },
                                      processes: BusyAppAlertsTests.Sampler())
        alerts.start(); defer { alerts.shutdown() }
        XCTAssertEqual(alerts.reading, [.sensors], "The Heat rule reads the sensors for everyone")
    }

    /// Guard: the refresh's own default already keeps the Disk breakdown up to date for everyone.
    func testTheDiskBreakdownRefreshesOnItsOwnWithTheDefaultSetUp() {
        let f = DiskAutoRefreshTests.Fixture(start: false)
        let refresh = DiskAutoRefresh(store: f.store, environment: f.environment)
        refresh.start()
        let outcome = f.fire(wait: false)
        f.track(refresh.running)
        f.settle { outcome() != nil }
        XCTAssertEqual(outcome(), .finished)
        XCTAssertEqual(f.store.current, DiskAutoRefreshTests.refreshed, "The automatic refresh records a new breakdown")
        refresh.shutdown()
        f.cleanup()
    }

    /// Guard: the Settings switch is editable and its note never asks for payment.
    func testTheDiskBreakdownSettingIsEditableForEveryone() throws {
        let store = DiskBreakdownStore(persistence: DiskBreakdownTests.MemoryFile(), settings: DiskBreakdownTests.MemoryFile())
        store.record(DiskAutoRefreshTests.manual)
        let page = SettingsPageController(commands: { nil }, login: { nil }, diskBreakdown: { store },
                                          now: { DiskAutoRefreshTests.refreshDate }, confirm: { _, _ in false })
        page.attach(); defer { page.detach() }
        let keep = try XCTUnwrap(Self.views(page.view).first { $0.accessibilityIdentifier() == "settings.disk.keep" } as? NSButton)
        XCTAssertTrue(keep.isEnabled, "Keep it up to date can be changed by everyone")
        let status = try XCTUnwrap((Self.views(page.view).first { $0.accessibilityIdentifier() == "settings.disk.status" } as? NSTextField)?.stringValue)
        XCTAssertTrue(status.hasPrefix("Last scan"), status)
        XCTAssertNil(Self.paymentReason(status), status)
    }

    /// Guard: Reports, Disk, Apps and Alerts open their real pages, nothing locked.
    func testReportsDiskAppsAndAlertsOpenTheirRealPagesForEveryone() throws {
        let f = WindowFixture(); defer { f.cleanup() }
        let ownControls: [(WindowPage, String)] = [(.reports, "reports.export"), (.disk, "disk.scan"), (.apps, "apps."), (.alerts, "alerts.")]
        for (page, control) in ownControls {
            f.window.select(page)
            let root = try XCTUnwrap(f.root)
            let ids = Self.views(root).filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.accessibilityIdentifier() }
            XCTAssertTrue(ids.contains { $0 == control || (control.hasSuffix(".") && $0.hasPrefix(control)) },
                          "\(page.title) shows its own page (\(control))")
            XCTAssertFalse(ids.contains("pro.root"), "\(page.title) is never replaced by a locked stand-in")
            let item = Self.views(root).first { $0.accessibilityIdentifier() == "sidebar.item.\(page.rawValue)" }
            XCTAssertEqual(item?.accessibilityLabel(), page.title, "\(page.title) is not marked locked in the sidebar")
        }
        XCTAssertNotNil(f.window.diskPage, "The Disk page is built")
        XCTAssertNotNil(f.window.appsPage, "The Apps page is built")
        XCTAssertNotNil(f.window.reportsPage, "The Reports page is built")
    }

    // MARK: - Criterion 2: nothing in the window speaks of paying

    func testTheWindowShowsNoTrialBadgeLockedPageOrPaymentWords() throws {
        let f = WindowFixture(); defer { f.cleanup() }
        var found: [String] = []
        for page in WindowPage.allCases {
            f.window.select(page)
            found += Self.paymentTraces(in: try XCTUnwrap(f.root)).map { "\(page.title): \($0)" }
        }
        XCTAssertEqual(found, [], "No trial badge, locked page, License card, tier pill or payment words on any page")
    }

    func testSettingsHasNoLicenseCard() {
        let page = SettingsPageController(commands: { nil }, login: { nil }, confirm: { _, _ in false })
        page.attach(); defer { page.detach() }
        let ids = Self.views(page.view).map { $0.accessibilityIdentifier() }
        XCTAssertFalse(ids.contains("settings.card.license"), "Settings has no License card")
        XCTAssertEqual(Self.paymentTraces(in: page.view), [], "Settings never mentions buying, a license or a trial")
    }

    func testTheExtensionsGalleryHasNoTierPillsOrProLabels() {
        let page = ExtensionsView(suggest: {})
        let cards = Self.views(page).filter { $0.accessibilityIdentifier().hasPrefix("extensions.card.") }
        XCTAssertFalse(cards.isEmpty, "setup: the gallery has its cards")
        let marked = cards.filter { card in
            (card.accessibilityLabel() ?? "").contains("Haris Pro") || Self.views(card).contains { Self.isTierPill($0) }
        }.map { $0.accessibilityIdentifier() }
        XCTAssertEqual(marked, [], "No card carries a Pro or Free pill or a \", Haris Pro\" label")
        XCTAssertEqual(Self.paymentTraces(in: page), [], "The gallery never mentions paying")
    }

    func testEveryToolPageIsFreeOfPaymentWords() throws {
        let tools = ToolFixture(); defer { tools.cleanup() }
        let page = tools.page
        page.attach(); defer { page.detach() }
        let opens: [(root: String, open: (ExtensionsView) -> Void)] = [
            ("healthReport.root", { $0.showHealthReport() }), ("driveHealth.root", { $0.showDriveHealth() }),
            ("crashHistory.root", { $0.showCrashHistory() }), ("externalDisks.root", { $0.showExternalDisks() }),
            ("diskSpeed.root", { $0.showDiskSpeed() }), ("downloads.root", { $0.showDownloads() }),
            ("networkSpeed.root", { $0.showNetworkSpeed() }), ("connectionHistory.root", { $0.showConnectionHistory() }),
            ("openPorts.root", { $0.showOpenPorts() }), ("quitApps.root", { $0.showQuitApps() }),
            ("intelApps.root", { $0.showIntelApps() }), ("smartPower.root", { $0.showSmartPower() }),
            ("screenTools.root", { $0.showScreenTools() })]
        var found: [String] = []
        for (rootID, open) in opens {
            open(page)
            let tool = try XCTUnwrap(Self.views(page).first { $0.accessibilityIdentifier() == rootID }, "\(rootID) opens")
            found += Self.paymentTraces(in: tool).map { "\(rootID): \($0)" }
            page.showGallery()
            XCTAssertNil(Self.views(page).first { $0.accessibilityIdentifier() == rootID }, "setup: back to the gallery")
        }
        XCTAssertEqual(found, [], "No tool page offers to buy, asks for a key, or carries a Pro or Free pill")
    }

    func testTheAlertsPageHasNoFreeMarks() {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        defer { runtime.shutdown() }
        let alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: AlertsControllerTests.Storage()),
                                      notifications: AlertsControllerTests.FakeNotifications(), clock: { 0 },
                                      processes: BusyAppAlertsTests.Sampler())
        alerts.start(); defer { alerts.shutdown() }
        let page = AlertsPageController(alerts: { alerts }, unit: { "celsius" }, formatTime: { _ in "10:41" },
                                        openSettings: {}, startTicker: { _, _ in {} })
        page.attach(); defer { page.detach() }
        XCTAssertFalse(Self.views(page.view).contains { Self.isTierPill($0) }, "Every rule works for everyone, so none is marked Free")
        XCTAssertEqual(Self.paymentTraces(in: page.view), [], "The Alerts page never mentions paying")
    }

    func testTheProblemReportMentionsNoLicense() throws {
        let reporter = ProblemReporter(
            snapshot: { ProblemReport(lines: ["Haris 1.5.0 (150)", "macOS 27.0 · arm64", "Drive health: Not checked yet"]) },
            open: { _ in true }, present: { _ in })
        reporter.show(); defer { reporter.shutdown() }
        let content = try XCTUnwrap(reporter.panel?.contentView)
        XCTAssertEqual(Self.paymentTraces(in: content), [], "The report and its notes never mention a license or a trial")
    }

    /// A row saved while a trial ended (reason `licenseLost`) still reads, without Pro.
    func testOldConnectionHistoryRowsAreDescribedWithoutPro() throws {
        let saved = #"{"id":"00000000-0000-0000-0000-000000000001","startWall":0,"state":"unknown","startKnown":false,"endReason":"licenseLost"}"#
        let row = try JSONDecoder().decode(ConnectionRecord.self, from: Data(saved.utf8))
        let text = ConnectionHistoryView.describe(row)
        XCTAssertNil(Self.paymentReason(text), text)
    }

    // MARK: - Criteria 3 and 4: no payment code; Polar and the Keychain are never reached

    func testNoSourceFileContactsPolarOrUsesTheKeychain() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appendingPathComponent("Sources")
        // Every walk or read error fails the test: an unreadable folder or Swift file must not pass unseen.
        var errors: [String] = []
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: [.isRegularFileKey],
                                                                 options: [], errorHandler: { url, error in
            errors.append("walk \(url.path): \(error.localizedDescription)"); return true
        }))
        var swiftRead = 0, polar: [String] = [], keychain: [String] = []
        for case let url as URL in walker {
            let name = String(url.path.dropFirst(package.path.count + 1))
            let isFile: Bool
            do { isFile = try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true } catch {
                errors.append("kind \(name): \(error.localizedDescription)"); continue
            }
            guard isFile else { continue }
            let text: String
            if url.pathExtension == "swift" {
                do { text = try String(contentsOf: url, encoding: .utf8); swiftRead += 1 } catch {
                    errors.append("read \(name): \(error.localizedDescription)"); continue
                }
            } else {
                // Other files (for example Finder's .DS_Store) are scanned only when they are text.
                guard let other = try? String(contentsOf: url, encoding: .utf8) else { continue }
                text = other
            }
            if text.contains("polar.sh") { polar.append(name) }
            if text.contains("SecItem") { keychain.append(name) }
        }
        XCTAssertEqual(errors, [], "Every folder and Swift file under Sources could be read")
        XCTAssertGreaterThan(swiftRead, 100, "setup: the package's Swift sources were read (146 on 2026-12-10)")
        XCTAssertEqual(polar, [], "No file in Sources names polar.sh: Haris never contacts Polar")
        XCTAssertEqual(keychain, [], "No file in Sources calls SecItem: old Keychain items are never read, changed or deleted")
    }

    // MARK: - The word sweep itself

    /// Guard on the matcher every sweep above relies on: whole words, any case, Apple names excepted.
    func testThePaymentWordMatcherJudgesWholeWordsInAnyCase() {
        for text in ["Get pro", "PRO", "Haris Pro", "Buy Pro", "Upgrade to PRO today", " free ", "HARIS PRO"] {
            XCTAssertNotNil(Self.paymentReason(text), "\(text.debugDescription) speaks of paying")
        }
        for text in ["Haris problem report", "MacBook Pro", "M3 Pro", "keeps 5 GiB free", "process", "protected",
                     "Mac Pro", "iPad Pro", "Pro Display XDR", "M4 Pro chip", "productivity", "approved"] {
            XCTAssertNil(Self.paymentReason(text), "\(text.debugDescription) does not speak of paying")
        }
        XCTAssertTrue(Self.isTierPill(NSTextField(labelWithString: "PRO")), "an upper-case pill is still a tier pill")
        XCTAssertFalse(Self.isTierPill(NSTextField(labelWithString: "keeps 5 GiB free")), "a sentence is not a pill")
    }

    // MARK: - Fixtures

    /// The whole window, composed as the app does, with fake disks and apps and no trial.
    private final class WindowFixture {
        let runtime = MenuMonitoringRuntime(service: MonitoringService(sources: [], clock: { 0 }), startPulse: { _ in {} }, clock: { 0 })
        let listing = DiskFakeListing()
        let alerts: AlertsController
        var root: NSView?
        var window: MainWindowController!

        init() {
            listing.root("/Home")
            listing.folder("/Home", [listing.file("notes", 500_000)])
            listing.root("/Applications")
            listing.folder("/Applications", [listing.dir("Slack.app")])
            listing.folder("/Applications/Slack.app", [listing.file("Slack", 1_000_000)])
            let listing = self.listing
            let disk = DiskEnvironment(listing: listing, workers: 1, clock: { 0 }, homePath: { "/Home" }, externalVolumes: { [] },
                                       chooseFolder: { nil }, volumeUsage: { _ in nil }, startTicker: { _, _ in {} },
                                       observeUnmount: { _ in {} },
                                       actions: DiskActions(reveal: { _ in }, copyPath: { _ in }, open: { _ in }, quickLook: { _ in },
                                                            confirmDownload: { _ in false }, moveToTrash: { _ in },
                                                            confirmTrash: { _ in false }),
                                       onMain: { $0() })
            let apps = AppsEnvironment(
                listing: listing, workers: 1, clock: { 0 }, homePath: { "/Home" }, appFolders: { ["/Applications"] },
                bundleInfo: { _ in nil }, lastUsed: { _ in nil }, isRegistered: { _ in false },
                now: { Date(timeIntervalSince1970: 0) }, reveal: { _ in }, icon: { _ in nil },
                inBackground: { $0() }, onMain: { $0() })
            alerts = AlertsController(runtime: runtime, store: AlertSettingsStore(persistence: AlertsControllerTests.Storage()),
                                      notifications: AlertsControllerTests.FakeNotifications(), clock: { 0 },
                                      processes: BusyAppAlertsTests.Sampler())
            window = MainWindowController.compose(
                host: .init(configureAccessory: {}, createWindow: { [unowned self] in root = $0 }, showAndActivate: {}, hideWindow: {}),
                runtime: runtime, clock: { 0 }, deliverOnMain: { $0() },
                diskEnvironment: { disk }, appsEnvironment: { apps },
                contactSupport: {}, reportProblem: {}, openUninstallGuide: {}, suggest: {},
                confirm: { _, _ in false }, openActivityMonitor: { false })
            let store = DiskBreakdownStore(persistence: DiskBreakdownTests.MemoryFile(), settings: DiskBreakdownTests.MemoryFile())
            store.record(DiskAutoRefreshTests.manual)
            alerts.start()
            window.bindAlerts(alerts)
            window.bindDiskBreakdown(store)
            window.open()
        }
        func cleanup() { window.shutdown(); alerts.shutdown(); runtime.shutdown() }
    }

    /// The Extensions page with a fake owner behind every tool that has one.
    private final class ToolFixture {
        let quit = QuitAppsControllerTests.Fixture()
        let notifications = AlertsControllerTests.FakeNotifications()
        let downloads: DownloadManager
        let smartPower: SmartPowerController
        let crashHistory: CrashHistoryController
        let openPorts: OpenPortsController
        let diskSpeed: DiskSpeedController
        let connectionHistory: ConnectionHistoryController
        let healthReport: HealthReportController
        let page: ExtensionsView

        init() {
            notifications.current = .authorized
            downloads = DownloadManager(environment: DownloadsEnvironment(
                transport: DownloadsTests.Transport(), files: DownloadsTests.Files(), persistence: DownloadsTests.Memory(),
                notifications: notifications))
            let power = SmartPowerTests.Power()
            power.state = PowerState(percent: 80, onCharger: true)
            smartPower = SmartPowerController(blocker: SmartPowerTests.Blocker(), power: power, storage: SmartPowerTests.Storage(),
                                              now: { Date(timeIntervalSince1970: 1_000_000) }, after: { _, _ in {} })
            smartPower.start()
            crashHistory = CrashHistoryController(environment: .init(scan: { _ in {} }, watchSleep: { _ in {} }))
            openPorts = OpenPortsController(environment: .init(uid: 501, now: { 100 }, scan: { _ in {} }, watchSleep: { _ in {} }),
                                            quitApps: quit.owner)
            diskSpeed = madeForEveryone(DiskSpeedController.init,
                                        DiskSpeedEnvironment(prepare: { _, _ in }, execute: { _, _, _, _ in }), DiagnosticLease())
            connectionHistory = madeForEveryone(ConnectionHistoryController.init, ConnectionHistoryEnvironment(
                load: { $0(ConnectionHistory()) }, save: { _, done in done(true) }, clear: { $0(ConnectionHistory()) }, flush: { $0() },
                recordingEnabled: { false }, setRecording: { _ in }, observe: { _ in {} },
                now: { Date(timeIntervalSince1970: 100) }, monotonic: { 0 }))
            connectionHistory.start()
            healthReport = madeForEveryone(HealthReportController.init, HealthReportEnvironment(
                capture: HealthReportSnapshotTests.snapshot, render: { _ in Data([1]) }, prepareWrite: { _, _, done in done(nil) }))
            let awake = AwakeEnvironment(assertions: { [] }, process: { _ in nil }, ownPID: 1, now: { Date(timeIntervalSince1970: 0) })
            let (downloads, smartPower, crashHistory, openPorts) = (downloads, smartPower, crashHistory, openPorts)
            let (diskSpeed, connectionHistory, healthReport) = (diskSpeed, connectionHistory, healthReport)
            page = ExtensionsView(suggest: {}, downloads: { downloads }, smartPower: { smartPower },
                                  crashHistory: { crashHistory }, openPorts: { openPorts }, awake: { awake },
                                  healthReport: { healthReport }, connectionHistory: { connectionHistory },
                                  diskSpeed: { diskSpeed })
        }
        func cleanup() {
            smartPower.shutdown()
            downloads.shutdown()
            connectionHistory.shutdown()
            healthReport.close()
        }
    }

    // MARK: - Reading what is shown

    static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    /// Every piece of text a view shows or gives to VoiceOver.
    private static func texts(of view: NSView) -> [String] {
        var shown: [String] = []
        if let field = view as? NSTextField { shown += [field.stringValue, field.placeholderString ?? ""] }
        if let button = view as? NSButton { shown += [button.title, button.alternateTitle] }
        if let menu = view as? NSPopUpButton { shown += menu.itemTitles }
        if let segments = view as? NSSegmentedControl { shown += (0..<segments.segmentCount).compactMap { segments.label(forSegment: $0) } }
        if let text = view as? NSTextView { shown.append(text.string) }
        shown += [view.accessibilityLabel() ?? "", view.accessibilityTitle() ?? "", view.accessibilityHelp() ?? "", view.toolTip ?? ""]
        return shown.filter { !$0.isEmpty }
    }

    /// A small tier label: exactly "Pro" or "Free" in any case, never a sentence such as "keeps 5 GiB free".
    static func isTierPill(_ view: NSView) -> Bool {
        guard let field = view as? NSTextField else { return false }
        return isTierWord(field.stringValue)
    }
    private static func isTierWord(_ text: String) -> Bool {
        ["pro", "free"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Why a text speaks of paying, or nil. Whole words only, in any case: "Haris problem
    /// report" is not "Haris Pro", while "Get pro" and "PRO" are. An open-source license
    /// (GPL) is not payment, and Apple's own product names (MacBook Pro, M3 Pro) are not Pro.
    static func paymentReason(_ text: String) -> String? {
        if isTierWord(text) { return "tier pill" }
        func has(_ pattern: String, in value: String = text) -> Bool {
            value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        for phrase in ["haris pro", "buy pro", "license key", "days left", "pro trial", "trial ended"]
        where has(#"\b"# + NSRegularExpression.escapedPattern(for: phrase) + #"\b"#) {
            return phrase
        }
        if has(#"\btrials?\b"#) { return "trial" }
        let lower = text.lowercased()
        if has(#"\blicen[cs]"#),
           !["gpl", "general public license", "open source", "open-source"].contains(where: lower.contains) { return "license" }
        // Apple's own product names are not Haris Pro.
        let products = text.replacingOccurrences(of: #"\b(MacBook|iMac|Mac|AirPods|iPad|iPhone|M[0-9]+)( [0-9]+)? Pro\b|\bPro Display\b"#,
                                                 with: "", options: [.regularExpression, .caseInsensitive])
        if has(#"\bpro\b"#, in: products) { return "Pro" }
        return nil
    }

    /// An identifier that belongs to payment: a License card, a trial badge, a lock or a buy/key/Pro control.
    static func isPaymentIdentifier(_ id: String) -> Bool {
        id.lowercased().split(separator: ".").contains { ["pro", "buy", "license", "trial"].contains(String($0)) }
    }

    /// Everything under `root` that still speaks of paying, hidden views included.
    static func paymentTraces(in root: NSView) -> [String] {
        var found: [String] = []
        for view in views(root) {
            let id = view.accessibilityIdentifier()
            if isPaymentIdentifier(id) { found.append("identifier \(id)") }
            for text in texts(of: view) {
                guard let why = paymentReason(text) else { continue }
                found.append("\(why): \(text.debugDescription)" + (id.isEmpty ? "" : " [\(id)]"))
            }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0).inserted }
    }
}

// MARK: - Tools whose initialiser still takes the payment gate

// Until the removal, Disk Speed, Connection History and Mac Report take the payment gate
// as their last argument, with no default. These helpers never name it: today they pass
// what the app passes for someone with no license and no trial (false). Once the gate is
// gone the initialiser no longer has that argument and the plain form below is chosen,
// so the tests above stay unchanged. The removal may delete the gated forms.

private func madeForEveryone<A, Made>(_ make: (A, @escaping () -> Bool) -> Made, _ a: A) -> Made { make(a, { false }) }
private func madeForEveryone<A, Made>(_ make: (A) -> Made, _ a: A) -> Made { make(a) }
private func madeForEveryone<A, B, Made>(_ make: (A, B, @escaping () -> Bool) -> Made, _ a: A, _ b: B) -> Made {
    make(a, b, { false })
}
private func madeForEveryone<A, B, Made>(_ make: (A, B) -> Made, _ a: A, _ b: B) -> Made { make(a, b) }

import AppKit
import BatteryBarPlatform
import BatteryBarCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var topbarCommands: (any TopbarCommands)?
    private var preferences: PreferencesStore?
    private var monitoringRuntime: MenuMonitoringRuntime?
    private var sourceSet: ModuleSourceSet?
    private var wakeEpoch: UInt64 = 0
    private var terminationRequested = false
    /// Set when Quit is asked, before any wait; cleanup keeps its own guard above.
    private var quitRequested = false
    /// True from the Quit request on, also while Quit waits for the Trash.
    var isQuitting: Bool { quitRequested || terminationRequested }
    private var mainWindow: MainWindowController?
    private var combined: CombinedStatusItemController?
    private var powerObserver: PowerSourceObserver?
    private var login: LoginLaunchController?
    private var alerts: AlertsController?
    private var openPorts: OpenPortsController?
    private var crashHistory: CrashHistoryController?
    private var quitApps: QuitAppsController?
    private var screenTools: ScreenToolsController?
    private var diskHealth: DiskHealthController?
    private let diagnosticLease = DiagnosticLease()
    private var historyQuitFlushed = false
    private var healthReport: HealthReportController?
    private var connectionHistory: ConnectionHistoryController?
    private var networkSpeed: NetworkSpeedController?
    private var diskSpeed: DiskSpeedController?
    private var externalDisks: ExternalDisksController?
    private var reports: ReportsRecorder?
    private var trash: SafeTrash?
    /// The last whole disk scan's largest items, shared by the Disk page and the Overview.
    private var diskBreakdown: DiskBreakdownStore?
    /// Keeps that record up to date while the Mac charges.
    private var diskRefresh: DiskAutoRefresh?
    /// The Downloads extension: downloads go on with the window closed.
    private var downloads: DownloadManager?
    /// The Smart Power extension: keeps the Mac awake with the window closed.
    private var smartPower: SmartPowerController?
    /// Task 1.12: the Report a Problem panel, shared by every menu and Settings.
    private var reporter: ProblemReporter?
    /// Task 1.8: asks once per launch to move a copy that runs outside Applications.
    private var installNudge: InstallNudge?
    /// 1.1.1 T1: asks once for Full Disk Access; set at launch.
    var accessIntro: FullDiskAccessIntro?
    /// Sparkle in the app; the window, menus and Settings reach it through AppUpdates.
    private var updates: (any AppUpdates)?
    /// The routing menu; the menu items hold it only weakly.
    private var mainMenu: MainMenu?
    /// Shows the saved appearance on the app's windows and menus.
    private var applyAppearance: ((AppAppearance) -> Void)?
    private let workspaceNotifications: NotificationCenter
    override init() { workspaceNotifications = NSWorkspace.shared.notificationCenter; super.init() }
    /// Injected composition never consults NSApp or the owner’s preferences.
    init(preferences: PreferencesStore, runtime: MenuMonitoringRuntime, controllers: [ModuleController],
         mainWindow: MainWindowController? = nil, combined: CombinedStatusItemController? = nil,
         login: LoginLaunchController? = nil,
         alerts: AlertsController? = nil,
         reports: ReportsRecorder? = nil, trash: SafeTrash? = nil, diskBreakdown: DiskBreakdownStore? = nil,
         diskRefresh: DiskAutoRefresh? = nil, downloads: DownloadManager? = nil,
         smartPower: SmartPowerController? = nil, diskHealth: DiskHealthController? = nil,
         healthReport: HealthReportController? = nil,
         connectionHistory: ConnectionHistoryController? = nil,
         networkSpeed: NetworkSpeedController? = nil,
         diskSpeed: DiskSpeedController? = nil,
         externalDisks: ExternalDisksController? = nil,
         screenTools: ScreenToolsController? = nil, quitApps: QuitAppsController? = nil, crashHistory: CrashHistoryController? = nil, openPorts: OpenPortsController? = nil,
         workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         updates: (any AppUpdates)? = nil,
         applyAppearance: ((AppAppearance) -> Void)? = nil) {
        self.preferences = preferences
        self.workspaceNotifications = workspaceNotifications
        self.updates = updates
        self.reports = reports
        self.trash = trash
        self.diskBreakdown = diskBreakdown
        self.diskRefresh = diskRefresh
        self.downloads = downloads
        self.smartPower = smartPower
        self.diskHealth = diskHealth
        self.healthReport = healthReport
        self.externalDisks = externalDisks; self.diskSpeed = diskSpeed; self.networkSpeed = networkSpeed; self.connectionHistory = connectionHistory
        self.screenTools = screenTools; self.quitApps = quitApps; self.crashHistory = crashHistory; self.openPorts = openPorts
        self.applyAppearance = applyAppearance
        self.alerts = alerts
        self.login = login
        self.monitoringRuntime = runtime
        self.controllers = controllers
        self.mainWindow = mainWindow
        self.combined = combined
        super.init()
    }
    /// Injected composition uses the same helper as native startup.
    convenience init(preferences: PreferencesStore, runtime: MenuMonitoringRuntime,
                     controllers: [ModuleController], clock: @escaping () -> Double,
                     mainWindowFactory: @escaping (MenuMonitoringRuntime, @escaping () -> Double) -> MainWindowController) {
        self.init(preferences: preferences, runtime: runtime, controllers: controllers)
        installMainWindow(runtime: runtime, clock: clock, factory: mainWindowFactory)
    }
    private func installMainWindow(runtime: MenuMonitoringRuntime, clock: @escaping () -> Double,
        factory: (MenuMonitoringRuntime, @escaping () -> Double) -> MainWindowController) {
        mainWindow = factory(runtime, clock)
    }
    /// Shared composition entry; injected callers never need native app state.
    func composeMainWindow(launchEvidence: WindowLaunchEvidence?) {
        mainWindow?.launch(WindowLaunchClassifier.classify(launchEvidence))
    }
    func openMainWindow() { mainWindow?.open(); userOpenedWindow() }
    func openSettings() { mainWindow?.openSettings(); userOpenedWindow() }
    /// The person opened the window, from any menu: the deferred first-run questions may follow.
    private func userOpenedWindow() { installNudge?.userOpened(); accessIntro?.userOpened() }
    func handleMainWindowReopen() -> Bool { openMainWindow(); return false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleMainWindowReopen()
    }

    func startMonitoring() throws {
        precondition(Thread.isMainThread)
        guard !terminationRequested, topbarCommands == nil else { return }
        guard let preferences, let monitoringRuntime else { return }
        try preferences.open()
        guard let schema = preferences.live else { throw PreferencesFailure.invalidSchema }
        precondition(monitoringRuntime.configure(intervals: schema.intervals))
        let owner = TopbarController(store: preferences, runtime: monitoringRuntime,
            projectVisibility: { [weak self] in self?.projectVisibility($0) })
        topbarCommands = owner
        for controller in controllers { controller.bindTopbarCommands(owner) }
        combined?.bindTopbarCommands(owner)
        mainWindow?.bindTopbarCommands(owner)
        if let applyAppearance {
            // Applied at once with the saved choice, then only when it changes.
            var shown: AppAppearance?
            _ = owner.observe { _, snapshot in
                guard snapshot.appearance != shown else { return }
                shown = snapshot.appearance
                applyAppearance(snapshot.appearance)
            }
        }
        if let login { mainWindow?.bindLogin(login) }
        projectVisibility(schema)
        if let healthReport { mainWindow?.bindHealthReport(healthReport) }
        if let connectionHistory { connectionHistory.start(); mainWindow?.bindConnectionHistory(connectionHistory) }
        if let networkSpeed { mainWindow?.bindNetworkSpeed(networkSpeed) }
        if let diskSpeed { mainWindow?.bindDiskSpeed(diskSpeed) }
        if let externalDisks { mainWindow?.bindExternalDisks(externalDisks) }
        if let openPorts { mainWindow?.bindOpenPorts(openPorts) }
        if let crashHistory { mainWindow?.bindCrashHistory(crashHistory) }
        if let quitApps { mainWindow?.bindQuitApps(quitApps) }
        if let screenTools { mainWindow?.bindScreenTools(screenTools) }
        if let diskHealth {
            alerts?.bindDiskHealth(diskHealth)
            mainWindow?.bindDiskHealth(diskHealth)
        }
        alerts?.start()
        if let alerts { mainWindow?.bindAlerts(alerts) }
        reports?.start()
        if let reports { mainWindow?.bindReports(reports) }
        trash?.open()
        if let trash { mainWindow?.bindTrash(trash) }
        if let diskBreakdown { mainWindow?.bindDiskBreakdown(diskBreakdown) }
        diskRefresh?.start()
        downloads?.load()
        if let downloads { mainWindow?.bindDownloads(downloads) }
        if let smartPower {
            if let downloads {
                smartPower.downloadsRunning = { [weak downloads] in downloads?.items.contains { $0.state == .running } ?? false }
                _ = downloads.observe { [weak smartPower] in smartPower?.downloadsChanged() }
            }
            smartPower.start()
            mainWindow?.bindSmartPower(smartPower)
        }
        if let updates { mainWindow?.bindUpdates(updates) }
        // Sleep stops the speed tests and Connection History; wake resumes them.
        workspaceNotifications.addObserver(
            self, selector: #selector(diagnosticWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(
            self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// Show the incoming presentation before hiding the outgoing one, so shared
    /// categories keep their demand and current readings across a mode switch.
    /// A mode switch also hands over reads in flight for categories both presentations show.
    private func projectVisibility(_ schema: PreferencesSchema) {
        let combinedMode = schema.mode == MenuBarMode.combined.rawValue && combined != nil
        if combinedMode {
            let outgoing = Set(controllers.filter(\.isShown).compactMap(\.module.category))
            combined?.apply(schema)
            combined?.setShown(true, joining: outgoing)
        }
        let outgoing = combined?.isShown == true && !combinedMode ? Set(combined?.order ?? []) : []
        for controller in controllers {
            guard let category = controller.module.category else { continue }
            let key = category == .ram ? "memory" : category.rawValue
            controller.setShown(!combinedMode && schema.visible.contains(key), joinInFlight: outgoing.contains(category))
        }
        if !combinedMode { combined?.setShown(false) }
    }

    private var controllers: [ModuleController] = []

    /// Left-to-right order in the menu bar (same as Stats' default module set).
    /// 1.2: the drawn panel an item shows on a left click, for the items that have one.
    static func popover(for module: Module, runtime: MenuMonitoringRuntime, commands: @escaping () -> (any TopbarCommands)?,
                        history: @escaping () -> [ReportPoint], actions: PopoverActions, version: String,
                        chip: @escaping () -> String? = { nil }, health: DiskHealthController? = nil,
                        breakdown: DiskBreakdownStore? = nil,
                        naming: ProcessNaming) -> ModulePopover? {
        let identify = naming.record
        if module is CPUModule {
            return CPUPopoverController(runtime: runtime, chip: chip, actions: actions, version: version, identify: identify)
        }
        if module is GPUModule {
            // The left click opens the popover; the right-click text menu (with Memory in use) is unchanged.
            return GPUPopoverController(runtime: runtime, commands: commands, apps: LiveGPUAppsSampler(), actions: actions, version: version,
                                        identify: naming.pid, showing: { naming.showing("gpu", $0) })
        }
        if module is RAMModule {
            return MemoryPopoverController(runtime: runtime, commands: commands, actions: actions, version: version, identify: identify)
        }
        if module is DiskModule {
            return DiskPopoverController(runtime: runtime, commands: commands, health: health, breakdown: breakdown,
                                         actions: actions, version: version)
        }
        if module is NetworkModule {
            return NetworkPopoverController(runtime: runtime, commands: commands, latency: LiveRouterLatencySampler(),
                                            apps: LiveNetworkAppsSampler(), actions: actions, version: version,
                                            identify: naming.pid, showing: { naming.showing("network", $0) })
        }
        if module is SensorsModule {
            return TemperaturePopoverController(runtime: runtime, commands: commands, actions: actions, version: version)
        }
        guard module is BatteryModule else { return nil }
        let battery = BatteryPopoverActions(openBattery: { actions.openPage(.battery) }, openSettings: actions.openSettings,
                                            quit: actions.quit, updates: actions.updates)
        return BatteryPopoverController(runtime: runtime, commands: commands, history: history, actions: battery, version: version,
                                        identify: identify)
    }

    /// `identify` names the CPU text menu's rows; it has no default, so the live app cannot drop it unseen (B7).
    static func makeModules(driver: any ModuleDriving, identify: ((ProcessRecord) -> ProcessIdentity)?) -> [Module] {
        return [CPUModule(driver: driver, identify: identify), GPUModule(driver: driver), RAMModule(driver: driver),
                DiskModule(driver: driver), NetworkModule(driver: driver), SensorsModule(driver: driver),
                BatteryModule(driver: driver)]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchEvidence = WindowLaunchClassifier.captureCurrentEvent()
        NSApp.setActivationPolicy(.accessory) // no Dock icon
        // HIG fix 1: never shown in an accessory app; it routes ⌘C, ⌘V, ⌘W, ⌘, and the rest.
        let mainMenu = MainMenu(openSettings: { [weak self] in self?.openSettings() }, showAbout: AboutHaris.show)
        self.mainMenu = mainMenu
        NSApp.mainMenu = mainMenu.menu
        ProcessInfo.processInfo.disableAutomaticTermination("Menu bar monitor")

        let clock = { ProcessInfo.processInfo.systemUptime }
        let sources = ModuleSourceSet.live(clock: clock)
        sourceSet = sources
        // 1.1.1 T4a item 1: wake only when a read is due or one has finished.
        let pulse = MonitoringPulse.live(clock: clock)
        let service = MonitoringService(sources: sources.monitoringSources,
            clock: clock, invalidateBaseline: { [weak sources] in sources?.invalidate(source: $0) },
            settled: { [weak pulse] in pulse?.settled($0) })
        let runtime = MenuMonitoringRuntime(service: service, startPulse: pulse.start,
                                            scheduleNext: pulse.schedule, clock: clock)
        monitoringRuntime = runtime
        let domain = Bundle.main.bundleIdentifier ?? "com.bysamra.Haris"
        preferences = PreferencesStore(persistence: PreferencesPersistenceAdapter(defaults: .standard, domain: domain))
        // B7: one place names every process list (the Overview, the popovers, the CPU text menu and Busy App).
        let resolver = ProcessIdentityResolver(environment: .live())
        let naming = ProcessNaming.live(resolver)
        let identify = naming.record
        // NSStatusBar inserts each new item on the left; preserve existing order.
        installMainWindow(runtime: runtime, clock: clock, factory: { MainWindowController.live(runtime: $0, clock: $1, identify: identify) })
        // Sales task 5: made only here, in the live launch; Sparkle checks about once a day.
        updates = SparkleUpdates()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        // Made before the menu-bar items, so the disk popover can follow them (1.2); neither reads anything yet.
        screenTools = ScreenToolsController.live()
        quitApps = QuitAppsController(environment: .live())
        crashHistory = CrashHistoryController(environment: .live())
        if let quitApps { openPorts = OpenPortsController(environment: .live(), quitApps: quitApps) }
        diskHealth = DiskHealthController.live(clock: clock)
        externalDisks = ExternalDisksController.live(naming: naming, lease: diagnosticLease)
        connectionHistory = ConnectionHistoryController.live()
        networkSpeed = NetworkSpeedController.live(lease: diagnosticLease)
        diskSpeed = DiskSpeedController.live(lease: diagnosticLease)
        healthReport = HealthReportController.live(capture: { [weak self] in
            return Self.captureHeldReport(runtime: runtime, health: self?.diskHealth?.snapshot,
                diskSpeed: self?.diskSpeed?.latest, networkSpeed: self?.networkSpeed?.latest,
                version: version, now: Date(), monotonic: clock())
        })
        let diskBreakdown = DiskBreakdownStore(persistence: DiskBreakdownFile.live, settings: DiskBreakdownFile.liveSettings)
        self.diskBreakdown = diskBreakdown
        let popoverActions = PopoverActions(
            openPage: { [weak self] in self?.openMainWindow(); self?.mainWindow?.select($0) },
            openSettings: { [weak self] in self?.openSettings() }, quit: { NSApp.terminate(nil) },
            updates: { [weak self] in self?.updates })
        controllers = Self.makeModules(driver: runtime, identify: identify).reversed().map {
            ModuleController(module: $0, runtime: runtime, openMainWindow: { [weak self] in self?.openMainWindow() },
                             openSettings: { [weak self] in self?.openSettings() }, updates: { [weak self] in self?.updates },
                             contactSupport: SupportMail.open, reportProblem: { [weak self] in self?.reporter?.show() },
                             showAbout: AboutHaris.show,
                             popover: Self.popover(for: $0, runtime: runtime, commands: { [weak self] in self?.topbarCommands },
                                                   history: { [weak self] in self?.reports?.history.points ?? [] },
                                                   actions: popoverActions, version: version,
                                                   chip: { DeviceSpecsReader.live().chip }, health: self.diskHealth,
                                                   breakdown: diskBreakdown, naming: naming))
        }
        login = LoginLaunchController(service: SystemLoginService(), bundleURL: Bundle.main.bundleURL)
        // Reads only state Haris already holds; nothing is collected for the report.
        reporter = ProblemReporter(snapshot: { [weak self] in
            let info = Bundle.main.infoDictionary
            let history: ReportsHistoryState? = self?.reports.map {
                $0.readOnly ? .newerVersion : $0.loadFailed ? .loadFailed : $0.saveFailed ? .saveFailed : .saved
            }
            return ProblemReport.make(version: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String,
                system: ProcessInfo.processInfo.operatingSystemVersion, architecture: .current,
                driveHealth: self?.diskHealth?.snapshot?.result.state, notifications: self?.alerts?.permission, history: history)
        }, open: { NSWorkspace.shared.open($0) })
        mainWindow?.reportProblem = { [weak self] in self?.reporter?.show() }
        // Task 1.8 (light): say so when a release copy runs outside Applications.
        let bundleURL = Bundle.main.bundleURL
        let location = InstallLocation.assess(bundleURL: bundleURL, homeDirectory: NSHomeDirectory(),
            isRelease: InstallLocation.isRelease(teamIdentifier: InstallLocation.teamIdentifier(of: bundleURL),
                                                 environment: ProcessInfo.processInfo.environment))
        let revealInstall = { InstallLocation.reveal(location.revealTarget(bundleURL: bundleURL)) }
        installNudge = InstallNudge(location: location, ask: InstallNudge.alert, reveal: { _ in revealInstall() },
                                    canPresent: InstallNudge.noOtherModal, terminating: { [weak self] in self?.isQuitting ?? true })
        mainWindow?.bindInstall(location, reveal: revealInstall)
        // One notification service: Alerts and Downloads share macOS's one delegate.
        let notifications = SystemNotificationService()
        // The screen glow (B10) is drawn only while an alert shows; the alerts own it
        // and take it away when they shut down.
        let glow = ScreenGlowPresenter(
            displays: { NSScreen.screens.compactMap(GlowDisplay.init) },
            pointerDisplay: {
                let pointer = NSEvent.mouseLocation
                return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }.flatMap(GlowDisplay.id)
            },
            mainDisplay: { NSScreen.main.flatMap(GlowDisplay.id) },
            schedule: { seconds, work in
                let item = DispatchWorkItem(block: work)
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
                return { item.cancel() }
            })
        alerts = AlertsController(runtime: runtime,
            store: AlertSettingsStore(persistence: AlertSettingsDefaultsAdapter(defaults: .standard)),
            notifications: notifications, clock: clock,
            temperatureUnit: { [weak self] in self?.topbarCommands?.snapshot.schema.temperature ?? "celsius" },
            processes: LiveProcessSampler.named(by: resolver),
            glow: glow, reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
        reports = ReportsRecorder(runtime: runtime, persistence: ReportsFile.live)
        trash = SafeTrash(environment: .live(), persistence: TrashFile.live)
        diskRefresh = DiskAutoRefresh(store: diskBreakdown, environment: .live())
        downloads = DownloadManager(environment: .live(notifications: notifications))
        smartPower = SmartPowerController(blocker: IOPMSleepBlocker(), power: RuntimePowerWatcher(runtime: runtime),
                                          storage: DefaultsSmartPowerStorage(defaults: .standard), after: { seconds, work in
            let timer = Timer(timeInterval: seconds, repeats: false) { _ in work() }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            return { timer.invalidate() }
        })
        applyAppearance = { NSApp.appearance = $0.named.flatMap(NSAppearance.init(named:)) }
        combined = CombinedStatusItemController(modules: controllers.map(\.module), runtime: runtime,
            actions: .init(openMainWindow: { [weak self] in self?.openMainWindow() },
                           openSettings: { [weak self] in self?.openSettings() },
                           refreshAll: { [weak self] in self?.refreshAll() },
                           quit: { NSApp.terminate(nil) }, updates: { [weak self] in self?.updates },
                           contactSupport: SupportMail.open, reportProblem: { [weak self] in self?.reporter?.show() },
                           showAbout: AboutHaris.show))
        do { try startMonitoring(); runtime.pulse() }
        catch {
            showStartupFailure(error)
            return
        }
        composeMainWindow(launchEvidence: launchEvidence)
        // The nudge defers its alert itself, so it never blocks startup.
        let launchReason = WindowLaunchClassifier.classify(launchEvidence)
        installNudge?.launched(launchReason)
        // 1.1.1 T1: ask once for Full Disk Access, after the nudge, over the window.
        accessIntro = FullDiskAccessIntro(persistence: FullDiskAccessIntroDefaults(defaults: .standard), granted: FullDiskAccess.live,
            present: { [weak self] in self?.mainWindow?.presentFullDiskAccess() ?? false },
            canPresent: InstallNudge.noOtherModal, terminating: { [weak self] in self?.isQuitting ?? true })
        accessIntro?.launched(launchReason)
        powerObserver = PowerSourceObserver { [weak self] in self?.powerSourceChanged() }
        powerObserver?.start()
    }

    @objc private func diagnosticWillSleep() { diskSpeed?.cancel(); networkSpeed?.cancel(); connectionHistory?.sleep() }
    @objc private func didWake() { handleWake() }
    func handleWake() {
        connectionHistory?.wake()
        alerts?.wake()
        diskHealth?.wake()
        smartPower?.wake()
        wakeEpoch &+= 1
        monitoringRuntime?.wake(epoch: wakeEpoch)
        // After the runtime hands over readings from before sleep, and before new reads start.
        reports?.wake()
        monitoringRuntime?.pulse()
    }
    /// A charger was plugged in or out: read charge and power at once, not health;
    /// an automatic disk refresh stops on the battery.
    func powerSourceChanged() {
        monitoringRuntime?.readNow(.batteryCharge)
        diskRefresh?.powerChanged()
    }
    /// Passive report boundary: copies existing consumer frames, never subscribes,
    /// pulses, refreshes sources or starts a benchmark.
    static func captureHeldReport(runtime: MenuMonitoringRuntime, health: DiskHealthSnapshot? = nil,
                                  diskSpeed: DiskSpeedResult? = nil, networkSpeed: NetworkSpeedResult? = nil,
                                  version: String, now: Date, monotonic: Double) -> HealthReportSnapshot {
        let samples = ModuleCategory.allCases.flatMap { runtime.read(category: $0, force: false) }.flatMap(\.samples)
        return .capture(samples: samples, health: health, diskSpeed: diskSpeed, networkSpeed: networkSpeed,
                        version: version, now: now, monotonic: monotonic)
    }
    @objc func refreshAll() {
        monitoringRuntime?.refreshAll()
        monitoringRuntime?.pulse()
    }
    /// One deadline covers all diagnostic, port-reader and file-action participants.
    var quitTimeout: TimeInterval = 10
    var quitClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private enum QuitParticipant: Hashable { case report, diskSpeed, networkSpeed, history, openPorts, fileActions }
    private final class QuitWait {
        var remaining = Set<QuitParticipant>(), registering = true, deferred = false, answered = false
        var ended: Bool { !registering && remaining.isEmpty }
    }
    private var quitWait: QuitWait?
    var afterDelay: (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    var replyToTermination: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// The text is an argument, never the format.
    var log: (String) -> Void = { NSLog("Haris: %@", $0) }
    /// Request cancellation/flush concurrently and wait at most `quitTimeout` in total.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitRequested = true
        // The deadline starts before E's tools detach: their cancellation counts toward it.
        let started = quitClock()
        openPorts?.detach()
        crashHistory?.detach()
        quitApps?.detach()
        screenTools?.detach()
        if let wait = quitWait { return wait.ended || wait.answered ? .terminateNow : .terminateLater }
        let wait = QuitWait(), reply = replyToTermination, log = self.log
        quitWait = wait
        let answer = {
            guard wait.deferred, !wait.answered else { return }
            wait.answered = true; reply(true)
        }
        // Register every participant before starting cancellation: callbacks may be synchronous.
        let participants: [(QuitParticipant, (@escaping () -> Void) -> Void)] = [
            (.report, { [self] done in healthReport?.close(); if let healthReport { healthReport.whenIdle(done) } else { done() } }),
            (.diskSpeed, { [self] done in diskSpeed?.cancel(); if let diskSpeed { diskSpeed.whenIdle(done) } else { done() } }),
            (.networkSpeed, { [self] done in networkSpeed?.cancel(); if let networkSpeed { networkSpeed.whenIdle(done) } else { done() } }),
            (.history, { [self] done in
                if let connectionHistory { connectionHistory.shutdown { [weak self] in self?.historyQuitFlushed = true; done() } }
                else { done() }
            }),
            (.openPorts, { [self] done in if let openPorts { openPorts.whenIdle(done) } else { done() } }),
            (.fileActions, { [self] done in if let mainWindow { mainWindow.whenFileActionsEnd(done) } else { done() } })
        ]
        wait.remaining = Set(participants.map { $0.0 })
        for (id,participant) in participants {
            participant {
                guard wait.remaining.remove(id) != nil else { return }
                if wait.ended { answer() }
            }
        }
        wait.registering = false
        if wait.ended { quitWait=nil; return .terminateNow }
        wait.deferred = true
        afterDelay(max(0,quitTimeout - max(0,quitClock() - started))) {
            guard !wait.answered else { return }
            log(wait.remaining.contains(.fileActions) ? "Quit before a move to the Trash ended; look in the Trash for the item."
                : wait.remaining.contains(.openPorts) ? "Quit before the owned port reader finished cleanup."
                : "Quit before diagnostic cleanup completed.")
            answer()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        openPorts?.detach()
        crashHistory?.detach()
        quitApps?.detach()
        screenTools?.detach(); screenTools = nil
        precondition(Thread.isMainThread)
        guard !terminationRequested else { return }
        terminationRequested = true
        // A report panel left open sends nothing.
        reporter?.shutdown()
        reporter = nil
        // At once: running downloads pause and the list is saved before anything else ends.
        downloads?.shutdown()
        downloads = nil
        // The Mac may sleep again at once; macOS would also drop the hold when Haris ends.
        smartPower?.shutdown()
        smartPower = nil
        if let owner = topbarCommands as? TopbarController {
            owner.shutdown { [weak self] in self?.finishTermination() }
        } else {
            finishTermination()
        }
    }
    private func finishTermination() {
        mainMenu?.stop()
        powerObserver?.stop()
        powerObserver = nil
        workspaceNotifications.removeObserver(self)
        topbarCommands = nil
        mainWindow?.shutdown()
        mainWindow = nil
        controllers.forEach { $0.shutdown() }
        combined?.shutdown()
        combined = nil
        alerts?.shutdown()
        alerts = nil
        if !historyQuitFlushed { connectionHistory?.shutdown() }
        connectionHistory = nil
        healthReport?.close(); healthReport = nil
        networkSpeed?.cancel()
        networkSpeed = nil
        diskSpeed?.cancel()
        diskSpeed = nil
        externalDisks?.stopRemaining()
        externalDisks = nil
        diskHealth?.shutdown()
        diskHealth = nil
        reports?.shutdown()
        reports = nil
        trash?.shutdown()
        trash = nil
        diskRefresh?.shutdown()
        diskRefresh = nil
        monitoringRuntime?.shutdown()
        controllers.removeAll()
        monitoringRuntime = nil
        sourceSet = nil
    }

    /// Settings that can't be read or saved at launch stop the app with an explanation.
    private func showStartupFailure(_ error: Error) {
        NSLog("Haris: settings operation failed: %@", "\(error)")
        let alert = NSAlert()
        alert.messageText = "Couldn't open Haris settings"
        if (error as? PreferencesFailure) == .unsupportedSchema {
            alert.informativeText = "These settings were created by a newer Haris version. Open that version to use them. Your settings have been preserved."
        } else if preferences?.recoveryRequired == true {
            alert.informativeText = "Haris couldn't restore its saved settings after a failed write. Further changes are blocked. Restart Haris after resolving the settings storage problem."
        } else {
            alert.informativeText = "Monitoring couldn't start because settings could not be read or saved. Check access to the app's settings and reopen Haris."
        }
        alert.addButton(withTitle: "Quit Haris")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        NSApp.terminate(nil)
    }
}

extension AppAppearance {
    /// nil follows the system.
    var named: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }
}

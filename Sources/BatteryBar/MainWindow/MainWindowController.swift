import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// Captured evidence only; no native event construction is needed by tests.
struct WindowLaunchEvidence {
    enum Property { case loginItem, unrecognized }
    let eventClass: String
    let eventID: String
    let property: Property?
}
enum WindowLaunchClassifier {
    static func classify(_ evidence: WindowLaunchEvidence?) -> WindowLaunchReason {
        guard let evidence, evidence.eventClass == code(FourCharCode(kCoreEventClass)),
              evidence.eventID == code(FourCharCode(kAEOpenApplication)) else { return .unknown }
        switch evidence.property {
        case .loginItem: return .loginItem
        case .unrecognized: return .unknown
        case nil: return .manual
        }
    }

    private static func code(_ value: FourCharCode) -> String {
        String(bytes: [24,16,8,0].map { UInt8(truncatingIfNeeded: value >> $0) }, encoding: .ascii) ?? ""
    }

    /// Snapshot once, before startup work can replace the current Apple event.
    static func captureCurrentEvent() -> WindowLaunchEvidence? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return nil }
        let property: WindowLaunchEvidence.Property?
        if event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil {
            property = .loginItem
        } else if let launchProperty = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) {
            property = launchProperty.enumCodeValue == OSType(keyAELaunchedAsLogInItem) ? .loginItem : .unrecognized
        } else if event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsServiceItem)) != nil {
            property = .unrecognized
        } else {
            property = nil
        }
        return .init(eventClass: code(event.eventClass), eventID: code(event.eventID), property: property)
    }
}

/// Thin facade; injected construction performs no native access.
final class MainWindowController {
    private var temperatureCommands: (any TopbarCommands)?
    func bindTopbarCommands(_ commands: any TopbarCommands) {
        temperatureCommands = commands; topbarPage?.ownersChanged(); batteryPage?.ownersChanged(); alertsPage?.ownersChanged()
        settingsPage?.ownersChanged(); diskPage?.ownersChanged(); appsPage?.ownersChanged(); reportsPage?.ownersChanged()
    }
    /// The Battery page once created; it follows the shared temperature unit.
    private weak var batteryPage: BatteryPageController?
    /// The Topbar page once created; binding owners refreshes it if shown.
    private weak var topbarPage: TopbarPageController?
    private var login: LoginLaunchController?
    /// The Settings page reads and changes the one shared Launch at Login state.
    func bindLogin(_ login: LoginLaunchController) { self.login = login; settingsPage?.ownersChanged() }
    /// Task 1.8: where Haris runs from, for the Settings line and its Show in Finder.
    private var install: (location: InstallLocation, reveal: () -> Void)?
    func bindInstall(_ location: InstallLocation, reveal: @escaping () -> Void) {
        install = (location, reveal); settingsPage?.ownersChanged()
    }
    private var alerts: AlertsController?
    /// The Alerts page edits the app's one set of alerts.
    func bindAlerts(_ alerts: AlertsController) { self.alerts = alerts; alertsPage?.ownersChanged() }
    /// The Alerts page once created.
    private weak var alertsPage: AlertsPageController?
    private var diskHealth: DiskHealthController?
    private var healthObserver: UUID?
    private var healthConsumer: DiskHealthConsumer?
    private var healthPresentation: ((DiskHealthSnapshot?, Double) -> Void)?
    private var healthClock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    private var stopHealthAge: (() -> Void)?
    func bindDiskHealth(_ health: DiskHealthController) {
        if let healthObserver { diskHealth?.removeObserver(healthObserver) }
        if let healthConsumer { diskHealth?.demand(healthConsumer, active: false) }
        diskHealth = health
        healthObserver = health.observe { [weak self] _, _ in self?.renderHealth() }
        if let healthConsumer { health.demand(healthConsumer, active: true) }
        renderHealth()
        extensionsPage?.ownersChanged()
    }
    private func renderHealth() { healthPresentation?(diskHealth?.snapshot, healthClock()) }
    private func showHealth(_ consumer: DiskHealthConsumer, render: @escaping (DiskHealthSnapshot?, Double) -> Void) {
        hideHealth()
        healthConsumer = consumer; healthPresentation = render
        // No live reader is constructed by injected or unbound windows.
        if let diskHealth {
            diskHealth.demand(consumer, active: true)
            renderHealth()
        }
        stopHealthAge = AlertsPageController.timer(60) { [weak self] in
            guard self?.diskHealth != nil else { return }; self?.renderHealth()
        }
    }
    private func hideHealth() {
        if let healthConsumer { diskHealth?.demand(healthConsumer, active: false) }
        healthConsumer = nil; healthPresentation = nil
        stopHealthAge?(); stopHealthAge = nil
    }

    private var reports: ReportsRecorder?
    /// The Reports and Settings pages use the app's one Reports history.
    func bindReports(_ reports: ReportsRecorder) {
        self.reports = reports; reportsPage?.ownersChanged(); settingsPage?.ownersChanged()
    }
    private(set) weak var reportsPage: ReportsPageController?
    /// Opens a new message to Haris support in the user's mail app.
    var contactSupport: () -> Void = {}
    /// Report a Problem… in Settings › Help (task 1.12).
    var reportProblem: () -> Void = {}
    /// How to Uninstall… in Settings › Help (Issue #385).
    var openUninstallGuide: () -> Void = {}
    /// Opens a new suggestion for Haris in the user's mail app.
    var suggest: () -> Void = {}
    /// The updater: the sidebar's Check for Updates and the Startup card's checkbox follow it.
    private(set) var updates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    func bindUpdates(_ updates: any AppUpdates) {
        if let updatesObserver { self.updates?.removeObserver(updatesObserver) }
        self.updates = updates
        updatesObserver = updates.observe { [weak self] in self?.updatesChanged() }
        navigation?.onCheckForUpdates = { [weak self] in self?.updates?.checkNow() }
        updatesChanged()
        settingsPage?.ownersChanged()
    }
    private func updatesChanged() {
        guard let updates else { return }
        navigation?.showUpdates(found: updates.updateFound, canCheck: updates.canCheck)
    }
    /// The last whole disk scan's largest items: the Disk page records them, the Overview shows them.
    private(set) var diskBreakdown: DiskBreakdownStore?
    func bindDiskBreakdown(_ store: DiskBreakdownStore) { diskBreakdown = store; settingsPage?.ownersChanged() }
    /// 1.1.1 T1: Full Disk Access's effects, and its sheet while it shows.
    private var accessEnvironment = FullDiskAccessEnvironment.inert
    private var accessPrompt: FullDiskAccessPrompt?
    /// Shows the Full Disk Access sheet over the window; false when there is no window or a sheet already shows on it.
    func presentFullDiskAccess() -> Bool {
        guard let window = navigation?.view.window else { return false }
        let prompt = FullDiskAccessPrompt(environment: accessEnvironment)
        prompt.onClose = { [weak self] _ in
            self?.accessPrompt = nil
            self?.settingsPage?.accessChanged()
        }
        guard prompt.present(over: window) else { return false }
        accessPrompt = prompt
        return true
    }
    /// The app's downloads, shown on the Extensions page.
    private(set) var downloads: DownloadManager?
    func bindDownloads(_ downloads: DownloadManager) { self.downloads = downloads; extensionsPage?.ownersChanged() }
    /// The app's Smart Power, shown on the Extensions page.
    private(set) var smartPower: SmartPowerController?
    func bindSmartPower(_ smartPower: SmartPowerController) { self.smartPower = smartPower; extensionsPage?.ownersChanged() }
    private(set) var healthReport: HealthReportController?
    func bindHealthReport(_ controller: HealthReportController) { healthReport = controller; extensionsPage?.ownersChanged() }
    private(set) var connectionHistory: ConnectionHistoryController?
    func bindConnectionHistory(_ controller: ConnectionHistoryController) { connectionHistory = controller; extensionsPage?.ownersChanged() }
    private(set) var networkSpeed: NetworkSpeedController?
    func bindNetworkSpeed(_ controller: NetworkSpeedController) { networkSpeed = controller; extensionsPage?.ownersChanged() }
    private(set) var diskSpeed: DiskSpeedController?
    func bindDiskSpeed(_ controller: DiskSpeedController) { diskSpeed = controller; extensionsPage?.ownersChanged() }
    private(set) var externalDisks: ExternalDisksController?
    func bindExternalDisks(_ controller: ExternalDisksController) { externalDisks = controller; extensionsPage?.ownersChanged() }
    private(set) var openPorts: OpenPortsController?
    func bindOpenPorts(_ controller: OpenPortsController) { openPorts = controller; extensionsPage?.ownersChanged() }
    private(set) var crashHistory: CrashHistoryController?
    func bindCrashHistory(_ controller: CrashHistoryController) { crashHistory = controller; extensionsPage?.ownersChanged() }
    private(set) var quitApps: QuitAppsController?
    func bindQuitApps(_ controller: QuitAppsController) { quitApps = controller; extensionsPage?.ownersChanged() }
    private(set) var screenTools: ScreenToolsController?
    func bindScreenTools(_ controller: ScreenToolsController) { screenTools = controller; extensionsPage?.ownersChanged() }
    private weak var extensionsPage: ExtensionsView?
    private var trash: SafeTrash?
    /// The Disk, Apps and Settings pages move to the Trash only through the app's one SafeTrash.
    func bindTrash(_ trash: SafeTrash) {
        self.trash = trash; appsPage?.ownersChanged(); settingsPage?.ownersChanged()
    }
    /// The Disk page's environment, answering the switch and logging through the app's SafeTrash.
    static func guardedDisk(_ environment: DiskEnvironment, trash: @escaping () -> SafeTrash?) -> DiskEnvironment {
        var guarded = environment
        guarded.trashAllowed = { trash()?.allowed ?? false }
        guarded.trashGate = { let gate = trash()?.gate; return { gate?.isOpen ?? false } }
        guarded.recordTrash = { trash()?.record(name: $0, path: $1, size: $2, moved: $3, reason: $4) }
        return guarded
    }
    /// The Settings page once created.
    private weak var settingsPage: SettingsPageController?
    /// The Disk page once created; its scan stops when the app ends.
    private(set) weak var diskPage: DiskController?
    private(set) weak var appsPage: AppsController?
    private let lifecycle: WindowLifecycle
    private var navigation: WindowNavigationShell?
    init(effects: WindowLifecycleEffects) { lifecycle = WindowLifecycle(effects: effects) }
    func launch(_ reason: WindowLaunchReason) { lifecycle.launch(reason) }
    func open() { lifecycle.open() }
    func close() { lifecycle.close() }
    /// 1.1.1 T4a: macOS says whether any part of the window can be seen.
    func windowOcclusionChanged(onScreen: Bool) { lifecycle.setOnScreen(onScreen) }
    func refreshTask() { lifecycle.refreshTask() }
    func stopTask() { lifecycle.stopTask() }
    func shutdown() {
        accessPrompt?.close()
        hideHealth()
        if let healthObserver { diskHealth?.removeObserver(healthObserver) }
        healthObserver = nil
        diskPage?.shutdown()
        appsPage?.shutdown()
        navigation?.shutdown(); lifecycle.shutdown(); temperatureCommands = nil; login = nil; alerts = nil
        reports = nil; trash = nil
        if let updatesObserver { updates?.removeObserver(updatesObserver) }
        updatesObserver = nil; updates = nil
    }

    /// `identify` is the app's one identity source (B7), shared with the popovers and the CPU text menu.
    static func live(runtime: MenuMonitoringRuntime, clock: @escaping () -> Double,
                     identify: @escaping (ProcessRecord) -> ProcessIdentity) -> MainWindowController {
        let host = LiveWindow()
        let controller = compose(host: .init(
            configureAccessory: { NSApp.setActivationPolicy(.accessory) },
            createWindow: { host.create(); host.window?.contentView = $0 },
            showAndActivate: { host.window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) },
            hideWindow: { host.window?.orderOut(nil) }),
            runtime: runtime, clock: clock, deliverOnMain: { callback in
                if Thread.isMainThread { callback() } else { DispatchQueue.main.async(execute: callback) }
            }, awakeEnvironment: { AwakeEnvironment.live() }, deviceSpecs: {
                var specs = DeviceSpecsReader.live()
                specs.display = NSScreen.screens.first.map { screen in
                    let size = screen.convertRectToBacking(screen.frame).size
                    return "\(screen.localizedName), \(Int(size.width)) × \(Int(size.height))"
                }
                return specs
            }, fullDiskAccess: .live(), identify: identify)
        host.controller = controller
        return controller
    }

    static let frameAutosaveName = "Haris Main Window"

    /// The largest content the window grows to (owner decision, Issue #276).
    static let maximumContentSize = NSSize(width: 1280, height: 860)

    /// The window, centered at 1040×640, then moved to where it was last left, if anywhere,
    /// and never larger than `maximumContentSize`.
    static func makeWindow(remember: (NSWindow, String) -> Void = { _ = $0.setFrameAutosaveName($1) }) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Haris"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = NSSize(width: 940, height: 620)
        window.contentMaxSize = maximumContentSize
        // The green button zooms to the limit; full screen and Split View would ignore it.
        window.collectionBehavior.formUnion([.fullScreenNone, .fullScreenDisallowsTiling])
        window.isReleasedWhenClosed = false
        window.center()
        remember(window, frameAutosaveName)
        // A frame saved before the limit existed is reduced, keeping its top-left corner.
        let content = window.contentRect(forFrameRect: window.frame)
        let fitted = NSSize(width: min(content.width, maximumContentSize.width), height: min(content.height, maximumContentSize.height))
        if fitted != content.size {
            let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: fitted))
            window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - frame.height, width: frame.width, height: frame.height),
                            display: false)
        }
        return window
    }

    private final class LiveWindow: NSObject, NSWindowDelegate {
        weak var controller: MainWindowController?
        var window: NSWindow?
        func create() {
            guard window == nil else { return }
            let window = MainWindowController.makeWindow()
            window.delegate = self
            self.window = window
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            controller?.close()
            return false
        }
        func windowDidChangeOcclusionState(_ notification: Notification) {
            guard let window else { return }
            controller?.windowOcclusionChanged(onScreen: window.occlusionState.contains(.visible))
        }
    }
}
/// One page attachment; queued deliveries carry its visibility generation.
final class WindowMonitoringBinding {
    private let runtime: MenuMonitoringRuntime
    private let category: ModuleCategory
    private let wantsDetail: Bool
    private let deliverOnMain: (@escaping () -> Void) -> Void
    private let render: ([MonitoringDelivery]) -> Void
    private var token: UInt64?
    private var visibilityGeneration: UInt64 = 0

    init(runtime: MenuMonitoringRuntime, category: ModuleCategory, wantsDetail: Bool,
         deliverOnMain: @escaping (@escaping () -> Void) -> Void = { callback in
             if Thread.isMainThread { callback() } else { DispatchQueue.main.async(execute: callback) }
         },
         render: @escaping ([MonitoringDelivery]) -> Void) {
        self.runtime = runtime
        self.category = category
        self.wantsDetail = wantsDetail
        self.deliverOnMain = deliverOnMain
        self.render = render
    }

    func attach() {
        guard token == nil else { return }
        visibilityGeneration &+= 1
        let generation = visibilityGeneration
        token = runtime.subscribe(category: category) { [weak self] frames in
            self?.deliverOnMain { [weak self] in
                guard let self, self.token != nil, self.visibilityGeneration == generation else { return }
                self.render(frames)
            }
        }
        if let token, wantsDetail { runtime.setMenuOpen(token, open: true) }
    }

    func detach() {
        guard let token else { return }
        self.token = nil
        visibilityGeneration &+= 1
        runtime.unsubscribe(token)
    }
}

// Executable-local navigation; page deliveries are bound to their presentation.
enum WindowPage: Int, CaseIterable {
    case overview, topbar, battery, reports, disk, apps, extensions, alerts, settings
    var title: String { ["Overview", "Menu Bar", "Battery", "Reports", "Disk", "Apps", "Extensions", "Alerts", "Settings"][rawValue] }
}
struct WindowPageContent {
    let view: NSView
    let attach: (@escaping (@escaping (NSView) -> Void) -> Void) -> (() -> Void)
}
struct WindowHostEffects {
    var configureAccessory: () -> Void
    var createWindow: (NSView) -> Void
    var showAndActivate: () -> Void
    var hideWindow: () -> Void
}
final class WindowNavigationShell: NSObject {
    let view = NSView()
    private(set) var selectedPage = WindowPage.overview
    var onStop: () -> Void = {}
    private let contentHost = NSView()
    private let status = NSTextField(labelWithString: "No active task")
    private let stop = NSButton(title: "Stop", target: nil, action: nil)
    private var taskStrip: NSView?
    private var navigationButtons: [NSButton] = []
    private var cache: [WindowPage: WindowPageContent] = [:]
    private let makeContent: (WindowPage) -> WindowPageContent
    private let deliverOnMain: (@escaping () -> Void) -> Void
    private var eligible = false
    private var rendering = false
    private var shutDown = false
    private var cancel: (() -> Void)?
    private var presentationGeneration: UInt64 = 0
    private var attachmentGeneration: UInt64 = 0
    private var activeAttachment: UInt64?
    private var transitioning = false
    private var pendingSelection: WindowPage?
    /// The page content shown now.
    private var mounted: WindowPageContent?
    private weak var sidebar: NSView?
    /// Built only once an updater is bound: Check for Updates, right above Settings.
    private var updateButton: SidebarNavButton?
    /// The task strip and the update button stacked above Settings.
    private var footer: [NSLayoutConstraint] = []
    var onCheckForUpdates: () -> Void = {}

    var canShow: Bool { eligible && rendering && !shutDown }

    init(makeContent: @escaping (WindowPage) -> WindowPageContent,
         deliverOnMain: @escaping (@escaping () -> Void) -> Void) {
        self.makeContent = makeContent
        self.deliverOnMain = deliverOnMain
        super.init()
        let sidebar = SidebarBackgroundView()
        let pane = SidebarPaneView()
        for part in [sidebar, pane, contentHost] { part.translatesAutoresizingMaskIntoConstraints = false }
        view.addSubview(sidebar)
        view.addSubview(pane)
        pane.addSubview(contentHost)
        let brand = SidebarBrandView()
        brand.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(brand)
        var constraints = [
            sidebar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: view.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 184),
            pane.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            pane.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pane.topAnchor.constraint(equalTo: view.topAnchor),
            pane.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            contentHost.topAnchor.constraint(equalTo: pane.topAnchor),
            contentHost.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            brand.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 44),
            brand.heightAnchor.constraint(equalToConstant: 32)
        ]
        var previous: NSView = brand
        // Reference rows: x8, 168x38, first top y85 (9 below the brand), 42pt pitch (4 gap), Settings 18 above the bottom.
        var previousGap: CGFloat = 9
        sidebar.setAccessibilityIdentifier("sidebar.root")
        for page in WindowPage.allCases {
            let button = SidebarNavButton(title: page.title, target: self, action: #selector(selectButton(_:)))
            button.tag = page.rawValue
            button.setButtonType(.toggle)
            button.font = .systemFont(ofSize: NSFont.systemFontSize)
            button.setAccessibilityLabel(page.title)
            button.setAccessibilityIdentifier("sidebar.item.\(page.rawValue)")
            button.keyEquivalent = String(page.rawValue + 1)
            button.keyEquivalentModifierMask = .command
            button.configure(page)
            button.translatesAutoresizingMaskIntoConstraints = false
            navigationButtons.append(button)
            sidebar.addSubview(button)
            constraints += [
                button.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
                button.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
                button.heightAnchor.constraint(equalToConstant: 38)
            ]
            if page == .settings {
                constraints.append(button.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -18))
            } else {
                constraints.append(button.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: previousGap))
                previous = button
                previousGap = 4
            }
        }
        stop.target = self
        stop.action = #selector(stopButton(_:))
        stop.setAccessibilityLabel("Stop")
        stop.font = .systemFont(ofSize: NSFont.systemFontSize)
        stop.isEnabled = false
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.maximumNumberOfLines = 2
        status.setAccessibilityLabel("Task status")
        let task = NSStackView(views: [status, stop])
        task.orientation = .vertical
        task.alignment = .leading
        task.spacing = 8
        task.translatesAutoresizingMaskIntoConstraints = false
        taskStrip = task
        task.setAccessibilityIdentifier("sidebar.taskstrip")
        status.setAccessibilityIdentifier("sidebar.taskstrip.status")
        sidebar.addSubview(task)
        self.sidebar = sidebar
        constraints += [
            task.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            task.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -16)
        ]
        NSLayoutConstraint.activate(constraints)
        for index in navigationButtons.indices.dropLast() {
            navigationButtons[index].nextKeyView = navigationButtons[index + 1]
        }
        stop.nextKeyView = navigationButtons.first
        layoutFooter()
        let initial = makeContent(.overview)
        cache[.overview] = initial
        mounted = initial
        mount(initial.view)
        updateSelection()
        renderTask(.init(taskID: nil, statusText: "No active task", canStop: false))
    }
    /// Shown only for a real task or a meaningful status; the idle "No active task" strip stays hidden.
    static func isTaskStripVisible(_ snapshot: WindowTaskSnapshot) -> Bool {
        if snapshot.taskID != nil { return true }
        let text = snapshot.statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != "No active task"
    }
    /// Single owner of the task strip's text, stop enablement and visibility.
    private func renderTask(_ snapshot: WindowTaskSnapshot) {
        status.stringValue = snapshot.statusText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No active task" : snapshot.statusText
        stop.isEnabled = snapshot.canStop && snapshot.taskID != nil
        taskStrip?.isHidden = !Self.isTaskStripVisible(snapshot)
    }
    static func defaultContent(_ page: WindowPage) -> WindowPageContent {
        if page == .overview { return .init(view: OverviewView(format: OverviewFormat(timeZone: .current)), attach: { _ in {} }) }
        let heading = NSTextField(labelWithString: page.title)
        heading.font = .systemFont(ofSize: NSFont.systemFontSize + 5, weight: .semibold)
        heading.textColor = .labelColor
        heading.setAccessibilityLabel(page.title)
        let message = NSTextField(labelWithString: "\(page.title) is not available yet.")
        message.font = .systemFont(ofSize: NSFont.systemFontSize)
        message.textColor = .secondaryLabelColor
        let content = NSStackView(views: [heading, message])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: 52, left: 24, bottom: 24, right: 24)
        return .init(view: content, attach: { _ in {} })
    }
    private func mount(_ content: NSView) {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
        // A page with its own controls joins the sidebar's Tab loop: in after Stop, back to the first item.
        if let page = content as? TabLoopPage, let first = page.firstControl {
            stop.nextKeyView = first
            page.exitKeyView = navigationButtons.first
        } else {
            stop.nextKeyView = navigationButtons.first
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            content.topAnchor.constraint(equalTo: contentHost.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor)
        ])
    }
    private func updateSelection() {
        for button in navigationButtons {
            button.state = button.tag == selectedPage.rawValue ? .on : .off
            button.needsDisplay = true
        }
    }
    /// Revoke first: external detach may synchronously deliver or select again.
    private func detach() {
        activeAttachment = nil
        let old = cancel
        cancel = nil
        old?()
    }
    private func isCurrent(_ generation: UInt64, page: WindowPage) -> Bool {
        canShow && selectedPage == page && activeAttachment == generation &&
            (pendingSelection == nil || pendingSelection == page)
    }
    private func attach() {
        guard canShow, activeAttachment == nil,
              pendingSelection == nil || pendingSelection == selectedPage,
              let content = mounted else { return }
        let page = selectedPage
        attachmentGeneration &+= 1
        let generation = attachmentGeneration
        // Publish before entering the hook so a synchronous first render is valid.
        activeAttachment = generation
        let returnedCancel = content.attach { [weak self] mutation in
            self?.deliverOnMain { [weak self] in
                guard let self, self.isCurrent(generation, page: page) else { return }
                mutation(content.view)
            }
        }
        if isCurrent(generation, page: page) {
            cancel = returnedCancel
        } else {
            if activeAttachment == generation { activeAttachment = nil }
            returnedCancel()
        }
    }
    /// External hooks can request selection, but cannot recursively replace a mount.
    private func transition(_ work: () -> Void) {
        if transitioning { work(); return }
        transitioning = true
        work()
        while !shutDown {
            if let page = pendingSelection {
                pendingSelection = nil
                if page != selectedPage {
                    detach()
                    // A detach hook's newer request wins before factory work starts.
                    if pendingSelection != nil { continue }
                    let content = self.content(for: page)
                    guard !shutDown else { break }
                    if pendingSelection != nil { continue }
                    selectedPage = page
                    mounted = content
                    mount(content.view)
                    updateSelection()
                }
            }
            let before = attachmentGeneration
            attach()
            if pendingSelection == nil {
                // Reentrant close/reopen invalidates the in-flight hook. Drain only
                // when that attempt made progress and the new presentation needs it.
                if canShow && activeAttachment == nil && attachmentGeneration != before { continue }
                break
            }
        }
        transitioning = false
    }
    @objc private func selectButton(_ sender: Any?) {
        guard let button = sender as? NSButton, let page = WindowPage(rawValue: button.tag) else { return }
        select(page)
    }
    @objc private func stopButton(_ sender: Any?) { if stop.isEnabled { onStop() } }
    @objc private func updatesButton(_ sender: Any?) {
        // A click turns a button's state on; this one is not a page, so it never stays selected.
        updateButton?.state = .off
        guard !shutDown else { return }
        onCheckForUpdates()
    }

    /// Each page is built once, when first shown.
    private func content(for page: WindowPage) -> WindowPageContent {
        if let existing = cache[page] { return existing }
        let made = makeContent(page)
        cache[page] = made
        return made
    }
    /// Settings stays at the bottom; above it the update button, then the task strip.
    /// Tab follows the same order down from Settings, then on to Stop.
    private func layoutFooter() {
        NSLayoutConstraint.deactivate(footer)
        guard let taskStrip else { return }
        let settings = navigationButtons[WindowPage.settings.rawValue]
        let base: NSView = updateButton ?? settings
        footer = [taskStrip.bottomAnchor.constraint(equalTo: base.topAnchor, constant: -16)]
        NSLayoutConstraint.activate(footer)
        let chain: [NSView] = [settings] + [updateButton].compactMap { $0 } + [stop]
        for (view, after) in zip(chain, chain.dropFirst()) { view.nextKeyView = after }
    }
    /// The sidebar's Check for Updates, or Update Available when a daily check found one.
    func showUpdates(found: Bool, canCheck: Bool) {
        guard !shutDown else { return }
        let button = updateButton ?? makeUpdateButton()
        let title = found ? "Update Available" : "Check for Updates"
        button.title = title
        button.setAccessibilityLabel(title)
        button.dot = found
        button.isEnabled = canCheck
    }
    private func makeUpdateButton() -> SidebarNavButton {
        let button = SidebarNavButton(title: "Check for Updates", target: self, action: #selector(updatesButton(_:)))
        button.configure(symbol: "arrow.down.circle")
        button.font = .systemFont(ofSize: NSFont.systemFontSize)
        button.setAccessibilityIdentifier("sidebar.updates")
        button.translatesAutoresizingMaskIntoConstraints = false
        updateButton = button
        guard let sidebar else { return button }
        sidebar.addSubview(button)
        let settings = navigationButtons[WindowPage.settings.rawValue]
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            button.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            button.heightAnchor.constraint(equalToConstant: 38),
            button.bottomAnchor.constraint(equalTo: settings.topAnchor, constant: -4)
        ])
        layoutFooter()
        return button
    }
    func select(_ page: WindowPage) {
        guard !shutDown else { return }
        if !transitioning && page == selectedPage {
            updateSelection()
            return
        }
        pendingSelection = page
        transition({})
    }
    func beginPresentation() -> (() -> Void) {
        guard !shutDown else { return {} }
        presentationGeneration &+= 1
        let generation = presentationGeneration
        transition {
            eligible = true
            rendering = false
            detach()
        }
        return { [weak self] in
            guard let self, self.presentationGeneration == generation, self.eligible else { return }
            self.transition {
                self.eligible = false
                self.detach()
            }
        }
    }
    func setRendering(_ enabled: Bool) {
        guard !shutDown else { return }
        transition {
            rendering = enabled
            if !enabled { detach() }
        }
    }
    func presentTask(_ snapshot: WindowTaskSnapshot) {
        guard !shutDown else { return }
        renderTask(snapshot)
    }
    func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        eligible = false
        rendering = false
        presentationGeneration &+= 1
        pendingSelection = nil
        transition { detach() }
        navigationButtons.forEach { $0.isEnabled = false }
        stop.isEnabled = false
        updateButton?.isEnabled = false
    }
}
// MARK: - Sidebar drawing (top-left flipped)

private final class SidebarBackgroundView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let dark = OverviewPalette.isDark(self)
        OverviewPalette.sidebar(dark).setFill()
        bounds.fill()
        OverviewPalette.border(dark).setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }
}

private final class SidebarPaneView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }
}

final class SidebarBrandView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        // Brand mark (owner's choice A): the app icon's shield and pulse, bare green, no tile.
        OverviewPalette.green.setStroke()
        let shield = NSBezierPath()
        shield.move(to: NSPoint(x: 16, y: 3))
        shield.line(to: NSPoint(x: 27, y: 7))
        shield.line(to: NSPoint(x: 27, y: 16))
        shield.curve(to: NSPoint(x: 16, y: 29), controlPoint1: NSPoint(x: 27, y: 23), controlPoint2: NSPoint(x: 22, y: 27))
        shield.curve(to: NSPoint(x: 5, y: 16), controlPoint1: NSPoint(x: 10, y: 27), controlPoint2: NSPoint(x: 5, y: 23))
        shield.line(to: NSPoint(x: 5, y: 7))
        shield.close()
        shield.lineWidth = 2.2
        shield.lineJoinStyle = .round
        shield.stroke()
        let pulse = NSBezierPath()
        pulse.move(to: NSPoint(x: 8.5, y: 17))
        for point in [NSPoint(x: 11.5, y: 17), NSPoint(x: 13.5, y: 12), NSPoint(x: 17, y: 22), NSPoint(x: 19, y: 15.5),
                      NSPoint(x: 20.5, y: 17), NSPoint(x: 23.5, y: 17)] { pulse.line(to: point) }
        pulse.lineWidth = 1.8
        pulse.lineJoinStyle = .round
        pulse.lineCapStyle = .round
        pulse.stroke()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .bold), .foregroundColor: NSColor.labelColor]
        let text = NSAttributedString(string: "Haris", attributes: attributes)
        text.draw(at: NSPoint(x: 38, y: 16 - text.size().height / 2))
    }
}

final class SidebarNavButton: NSButton {
    /// The selected row: a tint of the accent color people chose in System Settings.
    /// Resolved in the appearance it is drawn in, not the one current when it was made.
    static func selectionFill(accent: NSColor = .controlAccentColor, dark: Bool) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = accent
            appearance.performAsCurrentDrawingAppearance { resolved = accent.usingColorSpace(.sRGB) ?? accent }
            return resolved.withAlphaComponent(dark ? 0.3 : 0.18)
        }
    }
    static func iconColor(selected: Bool, dot: Bool, tint: NSColor) -> NSColor { selected || dot ? .controlAccentColor : tint }
    /// A selected title keeps the label color, readable on every accent tint.
    static func titleColor(selected: Bool, dot: Bool, enabled: Bool) -> NSColor {
        selected ? .labelColor : dot ? .controlAccentColor : (enabled ? .labelColor : .disabledControlTextColor)
    }
    /// Check for Updates after a daily check found one: a blue dot follows the title.
    var dot = false { didSet { needsDisplay = true } }
    private(set) var symbol = "circle"
    private(set) var tint = NSColor.secondaryLabelColor
    override var isFlipped: Bool { true }

    func configure(_ page: WindowPage) {
        // Outline reference glyphs, subdued monochrome.
        let icons: [(String, NSColor)] = [
            ("house", .secondaryLabelColor), ("menubar.rectangle", .secondaryLabelColor),
            ("battery.100", .secondaryLabelColor), ("chart.xyaxis.line", .secondaryLabelColor), ("cylinder.split.1x2", .secondaryLabelColor),
            ("square.grid.2x2", .secondaryLabelColor), ("puzzlepiece.extension", .secondaryLabelColor), ("bell", .secondaryLabelColor), ("gearshape", .secondaryLabelColor)]
        configure(symbol: icons[page.rawValue].0, tint: icons[page.rawValue].1)
    }
    func configure(symbol: String, tint: NSColor = .secondaryLabelColor) {
        (self.symbol, self.tint) = (symbol, tint)
        isBordered = false
        focusRingType = .exterior
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
    }
    override var focusRingMaskBounds: NSRect { bounds }

    override func draw(_ dirtyRect: NSRect) {
        let dark = OverviewPalette.isDark(self)
        let selected = state == .on
        if selected {
            Self.selectionFill(dark: dark).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        }
        let accent = NSColor.controlAccentColor
        let iconColor = Self.iconColor(selected: selected, dot: dot, tint: tint)
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)
                .applying(.init(paletteColors: [iconColor]))) {
            let size = image.size
            image.draw(in: NSRect(x: 14 + (20 - size.width) / 2, y: (bounds.height - size.height) / 2,
                                  width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        titleText(Self.titleColor(selected: selected, dot: dot, enabled: isEnabled))
            .draw(at: titleFrame.origin)
        if let dotFrame {
            accent.setFill()
            NSBezierPath(ovalIn: dotFrame).fill()
        }
    }
    private func titleText(_ color: NSColor = .labelColor) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: state == .on ? .semibold : .regular), .foregroundColor: color])
    }
    /// Where the title is drawn.
    var titleFrame: NSRect {
        let size = titleText().size()
        return NSRect(x: 44, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }
    /// Where the blue dot is drawn, if any: right after the title.
    var dotFrame: NSRect? {
        dot ? NSRect(x: titleFrame.maxX + 6, y: (bounds.height - 8) / 2, width: 8, height: 8) : nil
    }
}

extension MainWindowController {
    func select(_ page: WindowPage) { navigation?.select(page) }
    /// Opens the window on the Settings page.
    func openSettings() { open(); select(.settings) }
    /// Calls `done` once no file action on the Disk page is running.
    func whenFileActionsEnd(_ done: @escaping () -> Void) {
        // Both are called off at once; Quit goes on when both have ended.
        var waiting = 2
        let ended = { waiting -= 1; if waiting == 0 { done() } }
        if let trash { trash.whenMovesEnd(ended) } else { ended() }
        if let diskPage { diskPage.whenMovesEnd(ended) } else { ended() }
    }
    /// Composes the Overview, Topbar, Battery, Reports, Disk, Apps, Extensions, Alerts and Settings pages with the same runtime, clock and owners as menu consumers.
    static func compose(host: WindowHostEffects, runtime: MenuMonitoringRuntime,
                        clock: @escaping () -> Double,
                        deliverOnMain: @escaping (@escaping () -> Void) -> Void,
                        diskEnvironment: @escaping () -> DiskEnvironment = DiskEnvironment.live,
                        appsEnvironment: @escaping () -> AppsEnvironment = AppsEnvironment.live,
                        intelAppsEnvironment: @escaping () -> IntelAppsEnvironment = IntelAppsEnvironment.live,
                        awakeEnvironment: @escaping () -> AwakeEnvironment? = { nil },
                        deviceSpecs: @escaping () -> DeviceSpecs = { DeviceSpecs() },
                        contactSupport: @escaping () -> Void = SupportMail.open,
                        reportProblem: @escaping () -> Void = {},
                        openUninstallGuide: @escaping () -> Void = UninstallGuide.open,
                        suggest: @escaping () -> Void = SupportMail.suggest,
                        confirm: @escaping (String, String) -> Bool = { DestructiveAlert.ask($0, action: $1) },
                        openActivityMonitor: @escaping () -> Bool = OverviewController.openSystemActivityMonitor,
                        reportsExportEnvironment: ReportsExportEnvironment = .live,
                        fullDiskAccess: FullDiskAccessEnvironment = .inert,
                        identify: ((ProcessRecord) -> ProcessIdentity)? = nil) -> MainWindowController {
        weak var owner: MainWindowController?
        let controller = compose(host: host, makeContent: { page in
            if page == .topbar {
                let topbar = TopbarPageController(commands: { owner?.temperatureCommands })
                owner?.topbarPage = topbar
                return WindowPageContent(view: topbar.view, attach: { _ in
                    topbar.attach()
                    return { topbar.detach() }
                })
            }
            if page == .battery {
                let battery = BatteryPageController(runtime: runtime, commands: { owner?.temperatureCommands })
                owner?.batteryPage = battery
                return WindowPageContent(view: battery.view, attach: { _ in
                    battery.attach()
                    return { battery.detach() }
                })
            }
            if page == .reports {
                let reports = ReportsPageController(recorder: { owner?.reports }, commands: { owner?.temperatureCommands },
                    exportEnvironment: reportsExportEnvironment)
                owner?.reportsPage = reports
                return WindowPageContent(view: reports.view, attach: { _ in
                    reports.attach()
                    return { reports.detach() }
                })
            }
            if page == .alerts {
                let alerts = AlertsPageController(alerts: { owner?.alerts },
                    unit: { owner?.temperatureCommands?.snapshot.schema.temperature ?? "celsius" })
                owner?.alertsPage = alerts
                return WindowPageContent(view: alerts.view, attach: { _ in
                    alerts.attach()
                    return { alerts.detach() }
                })
            }
            if page == .extensions {
                let extensions = ExtensionsView(suggest: { owner?.suggest() }, downloads: { owner?.downloads },
                                                smartPower: { owner?.smartPower }, diskHealth: { owner?.diskHealth },
                                                healthClock: clock,
                                                intelApps: intelAppsEnvironment, screenTools: { owner?.screenTools }, quitApps: { owner?.quitApps }, crashHistory: { owner?.crashHistory }, openPorts: { owner?.openPorts }, awake: awakeEnvironment, healthReport: { owner?.healthReport }, connectionHistory: { owner?.connectionHistory }, networkSpeed: { owner?.networkSpeed }, diskSpeed: { owner?.diskSpeed }, externalDisks: { owner?.externalDisks })
                owner?.extensionsPage = extensions
                return WindowPageContent(view: extensions, attach: { _ in
                    extensions.attach()
                    return { extensions.detach() }
                })
            }
            if page == .settings {
                let settings = SettingsPageController(commands: { owner?.temperatureCommands }, login: { owner?.login },
                    reports: { owner?.reports }, trash: { owner?.trash },
                    updates: { owner?.updates },
                    contactSupport: { owner?.contactSupport() }, reportProblem: { owner?.reportProblem() },
                    openUninstallGuide: { owner?.openUninstallGuide() },
                    diskBreakdown: { owner?.diskBreakdown },
                    install: { owner?.install?.location }, revealInstall: { owner?.install?.reveal() },
                    fullDiskAccess: { owner?.accessEnvironment.granted() ?? false },
                    openAccessSettings: { owner?.accessEnvironment.openSettings() }, confirm: confirm)
                owner?.settingsPage = settings
                return WindowPageContent(view: settings.view, attach: { _ in
                    settings.attach()
                    return { settings.detach() }
                })
            }
            if page == .disk {
                let disk = DiskController(environment: guardedDisk(diskEnvironment(), trash: { owner?.trash }),
                                          commands: { owner?.temperatureCommands }, breakdown: { owner?.diskBreakdown })
                owner?.diskPage = disk
                return WindowPageContent(view: disk.view, attach: { _ in
                    disk.attach()
                    return { disk.detach() }
                })
            }
            if page == .apps {
                let apps = AppsController(environment: appsEnvironment(), commands: { owner?.temperatureCommands },
                                          trash: { owner?.trash })
                owner?.appsPage = apps
                return WindowPageContent(view: apps.view, attach: { _ in
                    apps.attach()
                    return { apps.detach() }
                })
            }
            guard page == .overview else { return WindowNavigationShell.defaultContent(page) }
            let overview = OverviewController(runtime: runtime, clock: clock, deliverOnMain: deliverOnMain,
                navigate: { owner?.select($0) }, temperatureCommands: { owner?.temperatureCommands }, specs: deviceSpecs,
                diskBreakdown: { owner?.diskBreakdown?.current }, openActivityMonitor: openActivityMonitor, identify: identify)
            return WindowPageContent(view: overview.view, attach: { deliver in
                overview.attach(deliver: deliver)
                owner?.showHealth(.overview) { [weak overview] in overview?.view.setDiskHealth($0, now: $1) }
                return { owner?.hideHealth(); overview.detach() }
            })
        }, externalTaskSnapshot: { .init(taskID: nil, statusText: "", canStop: false) },
        requestStop: { _ in }, deliverOnMain: deliverOnMain)
        owner = controller
        controller.healthClock = clock
        controller.contactSupport = contactSupport
        controller.reportProblem = reportProblem
        controller.openUninstallGuide = openUninstallGuide
        controller.suggest = suggest
        controller.accessEnvironment = fullDiskAccess
        return controller
    }
    static func compose(host: WindowHostEffects,
                        makeContent: @escaping (WindowPage) -> WindowPageContent,
                        externalTaskSnapshot: @escaping () -> WindowTaskSnapshot,
                        requestStop: @escaping (String) -> Void,
                        deliverOnMain: @escaping (@escaping () -> Void) -> Void) -> MainWindowController {
        let shell = WindowNavigationShell(makeContent: makeContent, deliverOnMain: deliverOnMain)
        weak var owner: MainWindowController?
        let controller = MainWindowController(effects: .init(
            configureAccessory: host.configureAccessory, createWindow: { host.createWindow(shell.view) },
            showAndActivate: { if shell.canShow { host.showAndActivate() } }, hideWindow: host.hideWindow,
            // Rendering starts only when the window opens and stops only when it closes.
            setRendering: { shown in
                shell.setRendering(shown)
                if shown { owner?.diskPage?.windowOpened() } else { owner?.diskPage?.windowClosed(); owner?.accessPrompt?.close() }
            },
            beginPageBindings: shell.beginPresentation,
            taskSnapshot: externalTaskSnapshot, presentTask: shell.presentTask, requestStop: requestStop,
            // Only the readings pause; the Disk page follows open and close.
            pauseRendering: { paused in shell.setRendering(!paused) }))
        controller.navigation = shell
        owner = controller
        shell.onStop = { [weak controller] in controller?.stopTask() }
        return controller
    }
}

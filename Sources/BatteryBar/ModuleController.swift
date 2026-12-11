import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// Owns one menu presentation and its logical demand in the shared runtime.
/// All controller and UI state is confined to the main thread.
enum ReturnRefreshState: Equatable { case idle, refreshing, complete, deferred, failed }

final class ModuleController: NSObject, NSMenuDelegate {
    private var temperatureCommands: (any TopbarCommands)?
    private var temperatureObserver: UInt64?
    private var temperatureBinding: UInt64 = 0
    private var temperatureRevision: UInt64?
    private var temperatureUnit = TemperatureUnit.celsius
    private var networkUnit = NetworkUnit.bytes
    private var byteUnits = ByteUnits()
    private var acceptedFrames: [MonitoringDelivery]?
    /// Follow the shared units, so the item formats its readings with them.
    func bindTopbarCommands(_ commands: any TopbarCommands) {
        guard !stopped else { return }
        if let temperatureObserver { temperatureCommands?.removeObserver(temperatureObserver) }
        temperatureBinding &+= 1
        let binding = temperatureBinding
        temperatureObserver = nil; temperatureRevision = nil
        temperatureCommands = commands
        let returned = commands.observe { [weak self] token, snapshot in
            guard let self, !self.stopped, self.temperatureBinding == binding,
                  self.temperatureObserver == nil || self.temperatureObserver == token,
                  self.temperatureRevision.map({ snapshot.revision > $0 }) ?? true else { return }
            self.temperatureObserver = token
            self.temperatureRevision = snapshot.revision
            let temperatureChanged = self.temperatureUnit != snapshot.temperatureUnit
            let networkChanged = self.networkUnit != snapshot.networkUnit
            let memoryChanged = self.byteUnits.memory != snapshot.byteUnits.memory
            let storageChanged = self.byteUnits.storage != snapshot.byteUnits.storage
            self.temperatureUnit = snapshot.temperatureUnit
            self.networkUnit = snapshot.networkUnit
            self.byteUnits = snapshot.byteUnits
            let affected = temperatureChanged && self.module is SensorsModule || networkChanged && self.module is NetworkModule
                || memoryChanged && (self.module is RAMModule || self.module is GPUModule) || storageChanged && self.module is DiskModule
            if self.isShown, affected, let frames = self.acceptedFrames,
               let rendered = self.module.renderAccepted(frames, temperatureUnit: self.temperatureUnit, networkUnit: self.networkUnit,
                                                         byteUnits: self.byteUnits) {
                self.apply(rendered)
            }
        }
        if temperatureBinding == binding, !stopped { temperatureObserver = returned }
        else if let returned { commands.removeObserver(returned) }
    }
    let module: Module
    private var runtime: MenuMonitoringRuntime?
    private var ui: ModuleControllerUI?
    private let openMainWindow: () -> Void
    private let openSettings: () -> Void
    /// The app's updater, once there is one: Check for Updates… follows it.
    private let updates: () -> (any AppUpdates)?
    private let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
    /// Contact Support…: a new message to the support address in the user's mail app.
    private let contactSupport: () -> Void
    /// About Haris: the standard About panel.
    private let showAbout: () -> Void
    private let aboutItem = NSMenuItem(title: "About Haris", action: nil, keyEquivalent: "")
    private let supportItem = NSMenuItem(title: "Contact Support…", action: nil, keyEquivalent: "")
    /// Report a Problem…: a preview of the details before a new message (task 1.12).
    private let reportProblem: () -> Void
    private let reportItem = NSMenuItem(title: "Report a Problem…", action: nil, keyEquivalent: "")
    /// The item's menu, reachable in headless tests.
    var statusMenu: NSMenu { menu }
    private let statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var subscription: UInt64?
    private var stopped = false
    private var rowItems: [NSMenuItem] = []
    private var snapshot: ModuleSnapshot?
    private var isMenuOpen = false
    private let widgetView: BarWidgetView?
    private(set) var isShown = true
    /// 1.2: a drawn panel for a left click; the menu stays for a right-click.
    private let popover: ModulePopover?
    private(set) var isPopoverShown = false
    private var popoverHost = StatusPopoverHost()
    private var presenter: StatusPopoverPresenter?

    /// A click on the item: the popover on a left click, the menu on a right-click.
    func statusClicked(rightClick: Bool) {
        guard !stopped, isShown, popover != nil else { return }
        if rightClick {
            closePopover()
            popoverHost.showMenu(menu)
        } else if isPopoverShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    /// The popover closed by itself (a click elsewhere) or was closed.
    func popoverDidClose() {
        guard isPopoverShown else { return }
        isPopoverShown = false
        popover?.detach()
    }

    private func openPopover() {
        guard let popover else { return }
        popover.dismiss = { [weak self] in self?.closePopover() }
        isPopoverShown = true
        popover.attach()
        popoverHost.show(popover.contentView)
    }

    private func closePopover() {
        guard isPopoverShown else { return }
        popoverHost.close()
        popoverDidClose()
    }

    @objc private func statusButtonClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        statusClicked(rightClick: event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true)
    }

    private static let rowFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    private static let headerFont = NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize)
    private static let rowStyle: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.tabStops = [NSTextTab(textAlignment: .right, location: 250)]
        return p
    }()

    /// Headless injection seam: no status-bar allocation or native acquisition.
    init(module: Module, runtime: MenuMonitoringRuntime, ui: ModuleControllerUI,
         openMainWindow: @escaping () -> Void = {}, openSettings: @escaping () -> Void = {},
         updates: @escaping () -> (any AppUpdates)? = { nil }, contactSupport: @escaping () -> Void = {},
         reportProblem: @escaping () -> Void = {}, showAbout: @escaping () -> Void = {},
         popover: ModulePopover? = nil) {
        self.module = module
        self.runtime = runtime
        self.popover = popover
        self.openMainWindow = openMainWindow
        self.openSettings = openSettings
        self.updates = updates
        self.contactSupport = contactSupport
        self.reportProblem = reportProblem
        self.showAbout = showAbout
        self.ui = ui
        popoverHost = ui.popover
        statusItem = nil
        widgetView = nil
        super.init()
        buildMenu()
        ui.configure(module.title, "Haris.\(module.title)", WidgetStyle.width(for: module.widget))
    }

    init(module: Module, runtime: MenuMonitoringRuntime, openMainWindow: @escaping () -> Void = {},
         openSettings: @escaping () -> Void = {}, updates: @escaping () -> (any AppUpdates)? = { nil },
         contactSupport: @escaping () -> Void = {}, reportProblem: @escaping () -> Void = {},
         showAbout: @escaping () -> Void = {}, popover: ModulePopover? = nil) {
        self.module = module
        self.runtime = runtime
        self.popover = popover
        self.openMainWindow = openMainWindow
        self.openSettings = openSettings
        self.updates = updates
        self.contactSupport = contactSupport
        self.reportProblem = reportProblem
        self.showAbout = showAbout
        // Fixed width from the widget template, so the menu bar never jitters.
        statusItem = NSStatusBar.system.statusItem(
            withLength: WidgetStyle.width(for: module.widget))
        widgetView = BarWidgetView(widget: module.widget)
        super.init()
        statusItem?.autosaveName = "Haris.\(module.title)"

        if let button = statusItem?.button {
            button.image = nil
            button.title = ""
            // The battery icon has no text: its tooltip reads "Charge –" until the first reading.
            if case .glyph = module.widget { button.toolTip = "Charge –" } else { button.toolTip = module.title }
            button.setAccessibilityLabel(module.title)
            // Fill the button via autoresizing; Auto Layout constraints on the status bar button
            // triggered an AppKit layout-recursion warning.
            widgetView?.frame = button.bounds
            widgetView?.autoresizingMask = [.width, .height]
            if let widgetView { button.addSubview(widgetView) }
        }

        buildMenu()
        if popover != nil, let statusItem, let button = statusItem.button {
            // 1.2: a left click opens the drawn popover; the menu opens on a right-click.
            let presenter = StatusPopoverPresenter(item: statusItem)
            presenter.didClose = { [weak self] in self?.popoverDidClose() }
            self.presenter = presenter
            popoverHost = presenter.host
            button.target = self
            button.action = #selector(statusButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        } else {
            statusItem?.menu = menu
        }
    }

    /// Hiding revokes this consumer, including any open-menu detail token.
    /// `joinInFlight` is only for a mode switch that takes over this category's demand.
    func setShown(_ shown: Bool, joinInFlight: Bool = false) {
        guard !stopped else { return }
        let changed = isShown != shown
        isShown = shown
        if changed {
            ui?.setVisible(shown)
        }
        if statusItem?.isVisible != shown { statusItem?.isVisible = shown }
        if shown { start(joinInFlight: joinInFlight) }
        else {
            closePopover()
            if let subscription { runtime?.unsubscribe(subscription) }
            subscription = nil
            snapshot = nil
            acceptedFrames = nil
            isMenuOpen = false
        }
    }

    func start(joinInFlight: Bool = false) {
        guard !stopped, isShown, subscription == nil,
              let category = module.category, let runtime else { return }
        subscription = runtime.subscribe(category: category) { [weak self] frames in
            guard let self, !self.stopped, self.isShown, self.subscription != nil,
                  let snap = self.module.renderAccepted(frames, temperatureUnit: self.temperatureUnit, networkUnit: self.networkUnit, byteUnits: self.byteUnits) else { return }
            self.acceptedFrames = frames
            self.apply(snap)
        }
        // Show the frames the runtime seeded from living donors at once. A mode
        // switch also joins a read already in flight so its result is not lost;
        // a plain hide/show never inherits an older invocation.
        guard let subscription else { return }
        if joinInFlight { runtime.joinInFlight(subscription) }
        let seeded = runtime.frames(for: subscription)
        if !seeded.isEmpty, let snap = module.renderAccepted(seeded, temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: byteUnits) {
            acceptedFrames = seeded
            apply(snap)
        }
    }

    func refresh(force: Bool) {
        guard !stopped, isShown, let subscription else { return }
        if force { snapshot = nil; runtime?.refresh(subscription) }
    }

    func shutdown() {
        guard !stopped else { return }
        stopped = true
        closePopover()
        supportItem.isEnabled = false
        reportItem.isEnabled = false
        aboutItem.isEnabled = false
        temperatureBinding &+= 1
        if let temperatureObserver { temperatureCommands?.removeObserver(temperatureObserver) }
        temperatureObserver = nil; temperatureCommands = nil; acceptedFrames = nil
        if let subscription { runtime?.unsubscribe(subscription) }
        subscription = nil
        snapshot = nil
        isMenuOpen = false
    }

    // MARK: - Rendering

    private func apply(_ snap: ModuleSnapshot) {
        snapshot = snap
        ui?.apply(snap, isMenuOpen)
        widgetView?.lines = snap.barLines
        widgetView?.glyph = snap.barGlyph
        // The battery icon has no text, so its tooltip carries the charge, health and cycles.
        if snap.barGlyph != nil { statusItem?.button?.toolTip = snap.barText }
        if isMenuOpen { renderRows(snap.menuRows) }
    }

    /// The readings, then the actions; every setting lives on a window page.
    private func buildMenu() {
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "Refresh", action: #selector(refreshAll), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let open = NSMenuItem(title: "Open Haris", action: #selector(openBatteryBar), keyEquivalent: "o")
        open.target = self
        menu.addItem(open)
        aboutItem.action = #selector(openAbout)
        aboutItem.target = self
        menu.addItem(aboutItem)
        updateItem.action = #selector(checkForUpdates)
        updateItem.target = self
        menu.addItem(updateItem)
        refreshUpdateItem()
        supportItem.action = #selector(openSupport)
        supportItem.target = self
        menu.addItem(supportItem)
        reportItem.action = #selector(openReport)
        reportItem.target = self
        menu.addItem(reportItem)
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsPage), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Haris", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func renderRows(_ rows: [String]) {
        // Rebuild only when the row structure changes; otherwise update titles in place.
        let structureChanged = rows.count != rowItems.count
            || zip(rows, rowItems).contains { ($0 == "-") != $1.isSeparatorItem }
        if structureChanged {
            rowItems.forEach(menu.removeItem)
            rowItems = rows.map { $0 == "-" ? NSMenuItem.separator() : NSMenuItem() }
            for (i, item) in rowItems.enumerated() {
                item.isEnabled = false
                menu.insertItem(item, at: i)
            }
        }
        for (row, item) in zip(rows, rowItems) where !item.isSeparatorItem {
            let title = Self.attributed(row)
            if item.attributedTitle != title { item.attributedTitle = title }
        }
    }

    private static func attributed(_ row: String) -> NSAttributedString {
        if !row.contains("\t"), row.hasSuffix(":") {
            return NSAttributedString(string: String(row.dropLast()).uppercased(), attributes: [
                .font: headerFont, .foregroundColor: NSColor.secondaryLabelColor])
        }
        return NSAttributedString(string: row, attributes: [
            .font: rowFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: rowStyle])
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshUpdateItem()
        supportItem.isEnabled = !stopped
        reportItem.isEnabled = !stopped
        aboutItem.isEnabled = !stopped
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard !stopped, isShown, let subscription, !isMenuOpen else { return }
        isMenuOpen = true
        if let current = runtime?.frames(for: subscription), let snap = module.renderAccepted(current, temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: byteUnits) {
            renderRows(snap.menuRows)
        }
        runtime?.setMenuOpen(subscription, open: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard isMenuOpen else { return }
        isMenuOpen = false
        snapshot = nil
        if let subscription { runtime?.setMenuOpen(subscription, open: false) }
    }

    // MARK: - Actions

    @objc func openBatteryBar() {
        guard !stopped else { return }
        openMainWindow()
    }

    @objc private func openSettingsPage() {
        guard !stopped else { return }
        openSettings()
    }

    @objc private func checkForUpdates() {
        guard !stopped else { return }
        updates()?.checkNow()
    }

    @objc private func openAbout() {
        guard !stopped else { return }
        showAbout()
    }

    @objc private func openSupport() {
        guard !stopped else { return }
        contactSupport()
    }

    @objc private func openReport() {
        guard !stopped else { return }
        reportProblem()
    }

    /// Update Available… once a daily check found one; waits while a check is under way.
    private func refreshUpdateItem() {
        let shared = updates()
        updateItem.title = shared?.updateFound == true ? "Update Available…" : "Check for Updates…"
        updateItem.isEnabled = !stopped && shared?.canCheck == true
    }

    @objc private func refreshAll() {
        (NSApp.delegate as? AppDelegate)?.refreshAll()
    }

}


/// UI side effects are injected so lifecycle tests never allocate NSStatusItems.
struct ModuleControllerUI {
    var configure: (_ title: String, _ autosaveName: String, _ width: CGFloat) -> Void
    var setVisible: (Bool) -> Void
    var apply: (ModuleSnapshot, Bool) -> Void
    var popover = StatusPopoverHost()
}

/// One main-thread owner for subscription state and one shared scheduler pulse.
/// Core serializes terminal callbacks; this owner only pulls accepted immutable frames.
final class MenuMonitoringRuntime: ModuleDriving {
    private final class Consumer {
        let category: ModuleCategory
        let identity: SubscriptionIdentity
        let receive: ([MonitoringDelivery]) -> Void
        let receiveInvalidations: Bool
        /// When set, the only sources this consumer may ever read.
        let allowed: Set<SourceID>?
        var sources: Set<SourceID> = []
        var detailIdentity: SubscriptionIdentity?
        var detailRequested = false
        var frames: [SourceID: MonitoringDelivery] = [:]
        var retained: [SourceID: RetainedFrame] = [:]
        // Seeds are display provenance, never an acquisition receipt.
        var receipts: [SourceID: MonitoringDelivery] = [:]
        var unsubscribing = false
        init(category: ModuleCategory, identity: SubscriptionIdentity, receiveInvalidations: Bool,
             allowed: Set<SourceID>?, receive: @escaping ([MonitoringDelivery]) -> Void) {
            self.category = category; self.identity = identity; self.receive = receive
            self.receiveInvalidations = receiveInvalidations; self.allowed = allowed
        }
    }
    private struct RetainedFrame {
        let frame: MonitoringDelivery
        let interval: Double
    }
    // Keep the latest receipt-shaped snapshot separate from the original slots
    // still measuring in it. At most two immutable frames per eligible source;
    // neither transfer creates an acquisition receipt or a history observation.
    private struct RetainedSource {
        let latest: RetainedFrame
        let fallback: RetainedFrame?
    }
    private struct TargetKey: Hashable { let token: UInt64; let source: SourceID }
    private final class Target {
        var cursor: MonitoringDelivery?
        var measuring = false
        var state = ReturnRefreshState.refreshing
        init(cursor: MonitoringDelivery?) { self.cursor = cursor }
    }
    private final class ReturnTicket {
        let tokens: Set<UInt64>
        let started: Double
        let receive: (ReturnRefreshState) -> Void
        var targets: [TargetKey: Target] = [:]
        var state = ReturnRefreshState.idle
        var finished = false
        init(tokens: Set<UInt64>, started: Double, receive: @escaping (ReturnRefreshState) -> Void) {
            self.tokens = tokens; self.started = started; self.receive = receive
        }
    }
    private var dormant: [SourceID: RetainedSource] = [:]
    private var tickets: [UInt64: ReturnTicket] = [:]
    private var nextTicket: UInt64 = 0
    private func eligible(_ source: SourceID) -> Bool { source != .processDetail && source != .networkDetail }
    /// Default no-op observation of external delivery/invalidation boundaries.
    enum InvalidationBoundary { case afterHarvest, beforeRefresh }
    private let observeInvalidation: (InvalidationBoundary) -> Void
    // Same monotonic clock as Core for deferred detail and history boundaries.
    private let clock: () -> Double
    let history: HistoryBuffer
    private let service: MonitoringService
    private let startPulse: (@escaping () -> Void) -> (() -> Void)
    private let scheduleNext: (Double?) -> Void
    private var stopPulse: (() -> Void)?
    private var consumers: [UInt64: Consumer] = [:]
    private var nextIdentity: UInt64 = 0
    private var stopped = false
    private var lastWake: UInt64?
    private var acceptedAbsent = 0
    private var lastCharge: MonitoringDelivery?
    private var healthReuseBlocked = false
    private var revokedHealth: (generation: UInt64, acquisition: UInt64)?
    private var rejectedGeneration: [SourceID: UInt64] = [:]
    /// How many times each source's readings were withdrawn (a wake, a forced refresh), so a
    /// popover can tell that a reading it kept from before one is no longer fit to show (#531).
    private var withdrawn: [SourceID: UInt64] = [:]
    private var intervals: [String: Double] = [:]
    // Core drops lastStart on final cancellation; preserve only scheduling evidence,
    // never a closed identity or its right to receive results.
    private var detailDeadlines: [SourceID: Double] = [:]
    /// Issue #388: every subscriber callback runs inside a delivery batch: one pulse, harvest,
    /// subscription, return-refresh request, invalidation or unsubscription. Nested operations join
    /// the outer batch. When the outermost one ends, synchronously and on the same main-thread turn,
    /// each batch-end observer runs once, so a consumer can apply everything the batch delivered at once.
    private var deliveryDepth = 0
    private var batchEndObservers: [UInt64: () -> Void] = [:]
    private var nextBatchObserver: UInt64 = 0

    init(service: MonitoringService,
         startPulse: @escaping (@escaping () -> Void) -> (() -> Void),
         scheduleNext: @escaping (Double?) -> Void = { _ in },
         observeInvalidation: @escaping (InvalidationBoundary) -> Void = { _ in },
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         history: HistoryBuffer = HistoryBuffer()) {
        self.service = service; self.startPulse = startPulse; self.scheduleNext = scheduleNext
        self.observeInvalidation = observeInvalidation
        self.clock = clock
        self.history = history
    }
    var isStopped: Bool { stopped }
    /// True while subscriber callbacks of one delivery batch may still follow.
    var isDeliveringBatch: Bool { deliveryDepth > 0 }
    /// Runs `ended` each time an outermost delivery batch ends. Consumers that don't observe are unaffected.
    func observeDeliveryBatchEnd(_ ended: @escaping () -> Void) -> UInt64 {
        nextBatchObserver &+= 1
        batchEndObservers[nextBatchObserver] = ended
        return nextBatchObserver
    }
    func removeDeliveryBatchObserver(_ token: UInt64) { batchEndObservers.removeValue(forKey: token) }
    private func beginDeliveryBatch() { deliveryDepth += 1 }
    private func endDeliveryBatch() {
        deliveryDepth -= 1
        guard deliveryDepth == 0, !batchEndObservers.isEmpty else { return }
        // An observer removed by an earlier one in the same pass is skipped.
        for (token, ended) in batchEndObservers.sorted(by: { $0.key < $1.key }) where batchEndObservers[token] != nil { ended() }
    }
    /// The monotonic time the history is kept in.
    var now: Double { clock() }
    @discardableResult
    func configure(intervals: [String: Double]) -> Bool {
        precondition(Thread.isMainThread)
        guard !stopped, Set(intervals.keys) == Set(SourceID.allCases.map(\.rawValue)),
              intervals.values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return false }
        var replacements: [MonitoringDemand] = []
        // Only the runtime mutates its private service registrations. These
        // identities are already registered, with the same capabilities and
        // metric/detail shape; replacement cannot increase any Core bound.
        for consumer in Array(consumers.values) {
            for source in consumer.sources where self.intervals[source.rawValue] != intervals[source.rawValue] {
                replacements.append(demand(source, identity: consumer.identity, intervals: intervals))
            }
            if let identity = consumer.detailIdentity, let source = detailSource(consumer.category),
               self.intervals[source.rawValue] != intervals[source.rawValue] {
                replacements.append(demand(source, identity: identity, intervals: intervals))
            }
        }
        for replacement in replacements {
            precondition(service.register(replacement),
                         "An exclusively owned same-identity demand replacement must be accepted")
        }
        self.intervals = intervals
        reschedule()
        return true
    }
    private func identity() -> SubscriptionIdentity {
        nextIdentity &+= 1
        return SubscriptionIdentity(consumer: "menu.\(nextIdentity)", incarnation: nextIdentity)!
    }
    @discardableResult
    // Overview needs revocation notifications; existing menu callbacks remain delivery-only.
    /// `sources` narrows the category to only the readings a consumer needs.
    func subscribe(category: ModuleCategory, sources only: Set<SourceID>? = nil, receiveInvalidations: Bool = false,
                   receive: @escaping ([MonitoringDelivery]) -> Void) -> UInt64? {
        guard !stopped else { return nil }
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        // Harvest living donors before allocating an identity, without scheduling work.
        harvest()
        guard !stopped else { return nil }
        let id = identity(), token = nextIdentity
        let consumer = Consumer(category: category, identity: id,
                                receiveInvalidations: receiveInvalidations, allowed: only, receive: receive)
        consumers[token] = consumer
        for source in members(category) where source != .batteryHealth || acceptedAbsent < 2 {
            register(source, consumer: consumer)
        }
        seed(consumer)
        if stopPulse == nil {
            let stop = startPulse { [weak self] in self?.pulse() }
            guard !stopped, consumers[token] === consumer else { stop(); return nil }
            stopPulse = stop
        }
        reschedule()
        return token
    }
    private func members(_ category: ModuleCategory) -> [SourceID] {
        switch category {
        case .cpu: return [.cpuFast]
        case .gpu: return [.gpuFast]
        case .ram: return [.memoryFast]
        case .disk: return [.diskFast, .diskCapacity]
        case .network: return [.networkFast]
        case .sensors: return [.sensors]
        case .battery: return [.batteryCharge, .batteryHealth]
        }
    }
    private func detailSource(_ category: ModuleCategory) -> SourceID? {
        switch category { case .cpu: return .processDetail; case .network: return .networkDetail; default: return nil }
    }
    private func demand(_ source: SourceID, identity: SubscriptionIdentity,
                        intervals candidate: [String: Double]? = nil) -> MonitoringDemand {
        let shape: ([String], Set<DetailKind>)
        switch source {
        case .cpuFast: shape = (["cpu.usage"], [.cpu])
        case .gpuFast: shape = (["gpu.usage"], [.gpu])
        case .memoryFast: shape = (["memory.used", "memory.total", "memory.pressure"], [.memory])
        case .diskFast: shape = (["disk.read-rate", "disk.write-rate"], [.diskActivity])
        case .diskCapacity: shape = (["disk.used"], [.diskCapacity])
        case .networkFast: shape = (["network.download-rate", "network.upload-rate"], [.networkTraffic])
        case .networkDetail: shape = ([], [.networkInterface])
        case .processDetail: shape = ([], [.processes])
        case .sensors: shape = (["sensors.temperature", "sensors.fan-speed"], [.sensors])
        case .batteryCharge: shape = (["battery.charge"], [.batteryCharge])
        case .batteryHealth: shape = (["battery.cycles", "battery.health"], [.batteryHealth])
        }
        return MonitoringDemand(identity: identity, source: source,
            metrics: shape.0.compactMap { MetricCatalog.standard.resolve($0) }, details: shape.1,
            requestedInterval: (candidate ?? intervals)[source.rawValue] ?? SourceCapability.forSource(source).minimumInterval)!
    }
    /// How often `source` is read now, as the scheduler sees it.
    func effectiveInterval(_ source: SourceID) -> Double {
        demand(source, identity: SubscriptionIdentity(consumer: "projection", incarnation: 0)!).effectiveInterval
    }
    private func register(_ source: SourceID, consumer: Consumer) {
        guard consumer.allowed?.contains(source) ?? true else { return }
        if service.register(demand(source, identity: consumer.identity)) { consumer.sources.insert(source) }
    }
    /// Add this consumer to any acquisition already in flight for its sources.
    /// Never starts, forces or queues a read.
    func joinInFlight(_ token: UInt64) {
        guard !stopped, let consumer = consumers[token] else { return }
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        for source in consumer.sources { _ = service.requestRead(consumer.identity, source: source) }
        // A read that finished after subscribe's harvest but before the join was
        // published only to the outgoing audience: harvest it and adopt the newer
        // living donor frame, still as display provenance, never a receipt.
        harvest()
        guard !stopped, consumers[token] === consumer else { return }
        seed(consumer, onlyNewer: true)
        reschedule()
    }
    /// Seed display frames from the newest living donor, else dormant evidence.
    private func seed(_ consumer: Consumer, onlyNewer: Bool = false) {
        for source in consumer.sources where (source != .batteryHealth || !healthReuseBlocked) && (source != .batteryCharge || acceptedAbsent == 0) {
            let donors = consumers.values.filter { $0 !== consumer && $0.sources.contains(source) }
            // On hand-off a newer living failure revokes the incoming value and its fallback,
            // still never a receipt. Measuring keeps both; a failure cannot revive old data.
            if onlyNewer, eligible(source),
               let newest = donors.compactMap({ $0.frames[source] }).max(by: { older($0, than: $1) }),
               consumer.frames[source].map({ older($0, than: newest) }) ?? true,
               retainingValues(newest) == nil, !isMeasuring(newest),
               let frame = exposed(newest) {
                consumer.frames[source] = frame
                consumer.retained.removeValue(forKey: source)
                continue
            }
            let donor = donors.compactMap { retainedSource(source, from: $0) }
                .max { older($0.latest.frame, than: $1.latest.frame) }
            guard let evidence = donor ?? (onlyNewer ? nil : dormant[source]) else { continue }
            if onlyNewer, let current = consumer.frames[source], !older(current, than: evidence.latest.frame) { continue }
            if let frame = exposed(evidence.latest.frame, interval: evidence.latest.interval) {
                consumer.frames[source] = frame
                consumer.retained[source] = evidence.fallback
            }
        }
    }
    func unsubscribe(_ token: UInt64) {
        guard let consumer = consumers[token], !consumer.unsubscribing || stopped else { return }
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        consumer.unsubscribing = true
        // Consume accepted mail while the identity still lives. Its callback may
        // invalidate, stop, or remove another consumer; recheck before retaining.
        if !stopped { harvest() }
        guard consumers[token] === consumer else { return }
        if !stopped {
            for source in consumer.sources where eligible(source) {
                guard source != .batteryHealth || !healthReuseBlocked,
                      source != .batteryCharge || acceptedAbsent == 0 else { continue }
                if let candidate = retainedSource(source, from: consumer),
                   dormant[source].map({ !older(candidate.latest.frame, than: $0.latest.frame) }) ?? true {
                    dormant[source] = candidate
                }
            }
        }
        consumers.removeValue(forKey: token)
        for source in consumer.sources { service.cancel(consumer.identity, source: source, preserveCadence: eligible(source)) }
        closeDetail(consumer)
        consumer.frames.removeAll(); consumer.retained.removeAll(); consumer.receipts.removeAll()
        if consumers.isEmpty { stopPulse?(); stopPulse = nil }
        updateTickets()
    }
    private func retainedSource(_ source: SourceID, from consumer: Consumer) -> RetainedSource? {
        guard eligible(source), let frame = consumer.frames[source], exposed(frame) != nil else { return nil }
        let interval = demand(source, identity: consumer.identity).effectiveInterval
        // A surviving fallback already passed slot-by-slot revocation at harvest.
        // Available slots in a mixed latest frame must not displace that evidence.
        let fallback = consumer.retained[source] ?? retainingValues(frame)
            .map { RetainedFrame(frame: $0, interval: interval) }
        guard fallback != nil else { return nil }
        return RetainedSource(latest: RetainedFrame(frame: frame, interval: interval), fallback: fallback)
    }
    func retainedFrames(for token: UInt64) -> [MonitoringDelivery] {
        guard !stopped, let consumer = consumers[token] else { return [] }
        return consumer.retained.values.compactMap { exposed($0.frame, interval: $0.interval) }
            .sorted { $0.source.rawValue < $1.source.rawValue }
    }
    func requestReturnRefresh(_ tokens: [UInt64], receive: @escaping (ReturnRefreshState) -> Void) -> UInt64? {
        guard !stopped else { return nil }
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        harvest()
        let now = clock()
        guard !stopped, now.isFinite, now >= 0 else { return nil }
        let live = Set(tokens.filter { consumers[$0] != nil })
        if let existing = tickets.first(where: { !$0.value.finished && $0.value.tokens == live }) { return existing.key }
        for (handle, previous) in Array(tickets) where previous.finished && previous.tokens == live {
            tickets.removeValue(forKey: handle)
        }
        guard tickets.count < 256 else { return nil }
        nextTicket &+= 1
        let handle = nextTicket
        let ticket = ReturnTicket(tokens: live, started: now, receive: receive)
        for token in live {
            guard let consumer = consumers[token] else { continue }
            for source in consumer.sources where eligible(source) {
                ticket.targets[TargetKey(token: token, source: source)] = Target(cursor: consumer.receipts[source])
            }
        }
        tickets[handle] = ticket
        // Batch all requests before the ordinary drain so shared-family fairness
        // and physical lease ownership stay entirely in Core.
        updateTickets(publish: false)
        guard tickets[handle] === ticket, !stopped else { return nil }
        pulse()
        return handle
    }
    func returnRefreshState(_ request: UInt64) -> ReturnRefreshState { tickets[request]?.state ?? .idle }
    func cancelReturnRefresh(_ request: UInt64) { tickets.removeValue(forKey: request) }
    private func older(_ frame: MonitoringDelivery, than other: MonitoringDelivery) -> Bool {
        (frame.generation, frame.acquisitionID) < (other.generation, other.acquisitionID)
    }
    private func usable(_ frame: MonitoringDelivery) -> Bool {
        frame.samples.contains { if case .available = $0.state { return true }; return false }
            || frame.details.contains { if case .available = $0.state { return $0.completeness == .complete }; return false }
    }
    private func isMeasuring(_ frame: MonitoringDelivery) -> Bool {
        frame.samples.contains { if case .measuring = $0.state { return true }; return false }
            || frame.details.contains { if case .measuring = $0.state { return $0.completeness == .complete }; return false }
    }
    /// Preserve only original usable slots. A later receipt may retain a slot
    /// solely while that exact slot measures; failures and replacements revoke it.
    private func retainingValues(_ frame: MonitoringDelivery, whileMeasuring latest: MonitoringDelivery? = nil) -> MonitoringDelivery? {
        let samples = frame.samples.filter { sample in
            switch sample.state { case .available, .stale: break; default: return false }
            if let latest { return latest.samples.contains { if $0.id == sample.id, case .measuring = $0.state { return true }; return false } }
            return true
        }
        let details = frame.details.filter { detail in
            guard detail.completeness == .complete else { return false }
            switch detail.state { case .available, .stale: break; default: return false }
            if let latest { return latest.details.contains { if $0.kind == detail.kind, $0.completeness == .complete, case .measuring = $0.state { return true }; return false } }
            return true
        }
        return MonitoringDelivery(source: frame.source, acquisitionID: frame.acquisitionID,
                                  generation: frame.generation, samples: samples, details: details)
    }
    private func updateTickets(finalizeDeadline: Bool = false, publish: Bool = true) {
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        let now = clock()
        for (handle, ticket) in Array(tickets) where !ticket.finished {
            guard !stopped, tickets[handle] === ticket else { continue }
            for (key, target) in ticket.targets where target.state == .refreshing {
                guard let consumer = consumers[key.token], consumer.sources.contains(key.source) else {
                    target.state = .deferred; continue
                }
                if let receipt = consumer.receipts[key.source], target.cursor.map({ older($0, than: receipt) }) ?? true {
                    target.cursor = receipt
                    if usable(receipt) { target.state = .complete; continue }
                    if isMeasuring(receipt) { target.measuring = true }
                    else { target.state = .failed; continue }
                }
                switch service.requestRead(consumer.identity, source: key.source) {
                case .failed: target.state = .failed
                case .deferred: if !target.measuring { target.state = .deferred }
                case .queued, .joined: break
                }
                if finalizeDeadline, target.state == .refreshing, now.isFinite, now >= ticket.started, now - ticket.started >= 10 {
                    target.state = target.measuring ? .deferred : .failed
                }
            }
            let states = ticket.targets.values.map(\.state)
            let state: ReturnRefreshState = states.isEmpty ? .idle : states.contains(.refreshing) ? .refreshing
                : states.contains(.failed) ? .failed : states.contains(.deferred) ? .deferred : .complete
            if publish {
                ticket.finished = state != .refreshing
                if state != ticket.state { ticket.state = state; ticket.receive(state) }
            }
        }
    }
    func frames(for token: UInt64) -> [MonitoringDelivery] {
        guard !stopped, let consumer = consumers[token] else { return [] }
        return consumer.frames.values.compactMap { exposed($0) }.sorted { $0.source.rawValue < $1.source.rawValue }
    }
    /// Project age at every exposure, including recipients absent from Core's cache.
    private func exposed(_ frame: MonitoringDelivery, interval savedInterval: Double? = nil) -> MonitoringDelivery? {
        let now = clock()
        guard now.isFinite, now >= 0,
              let captured = frame.samples.first?.capturedAt ?? frame.details.first?.capturedAt,
              captured.isFinite, captured >= 0, captured <= now else { return nil }
        let interval = savedInterval ?? consumers.values.filter { $0.sources.contains(frame.source) }
            .map { demand(frame.source, identity: $0.identity).effectiveInterval }.min()
            ?? demand(frame.source, identity: SubscriptionIdentity(consumer: "projection", incarnation: 0)!).effectiveInterval
        guard (now - captured) / 2 > interval else { return frame }
        let details = frame.details.map { detail -> DetailSample in
            guard case .available(let value) = detail.state else { return detail }
            return DetailSample(kind: detail.kind, state: .stale(value), capturedAt: detail.capturedAt,
                displayTime: detail.displayTime, completeness: detail.completeness)!
        }
        return MonitoringDelivery(source: frame.source, acquisitionID: frame.acquisitionID,
            generation: frame.generation, samples: frame.samples.map { $0.markingStale() }, details: details)
    }
    private func revokeHealth(_ frame: MonitoringDelivery) {
        let key = (frame.generation, frame.acquisitionID)
        if revokedHealth.map({ ($0.generation, $0.acquisition) < key }) ?? true { revokedHealth = key }
    }
    private func isRevokedHealth(_ frame: MonitoringDelivery) -> Bool {
        revokedHealth.map { (frame.generation, frame.acquisitionID) <= ($0.generation, $0.acquisition) } ?? false
    }
    private func activateDetail(_ consumer: Consumer, force: Bool = false) {
        guard consumer.detailRequested, consumer.detailIdentity == nil,
              let source = detailSource(consumer.category) else { return }
        let now = clock()
        guard now.isFinite, now >= 0 else { return }
        // An existing demand already preserves Core's cadence. Otherwise wait
        // before registering, because registering after final cancel starts fresh.
        if !force, service.diagnostics(source).requests == 0,
           let deadline = detailDeadlines[source], now < deadline { return }
        let id = identity()
        if service.register(demand(source, identity: id)) { consumer.detailIdentity = id }
    }
    private func closeDetail(_ consumer: Consumer) {
        consumer.detailRequested = false
        guard let source = detailSource(consumer.category) else { return }
        if let id = consumer.detailIdentity {
            if let deadline = service.diagnostics(source).nextDeadline {
                detailDeadlines[source] = max(detailDeadlines[source] ?? deadline, deadline)
            }
            service.cancel(id, source: source)
        }
        consumer.detailIdentity = nil
        consumer.frames.removeValue(forKey: source)
    }
    func setMenuOpen(_ token: UInt64, open: Bool) {
        guard !stopped, let consumer = consumers[token], detailSource(consumer.category) != nil else { return }
        if open {
            consumer.detailRequested = true
            activateDetail(consumer)
        } else {
            closeDetail(consumer)
        }
        reschedule()
    }
    /// Harvest before scheduling: accepted charge absence can revoke health demand
    /// before the family slot becomes available for its next operation.
    func pulse() {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.pulse() }; return }
        guard !stopped else { return }
        // The whole pulse, both harvests and the return-refresh update, is one delivery batch.
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        history.prune(now: clock())
        harvest()
        guard !stopped else { return }
        for consumer in consumers.values { activateDetail(consumer) }
        updateTickets(publish: false)
        guard !stopped else { return }
        service.drain()
        harvest()
        updateTickets(finalizeDeadline: true)
        reschedule()
    }
    /// When the pulse is next needed: Core's next wake, a return refresh reaching
    /// its 10 s limit, or a reopened detail reaching its minimum interval.
    func nextWake() -> Double? {
        var wakes = [service.nextWake()].compactMap { $0 }
        for ticket in tickets.values where !ticket.finished && ticket.targets.values.contains(where: { $0.state == .refreshing }) {
            wakes.append(ticket.started + 10)
        }
        for consumer in consumers.values where consumer.detailRequested && consumer.detailIdentity == nil {
            if let source = detailSource(consumer.category), let deadline = detailDeadlines[source] { wakes.append(deadline) }
        }
        return wakes.min()
    }
    /// Hand the pulse its next wake after anything that may change it.
    private func reschedule() {
        guard !stopped, stopPulse != nil else { return }
        scheduleNext(nextWake())
    }
    private func harvest(rejecting sources: Set<SourceID> = []) {
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        let snapshot = Array(consumers.values)
        var collected: [SubscriptionIdentity: [MonitoringDelivery]] = [:]
        if !sources.isEmpty {
            for source in sources { dormant.removeValue(forKey: source) }
            for consumer in snapshot {
                consumer.retained = consumer.retained.filter { !sources.contains($0.key) }
                consumer.receipts = consumer.receipts.filter { !sources.contains($0.key) }
            }
            // Revoke every donor and collect all old mail before any callback can
            // reentrantly subscribe or harvest. Refresh retains old Core mail;
            // wake clears it, so retained consumer frames also establish rejection.
            for consumer in snapshot {
                var incoming = service.takeLatestDelivery(for: consumer.identity) ?? []
                if let id = consumer.detailIdentity { incoming += service.takeLatestDelivery(for: id) ?? [] }
                for frame in incoming + Array(consumer.frames.values) where sources.contains(frame.source) {
                    rejectedGeneration[frame.source] = max(rejectedGeneration[frame.source] ?? 0, frame.generation)
                }
                consumer.frames = consumer.frames.filter { !sources.contains($0.key) }
                collected[consumer.identity] = incoming
            }
        }
        for consumer in snapshot {
            guard !stopped, consumers.values.contains(where: { $0 === consumer }) else { continue }
            var incoming: [MonitoringDelivery]
            if sources.isEmpty {
                incoming = service.takeLatestDelivery(for: consumer.identity) ?? []
                if let id = consumer.detailIdentity { incoming += service.takeLatestDelivery(for: id) ?? [] }
            } else {
                incoming = collected[consumer.identity] ?? []
            }
            let invalidated = !sources.isDisjoint(with: consumer.sources)
                || consumer.detailIdentity != nil && detailSource(consumer.category).map(sources.contains) == true
            incoming = incoming.filter { frame in
                guard !sources.contains(frame.source) else { return false }
                return rejectedGeneration[frame.source].map { frame.generation > $0 } ?? true
            }
            guard !incoming.isEmpty else {
                if invalidated && consumer.receiveInvalidations { consumer.receive(framesForConsumer(consumer)) }
                continue
            }
            incoming = incoming.filter { frame in
                guard exposed(frame) != nil else { return false }
                guard let previous = consumer.frames[frame.source] else { return true }
                let at = frame.samples.first?.capturedAt ?? frame.details.first?.capturedAt ?? 0
                let oldAt = previous.samples.first?.capturedAt ?? previous.details.first?.capturedAt ?? 0
                return !older(frame, than: previous) && (frame.generation != previous.generation || at >= oldAt)
            }
            // Health published before an observed resumption cannot revive old data.
            if healthReuseBlocked {
                for frame in incoming where frame.source == .batteryHealth { revokeHealth(frame) }
            }
            // Presence evidence is accepted available charge only, once per acquisition.
            if let charge = incoming.first(where: { $0.source == .batteryCharge }),
               lastCharge?.acquisitionID != charge.acquisitionID || lastCharge?.generation != charge.generation {
                lastCharge = charge
                if let detail = charge.details.first(where: { $0.kind == .batteryCharge }),
                   case .available(.batteryCharge(let value)) = detail.state {
                    let suppressed = acceptedAbsent >= 2
                    switch value.presence {
                    case .absent:
                        acceptedAbsent = min(2, acceptedAbsent + 1)
                        healthReuseBlocked = true
                        dormant.removeValue(forKey: .batteryCharge); dormant.removeValue(forKey: .batteryHealth)
                        for battery in consumers.values where battery.category == .battery {
                            battery.retained.removeValue(forKey: .batteryCharge)
                            battery.retained.removeValue(forKey: .batteryHealth)
                        }
                        for battery in consumers.values where battery.category == .battery {
                            if let old = battery.frames[.batteryHealth] { revokeHealth(old) }
                        }
                        for old in incoming where old.source == .batteryHealth { revokeHealth(old) }
                    case .present:
                        acceptedAbsent = 0
                        if healthReuseBlocked {
                            for battery in consumers.values where battery.category == .battery {
                                if let old = battery.frames.removeValue(forKey: .batteryHealth) { revokeHealth(old) }
                            }
                        }
                        healthReuseBlocked = false
                    case .unknown: break
                    }
                    if !suppressed && acceptedAbsent >= 2 {
                        for battery in consumers.values where battery.category == .battery {
                            service.cancel(battery.identity, source: .batteryHealth)
                            battery.sources.remove(.batteryHealth)
                            battery.frames.removeValue(forKey: .batteryHealth)
                        }
                    } else if suppressed && acceptedAbsent == 0 {
                        for battery in consumers.values where battery.category == .battery { register(.batteryHealth, consumer: battery) }
                    }
                }
            }
            guard !stopped, consumers.values.contains(where: { $0 === consumer }) else { continue }
            let now = clock()
            for frame in incoming where frame.source != .batteryHealth || acceptedAbsent < 2 {
                if frame.source == .batteryHealth {
                    if healthReuseBlocked { revokeHealth(frame) }
                    else if isRevokedHealth(frame) { continue }
                }
                if let retained = consumer.retained[frame.source] {
                    consumer.retained[frame.source] = retainingValues(retained.frame, whileMeasuring: frame)
                        .map { RetainedFrame(frame: $0, interval: retained.interval) }
                }
                if consumer.receipts[frame.source].map({ older($0, than: frame) }) ?? true {
                    consumer.receipts[frame.source] = frame
                    // Dormant storage must never outlive a newer failure or a
                    // replacement. Measuring alone keeps the return fallback.
                    if !isMeasuring(frame) { dormant.removeValue(forKey: frame.source) }
                }
                let interval = demand(frame.source, identity: consumer.identity).effectiveInterval
                for sample in frame.samples { history.append(sample, now: now, effectiveInterval: interval) }
                consumer.frames[frame.source] = frame
            }
            consumer.receive(framesForConsumer(consumer))
        }
    }
    private func framesForConsumer(_ consumer: Consumer) -> [MonitoringDelivery] {
        consumer.frames.values.compactMap { exposed($0) }.sorted { $0.source.rawValue < $1.source.rawValue }
    }
    private func invalidate(_ sources: Set<SourceID>, boundary: () -> Void) {
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        harvest()
        guard !stopped else { return }
        observeInvalidation(.afterHarvest)
        guard !stopped else { return }
        observeInvalidation(.beforeRefresh)
        guard !stopped else { return }
        // Core serializes this operation with terminal callbacks. An old terminal
        // either publishes before this boundary and is collected below, or is
        // rejected by Core afterwards. No scheduler drain occurs in between.
        boundary()
        // Counted once the old frames can no longer arrive, and before any consumer hears they are gone.
        for source in sources { withdrawn[source, default: 0] &+= 1 }
        harvest(rejecting: sources)
        reschedule()
    }
    func withdrawals(of source: SourceID) -> UInt64 { withdrawn[source] ?? 0 }
    func refresh(_ token: UInt64) {
        guard !stopped, let consumer = consumers[token] else { return }
        activateDetail(consumer, force: true)
        var sources = consumer.sources
        if consumer.detailIdentity != nil, let source = detailSource(consumer.category) { sources.insert(source) }
        invalidate(sources) { for source in sources { service.refresh(source) } }
    }
    /// The world changed (a charger was plugged in or out): start a fresh read of
    /// one source now, discarding one already running. What is shown stays until
    /// the new reading lands; no other source is touched.
    func readNow(_ source: SourceID) {
        guard !stopped else { return }
        service.refresh(source)
        pulse()
    }
    /// A read is wanted soon: start one unless one is already running, which then
    /// counts. Never discards a running read; no other source is touched.
    func readSoon(_ source: SourceID) {
        guard !stopped else { return }
        service.readSoon(source)
        pulse()
    }
    func refreshAll() {
        guard !stopped else { return }
        for consumer in consumers.values { activateDetail(consumer, force: true) }
        let sources = Set(dormant.keys).union(consumers.values.flatMap { consumer -> [SourceID] in
            Array(consumer.sources) + (consumer.detailIdentity == nil ? [] : detailSource(consumer.category).map { [$0] } ?? [])
        })
        invalidate(sources) { for source in sources { service.refresh(source) } }
    }
    func wake(epoch: UInt64) {
        guard !stopped, lastWake == nil || epoch > lastWake! else { return }
        lastWake = epoch
        for consumer in consumers.values { activateDetail(consumer, force: true) }
        invalidate(Set(SourceID.allCases)) { service.wake(epoch: epoch) }
        history.wake(epoch: epoch, at: clock())
    }
    func shutdown() {
        guard !stopped else { return }
        beginDeliveryBatch(); defer { endDeliveryBatch() }
        stopped = true
        for consumer in Array(consumers.values) {
            consumer.frames.removeAll(); consumer.retained.removeAll(); consumer.receipts.removeAll()
        }
        dormant.removeAll(); tickets.removeAll()
        for consumer in Array(consumers.values) {
            if consumer.receiveInvalidations { consumer.receive([]) }
        }
        for token in Array(consumers.keys) { unsubscribe(token) }
        stopPulse?(); stopPulse = nil
    }
    // Compatibility with module constructors. UI uses renderAccepted instead.
    func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] {
        guard !stopped, let consumer = consumers.values.first(where: { $0.category == category }) else { return [] }
        return framesForConsumer(consumer)
    }
    func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] { read(category: category, force: false) }
}

extension LoginLaunchState {
    /// Menu check state: on, mixed while System Settings approval is pending, or off.
    var menuState: NSControl.StateValue {
        switch self {
        case .enabled: return .on
        case .requiresApproval: return .mixed
        case .disabled: return .off
        }
    }
}

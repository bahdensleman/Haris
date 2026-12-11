import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// One rendered block of the combined status item.
struct CombinedBlock: Equatable {
    let category: ModuleCategory
    let lines: [String]
    var glyph: BarGlyph? = nil
}

/// UI side effects are injected so tests never allocate an NSStatusItem.
struct CombinedStatusItemUI {
    var setVisible: (Bool) -> Void
    var apply: (_ blocks: [CombinedBlock], _ width: CGFloat) -> Void
}

struct CombinedMenuActions {
    var openMainWindow: () -> Void
    var openSettings: () -> Void = {}
    var refreshAll: () -> Void
    var quit: () -> Void
    var updates: () -> (any AppUpdates)? = { nil }
    var contactSupport: () -> Void = {}
    var reportProblem: () -> Void = {}
    var showAbout: () -> Void = {}
}

/// Optional single status item showing the selected categories in the saved order.
/// It renders accepted frames from the shared runtime and never reads sources itself.
/// All state is confined to the main thread.
final class CombinedStatusItemController: NSObject {
    static let gap: CGFloat = 8
    let menu = NSMenu()
    private(set) var isShown = false
    private(set) var order: [ModuleCategory] = []

    private let modules: [Module]
    private var runtime: MenuMonitoringRuntime?
    private let ui: CombinedStatusItemUI?
    private let actions: CombinedMenuActions
    private let statusItem: NSStatusItem?
    private var widgetViews: [ModuleCategory: BarWidgetView] = [:]
    private var subscriptions: [ModuleCategory: UInt64] = [:]
    private var frames: [ModuleCategory: [MonitoringDelivery]] = [:]
    private var temperatureUnit = TemperatureUnit.celsius
    private var networkUnit = NetworkUnit.bytes
    private var byteUnits = ByteUnits()
    private var commands: (any TopbarCommands)?
    private var observer: UInt64?
    private var binding: UInt64 = 0
    private var revision: UInt64?
    private var stopped = false

    /// Headless injection seam: no status-bar allocation.
    init(modules: [Module], runtime: MenuMonitoringRuntime, ui: CombinedStatusItemUI, actions: CombinedMenuActions) {
        self.modules = Self.canonical(modules); self.runtime = runtime
        self.ui = ui; self.actions = actions; statusItem = nil
        super.init()
        buildMenu()
    }

    init(modules: [Module], runtime: MenuMonitoringRuntime, actions: CombinedMenuActions) {
        self.modules = Self.canonical(modules); self.runtime = runtime
        ui = nil; self.actions = actions
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem?.autosaveName = "Haris.Combined"
        statusItem?.isVisible = false
        if let button = statusItem?.button {
            button.image = nil; button.title = ""
            button.toolTip = "Haris"
            button.setAccessibilityLabel("Haris")
        }
        buildMenu()
        statusItem?.menu = menu
    }

    private static func canonical(_ modules: [Module]) -> [Module] {
        modules.filter { $0.category != nil }.sorted {
            (PreferencesSchema.categories.firstIndex(of: key($0.category!)) ?? 0)
                < (PreferencesSchema.categories.firstIndex(of: key($1.category!)) ?? 0)
        }
    }
    private static func key(_ category: ModuleCategory) -> String { category == .ram ? "memory" : category.rawValue }
    private static func category(_ key: String) -> ModuleCategory? { key == "memory" ? .ram : ModuleCategory(rawValue: key) }
    private func module(_ category: ModuleCategory) -> Module? { modules.first { $0.category == category } }

    func bindTopbarCommands(_ commands: any TopbarCommands) {
        guard !stopped else { return }
        if let observer { self.commands?.removeObserver(observer) }
        binding &+= 1
        let current = binding
        observer = nil; revision = nil
        self.commands = commands
        let returned = commands.observe { [weak self] token, snapshot in
            guard let self, !self.stopped, self.binding == current,
                  self.observer == nil || self.observer == token,
                  self.revision.map({ snapshot.revision > $0 }) ?? true else { return }
            self.observer = token
            self.revision = snapshot.revision
            self.apply(snapshot.schema)
        }
        if binding == current, !stopped { observer = returned }
        else if let returned { commands.removeObserver(returned) }
    }

    /// Adopt a committed schema: selection, order and units.
    func apply(_ schema: PreferencesSchema) {
        guard !stopped else { return }
        order = schema.combinedOrder.compactMap(Self.category).filter { module($0) != nil }
        temperatureUnit = TemperatureUnit(rawValue: schema.temperature) ?? .celsius
        networkUnit = NetworkUnit(rawValue: schema.networkUnit) ?? .bytes
        byteUnits = ByteUnits(schema)
        if isShown { reconcile(); render() }
    }

    /// Showing subscribes each selected category and seeds its current frames;
    /// hiding releases all demand. `joining` lists categories taken over from the
    /// outgoing presentation, whose in-flight reads this item joins.
    func setShown(_ shown: Bool, joining: Set<ModuleCategory> = []) {
        guard !stopped, shown != isShown else { return }
        isShown = shown
        if shown {
            reconcile(joining: joining); render()
            ui?.setVisible(true); statusItem?.isVisible = true
        } else {
            ui?.setVisible(false); statusItem?.isVisible = false
            releaseAll()
        }
    }

    func shutdown() {
        guard !stopped else { return }
        stopped = true
        menu.items.first { $0.action == #selector(openSupport) }?.isEnabled = false
        menu.items.first { $0.action == #selector(openReport) }?.isEnabled = false
        menu.items.first { $0.action == #selector(openAbout) }?.isEnabled = false
        binding &+= 1
        if let observer { commands?.removeObserver(observer) }
        observer = nil; commands = nil
        releaseAll()
        runtime = nil
    }

    // MARK: - Demand

    /// Subscribe additions before releasing removals so shared sources keep their demand.
    private func reconcile(joining: Set<ModuleCategory> = []) {
        guard let runtime else { return }
        for category in order where subscriptions[category] == nil {
            guard let token = runtime.subscribe(category: category, receive: { [weak self] delivered in
                guard let self, !self.stopped, self.isShown, self.subscriptions[category] != nil else { return }
                self.frames[category] = delivered
                self.render()
            }) else { continue }
            subscriptions[category] = token
            if joining.contains(category) { runtime.joinInFlight(token) }
            frames[category] = runtime.frames(for: token)
        }
        for (category, token) in subscriptions where !order.contains(category) {
            runtime.unsubscribe(token)
            subscriptions[category] = nil; frames[category] = nil
        }
    }
    private func releaseAll() {
        for token in subscriptions.values { runtime?.unsubscribe(token) }
        subscriptions.removeAll(); frames.removeAll()
    }

    // MARK: - Rendering

    private func render() {
        let blocks = order.compactMap { category -> CombinedBlock? in
            guard let module = module(category) else { return nil }
            let snapshot = module.renderAccepted(frames[category] ?? [], temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: byteUnits)
            return CombinedBlock(category: category, lines: snapshot?.barLines ?? ["–"], glyph: snapshot?.barGlyph)
        }
        let widths = blocks.map { WidgetStyle.width(for: module($0.category)!.widget) }
        let height = statusItem?.button?.bounds.height ?? NSStatusBar.system.thickness
        let layout = Self.layout(widths: widths, height: height)
        ui?.apply(blocks, layout.width)
        guard let button = statusItem?.button else { return }
        statusItem?.length = layout.width
        for (category, view) in widgetViews where !order.contains(category) {
            view.removeFromSuperview(); widgetViews[category] = nil
        }
        for (block, frame) in zip(blocks, layout.frames) {
            let view = widgetViews[block.category] ?? BarWidgetView(widget: module(block.category)!.widget)
            if view.superview == nil { button.addSubview(view); widgetViews[block.category] = view }
            view.frame = frame
            view.lines = block.lines
            view.glyph = block.glyph
        }
    }

    /// Block frames left to right with a fixed gap; every block keeps its full width.
    static func layout(widths: [CGFloat], height: CGFloat = 22) -> (frames: [CGRect], width: CGFloat) {
        var x: CGFloat = 0
        var frames: [CGRect] = []
        for (index, width) in widths.enumerated() {
            if index > 0 { x += gap }
            frames.append(CGRect(x: x, y: 0, width: width, height: height))
            x += width
        }
        return (frames, x)
    }

    // MARK: - Menu

    /// The readings' actions only; every setting lives on a window page.
    private func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self
        addAction("Refresh", #selector(refreshAll), "r")
        addAction("Open Haris", #selector(openBatteryBar), "o")
        addAction("About Haris", #selector(openAbout), "")
        addAction("Check for Updates…", #selector(checkForUpdates), "")
        refreshUpdateItem()
        addAction("Contact Support…", #selector(openSupport), "")
        addAction("Report a Problem…", #selector(openReport), "")
        addAction("Settings…", #selector(openSettings), ",")
        menu.addItem(.separator())
        addAction("Quit Haris", #selector(quit), "q")
    }
    private func addAction(_ title: String, _ action: Selector, _ key: String) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self; menu.addItem(item)
    }

    // MARK: - Actions

    @objc private func refreshAll() { guard !stopped else { return }; actions.refreshAll() }
    @objc private func openBatteryBar() { guard !stopped else { return }; actions.openMainWindow() }
    @objc private func openSettings() { guard !stopped else { return }; actions.openSettings() }
    @objc private func checkForUpdates() { guard !stopped else { return }; actions.updates()?.checkNow() }
    @objc private func openAbout() { guard !stopped else { return }; actions.showAbout() }
    @objc private func openSupport() { guard !stopped else { return }; actions.contactSupport() }
    @objc private func openReport() { guard !stopped else { return }; actions.reportProblem() }
    /// Update Available… once a daily check found one; waits while a check is under way.
    private func refreshUpdateItem() {
        guard let item = menu.items.first(where: { $0.action == #selector(checkForUpdates) }) else { return }
        let shared = actions.updates()
        item.title = shared?.updateFound == true ? "Update Available…" : "Check for Updates…"
        item.isEnabled = !stopped && shared?.canCheck == true
    }
    @objc private func quit() { actions.quit() }
}

extension CombinedStatusItemController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshUpdateItem()
        menu.items.first { $0.action == #selector(openSupport) }?.isEnabled = !stopped
        menu.items.first { $0.action == #selector(openReport) }?.isEnabled = !stopped
        menu.items.first { $0.action == #selector(openAbout) }?.isEnabled = !stopped
    }
}

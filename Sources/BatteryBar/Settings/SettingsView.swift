import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// What a control on the Settings page asks for; the page controller turns it
/// into a call on a shared owner. The view itself never saves anything.
enum SettingsPageRequest: Equatable {
    case appearance(AppAppearance)
    case temperature(TemperatureUnit)
    case network(NetworkUnit)
    case memory(ByteUnit), storage(ByteUnit)
    case toggleLogin
    case clearReports
    case toggleTrash, showTrash
    case toggleDiskRefresh
    case openAccessSettings
    case restoreDefaults
    case automaticUpdates(Bool)
    case contactSupport, reportProblem, uninstallGuide
    case showInstall
}

/// Settings page: appearance, units, Launch at Login, the Disk breakdown, Reports and
/// the Trash, drawn in the Overview style. Every control uses an owner the
/// rest of the app already shares. All state is confined to the main thread.
final class SettingsView: NSView, TabLoopPage {
    var onRequest: (SettingsPageRequest) -> Void = { _ in }
    var firstControl: NSView? { appearanceChoice }
    /// Where Tab goes after the last control; the window shell sets it to its sidebar.
    weak var exitKeyView: NSView? { didSet { updateKeyOrder() } }

    private let errorLabel = SettingsView.wrapping("", id: "settings.error", color: .systemRed)
    private let appearanceChoice = NSSegmentedControl(labels: ["System", "Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private let temperature = NSSegmentedControl(labels: ["°C", "°F"], trackingMode: .selectOne, target: nil, action: nil)
    private let network = NSSegmentedControl(labels: ["Bytes/s", "Bits/s"], trackingMode: .selectOne, target: nil, action: nil)
    private let memory = NSSegmentedControl(labels: ["Decimal", "Binary"], trackingMode: .selectOne, target: nil, action: nil)
    private let storage = NSSegmentedControl(labels: ["Decimal", "Binary"], trackingMode: .selectOne, target: nil, action: nil)
    private let login = NSButton(checkboxWithTitle: "Launch at Login", target: nil, action: nil)
    private let loginDetail = SettingsView.wrapping("", id: "settings.login.detail", color: .secondaryLabelColor)
    private let autoUpdates = NSButton(checkboxWithTitle: "Check for updates automatically", target: nil, action: nil)
    /// Task 1.8: shown while Haris runs outside Applications.
    private let installDetail = SettingsView.wrapping(InstallLocation.settingsLine, id: "settings.install.detail", color: .systemOrange)
    private let installShow = NSButton(title: "Show in Finder", target: nil, action: nil)
    private var installRow: NSView?
    private let restore = NSButton(title: "Restore Defaults", target: nil, action: nil)
    private let contactSupport = NSButton(title: "Contact Support…", target: nil, action: nil)
    private let reportProblem = NSButton(title: "Report a Problem…", target: nil, action: nil)
    private let uninstall = NSButton(title: "How to Uninstall…", target: nil, action: nil)
    private let reportsText = SettingsView.wrapping("", id: "settings.reports.text", color: .labelColor)
    private let clearReports = NSButton(title: "Clear Reports History…", target: nil, action: nil)
    private let allowTrash = NSButton(checkboxWithTitle: "Allow Move to Trash", target: nil, action: nil)
    private let trashLog = SettingsView.wrapping("", id: "settings.trash.log", color: .labelColor)
    private let showTrash = NSButton(title: "Show Trash", target: nil, action: nil)
    private let keepDisk = NSButton(checkboxWithTitle: "Keep it up to date", target: nil, action: nil)
    private let diskStatus = SettingsView.wrapping("", id: "settings.disk.status", color: .secondaryLabelColor)
    private let accessStatus = SettingsView.label("Off", id: "settings.disk.access.status", color: .secondaryLabelColor)
    private let accessOpen = NSButton(title: "Open settings", target: nil, action: nil)

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("settings.root")
        build()
        render(nil)
        renderLogin(nil)
        renderReports(text: "Nothing recorded yet", canClear: false)
        renderTrash(allowed: false, editable: false, log: "Nothing moved to the Trash in the last 30 days", canShow: false)
        renderDiskBreakdown(on: false, editable: false, status: "")
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    // MARK: - Rendering

    /// Show the committed settings; nil means no settings owner yet, so nothing is editable.
    func render(_ snapshot: TopbarSnapshot?) {
        let available = snapshot != nil
        appearanceChoice.selectedSegment = AppAppearance.allCases.firstIndex(of: snapshot?.appearance ?? .system) ?? 0
        temperature.selectedSegment = snapshot?.temperatureUnit == .fahrenheit ? 1 : 0
        network.selectedSegment = snapshot?.networkUnit == .bits ? 1 : 0
        let sizes = snapshot?.byteUnits ?? ByteUnits()
        memory.selectedSegment = sizes.memory == .binary ? 1 : 0
        storage.selectedSegment = sizes.storage == .binary ? 1 : 0
        for control in [appearanceChoice, temperature, network, memory, storage, restore] { control.isEnabled = available }
    }

    /// The daily update check; hidden when there is no updater.
    func renderUpdates(automatic: Bool?) {
        autoUpdates.isHidden = automatic == nil
        autoUpdates.state = automatic == true ? .on : .off
    }

    /// The install line, while Haris runs outside Applications.
    func renderInstall(_ location: InstallLocation?) {
        installRow?.isHidden = !(location?.needsMove ?? false)
    }

    func renderLogin(_ state: LoginLaunchState?) {
        login.isEnabled = state != nil
        switch state {
        case .enabled?:
            login.state = .on; loginDetail.stringValue = "Haris opens when you log in."
        case .requiresApproval?:
            login.state = .mixed; loginDetail.stringValue = "Waiting for your approval in System Settings › General › Login Items."
        case .disabled?, nil:
            login.state = .off; loginDetail.stringValue = "Haris doesn't open at login."
        }
    }

    func renderReports(text: String, canClear: Bool) {
        reportsText.stringValue = text
        clearReports.isEnabled = canClear
    }

    func renderTrash(allowed: Bool, editable: Bool, log: String, canShow: Bool) {
        allowTrash.state = allowed ? .on : .off
        allowTrash.isEnabled = editable
        trashLog.stringValue = log
        showTrash.isEnabled = canShow
    }

    /// The Disk Breakdown card: the switch, and its last scan or why it waits.
    func renderDiskBreakdown(on: Bool, editable: Bool, status: String) {
        keepDisk.state = on ? .on : .off
        keepDisk.isEnabled = editable
        diskStatus.stringValue = status
    }

    /// 1.1.1 T1: the Full Disk Access row, On or Off.
    func renderAccess(on: Bool) {
        accessStatus.stringValue = on ? "On" : "Off"
        accessStatus.textColor = on ? .systemGreen : .secondaryLabelColor
    }

    /// One message line for a change that didn't happen; nil clears it.
    func showError(_ message: String?) {
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = message == nil
    }

    // MARK: - Building

    private func build() {
        let title = NSTextField(labelWithString: "Settings")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("settings.header.title")
        let subtitle = NSTextField(labelWithString: "How Haris looks and starts, and what it keeps")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor
        errorLabel.isHidden = true

        let left = column([appearanceCard(), unitsCard(), startupCard(), trashCard(), restoreCard()])
        let right = column([diskBreakdownCard(), reportsCard(), helpCard()])
        let columns = NSStackView(views: [left, right])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 16
        // The shorter column isn't stretched to the taller one's height; nothing in it grows.
        columns.setHuggingPriority(.init(1), for: .vertical)

        let content = NSStackView(views: [title, subtitle, errorLabel, columns])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(20, after: subtitle)
        content.setCustomSpacing(12, after: errorLabel)
        content.edgeInsets = NSEdgeInsets(top: 44, left: 32, bottom: 32, right: 32)
        content.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.addSubview(content)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            columns.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -64),
            errorLabel.widthAnchor.constraint(equalTo: columns.widthAnchor)
        ])
        updateKeyOrder()
    }

    private func appearanceCard() -> NSView {
        setUp(appearanceChoice, id: "settings.appearance", label: "Appearance", #selector(appearanceChanged(_:)))
        let note = Self.wrapping("System follows macOS. Applies to Haris's window and menus.",
                                 id: "settings.appearance.note", color: .secondaryLabelColor)
        return card("Appearance", id: "settings.card.appearance", rows: [appearanceChoice, note])
    }

    private func unitsCard() -> NSView {
        setUp(temperature, id: "settings.unit.temperature", label: "Temperature unit", #selector(temperatureChanged(_:)))
        setUp(network, id: "settings.unit.network", label: "Network speed unit", #selector(networkChanged(_:)))
        setUp(memory, id: "settings.unit.memory", label: "Memory unit", #selector(memoryChanged(_:)))
        setUp(storage, id: "settings.unit.storage", label: "Storage unit", #selector(storageChanged(_:)))
        let note = Self.wrapping("Used everywhere Haris shows a temperature, a network speed, memory or storage. "
                                 + "Decimal counts 1 GB as 1,000 MB, like Finder. Binary counts 1 GB as 1,024 MB, like Activity Monitor.",
                                 id: "settings.units.note", color: .secondaryLabelColor)
        return card("Units", id: "settings.card.units", rows: [
            row(Self.label("Temperature", id: "settings.unit.temperature.title"), [temperature]),
            row(Self.label("Network speed", id: "settings.unit.network.title"), [network]),
            row(Self.label("Memory", id: "settings.unit.memory.title"), [memory]),
            row(Self.label("Storage", id: "settings.unit.storage.title"), [storage]), note])
    }

    private func startupCard() -> NSView {
        login.allowsMixedState = true
        setUp(login, id: "settings.login", label: "Launch at Login", #selector(loginClicked(_:)))
        setUp(autoUpdates, id: "settings.updates.auto", label: "Check for updates automatically", #selector(autoUpdatesClicked(_:)))
        autoUpdates.isHidden = true
        setUp(installShow, id: "settings.install.show", label: "Show in Finder", #selector(showInstallClicked(_:)))
        installShow.bezelStyle = .rounded
        let installRow = row(installDetail, [installShow])
        installRow.isHidden = true
        self.installRow = installRow
        return card("Startup", id: "settings.card.startup", rows: [login, loginDetail, installRow, autoUpdates])
    }


    private func trashCard() -> NSView {
        setUp(allowTrash, id: "settings.trash.allow", label: "Allow Move to Trash", #selector(allowTrashClicked(_:)))
        setUp(showTrash, id: "settings.trash.show", label: "Show Trash", #selector(showTrashClicked(_:)))
        showTrash.bezelStyle = .rounded
        let note = Self.wrapping("Lets the Disk and Apps pages move items you review to the macOS Trash. Nothing is ever deleted; the space is freed when you empty the Trash.",
                                 id: "settings.trash.note", color: .secondaryLabelColor)
        let heading = Self.wrapping("Last 30 days", id: "settings.trash.heading", color: .secondaryLabelColor)
        // Every outcome of the 30 days: as tall as its lines, up to 120 pt, then it scrolls.
        trashLog.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(trashLog)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let fit = scroll.heightAnchor.constraint(equalTo: document.heightAnchor)
        // Below the text's compression resistance (750): a long log scrolls, its text is never squeezed.
        fit.priority = .init(740)
        NSLayoutConstraint.activate([
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 120),
            fit,
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            trashLog.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            trashLog.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            trashLog.topAnchor.constraint(equalTo: document.topAnchor),
            trashLog.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])
        return card("Move to Trash", id: "settings.card.trash", rows: [allowTrash, note, heading, scroll, showTrash])
    }

    private func diskBreakdownCard() -> NSView {
        setUp(keepDisk, id: "settings.disk.keep", label: "Keep it up to date", #selector(keepDiskClicked(_:)))
        let note = Self.wrapping("Haris scans your startup disk again every 6 hours while your Mac is charging, at low priority. Nothing is sent anywhere.",
                                 id: "settings.disk.note", color: .secondaryLabelColor)
        setUp(accessOpen, id: "settings.disk.access.open", label: "Open Full Disk Access settings", #selector(accessOpenClicked(_:)))
        accessOpen.bezelStyle = .rounded
        let accessTitle = Self.label("Full Disk Access", id: "settings.disk.access.title")
        let accessDetail = Self.label("Lets Disk measure protected folders.", id: "settings.disk.access.detail", color: .secondaryLabelColor)
        accessDetail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let accessText = NSStackView(views: [accessTitle, accessDetail])
        accessText.orientation = .vertical
        accessText.alignment = .leading
        accessText.spacing = 2
        let access = row(accessText, [accessStatus, accessOpen])
        return card("Disk Breakdown", id: "settings.card.diskBreakdown", rows: [keepDisk, note, diskStatus, access])
    }

    private func reportsCard() -> NSView {
        setUp(clearReports, id: "settings.reports.clear", label: "Clear Reports History", #selector(clearReportsClicked(_:)))
        clearReports.bezelStyle = .rounded
        let note = Self.wrapping("Charge, use, temperature and battery health are kept only on this Mac, for 30 days.",
                                 id: "settings.reports.note", color: .secondaryLabelColor)
        return card("Reports History", id: "settings.card.reports", rows: [reportsText, clearReports, note])
    }

    /// Sales task 7: where to write, and a button that opens a new message to support.
    private func helpCard() -> NSView {
        setUp(contactSupport, id: "settings.help.contact", label: "Contact Support…", #selector(contactSupportClicked(_:)))
        contactSupport.bezelStyle = .rounded
        setUp(reportProblem, id: "settings.help.report", label: "Report a Problem…", #selector(reportProblemClicked(_:)))
        reportProblem.bezelStyle = .rounded
        setUp(uninstall, id: "settings.help.uninstall", label: "How to Uninstall…", #selector(uninstallClicked(_:)))
        uninstall.bezelStyle = .rounded
        let note = Self.wrapping("Questions or a problem? Write to \(SupportMail.address).", id: "settings.help.note",
                                 color: .secondaryLabelColor)
        let buttons = NSStackView(views: [contactSupport, reportProblem, uninstall])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        return card("Help", id: "settings.card.help", rows: [note, buttons])
    }

    private func restoreCard() -> NSView {
        setUp(restore, id: "settings.restore", label: "Restore Defaults", #selector(restoreClicked(_:)))
        restore.bezelStyle = .rounded
        let note = Self.wrapping("Sets the appearance and units back to their defaults. Menu bar items, refresh rates, alerts and Launch at Login stay as they are.",
                                 id: "settings.restore.note", color: .secondaryLabelColor)
        return card("Defaults", id: "settings.card.restore", rows: [note, restore])
    }

    // MARK: - Pieces

    private func setUp(_ control: NSControl, id: String, label: String, _ action: Selector) {
        control.setAccessibilityIdentifier(id)
        control.setAccessibilityLabel(label)
        control.target = self
        control.action = action
    }

    private func column(_ cards: [NSView]) -> NSStackView {
        let stack = NSStackView(views: cards)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        for card in cards { card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func card(_ title: String, id: String, rows: [NSView]) -> NSView {
        let card = OverviewCardView(id: id)
        card.setAccessibilityLabel(title)
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let stack = NSStackView(views: [heading] + rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(12, after: heading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ]
        constraints += rows.filter { !($0 is NSButton) }.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) }
        NSLayoutConstraint.activate(constraints)
        return card
    }

    /// A title on the left and controls on the right.
    private func row(_ title: NSView, _ controls: [NSView]) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [title, spacer] + controls)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }

    private static func label(_ text: String, id: String, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = color
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityIdentifier(id)
        return label
    }

    private static func wrapping(_ text: String, id: String, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = color
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.setAccessibilityIdentifier(id)
        return label
    }

    /// Tab order follows the page: left column top to bottom, then the right column,
    /// then back out to the window's sidebar.
    private func updateKeyOrder() {
        let order: [NSView] = [appearanceChoice, temperature, network, memory, storage, login, installShow, autoUpdates, restore, keepDisk, accessOpen, allowTrash, showTrash, clearReports, contactSupport, reportProblem, uninstall]
        for (index, view) in order.enumerated() {
            view.nextKeyView = index + 1 < order.count ? order[index + 1] : (exitKeyView ?? order[0])
        }
    }

    // MARK: - Actions

    @objc private func appearanceChanged(_ sender: NSSegmentedControl) {
        guard AppAppearance.allCases.indices.contains(sender.selectedSegment) else { return }
        onRequest(.appearance(AppAppearance.allCases[sender.selectedSegment]))
    }
    @objc private func temperatureChanged(_ sender: NSSegmentedControl) {
        onRequest(.temperature(sender.selectedSegment == 1 ? .fahrenheit : .celsius))
    }
    @objc private func networkChanged(_ sender: NSSegmentedControl) {
        onRequest(.network(sender.selectedSegment == 1 ? .bits : .bytes))
    }
    @objc private func memoryChanged(_ sender: NSSegmentedControl) {
        onRequest(.memory(sender.selectedSegment == 1 ? .binary : .decimal))
    }
    @objc private func storageChanged(_ sender: NSSegmentedControl) {
        onRequest(.storage(sender.selectedSegment == 1 ? .binary : .decimal))
    }
    @objc private func loginClicked(_ sender: NSButton) { onRequest(.toggleLogin) }
    @objc private func autoUpdatesClicked(_ sender: NSButton) { onRequest(.automaticUpdates(sender.state == .on)) }
    @objc private func showInstallClicked(_ sender: NSButton) { onRequest(.showInstall) }
    @objc private func allowTrashClicked(_ sender: NSButton) { onRequest(.toggleTrash) }
    @objc private func showTrashClicked(_ sender: NSButton) { onRequest(.showTrash) }
    @objc private func keepDiskClicked(_ sender: NSButton) { onRequest(.toggleDiskRefresh) }
    @objc private func accessOpenClicked(_ sender: NSButton) { onRequest(.openAccessSettings) }
    @objc private func clearReportsClicked(_ sender: NSButton) { onRequest(.clearReports) }
    @objc private func restoreClicked(_ sender: NSButton) { onRequest(.restoreDefaults) }
    @objc private func contactSupportClicked(_ sender: NSButton) { onRequest(.contactSupport) }
    @objc private func reportProblemClicked(_ sender: NSButton) { onRequest(.reportProblem) }
    @objc private func uninstallClicked(_ sender: NSButton) { onRequest(.uninstallGuide) }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
}

/// Binds the Settings page to the shared settings owner, login state, the Disk
/// breakdown, Reports and Trash while it is shown. A refused change shows a message and the
/// page re-renders the real state.
final class SettingsPageController {
    let view = SettingsView()
    private let commands: () -> (any TopbarCommands)?
    private let login: () -> LoginLaunchController?
    /// Asks a question; the second text names the button that goes ahead.
    private let confirm: (String, String) -> Bool
    private var bound: (any TopbarCommands)?
    private var observer: UInt64?
    private var revision: UInt64?
    private var boundLogin: LoginLaunchController?
    private var loginObserver: UInt64?
    private let updates: () -> (any AppUpdates)?
    private var boundUpdates: (any AppUpdates)?
    private var updatesObserver: UInt64?
    private let reports: () -> ReportsRecorder?
    private let trash: () -> SafeTrash?
    private var boundTrash: SafeTrash?
    private var trashObserver: UInt64?
    private var boundReports: ReportsRecorder?
    private var reportsObserver: UInt64?
    private let contactSupport: () -> Void
    private let reportProblemAction: () -> Void
    private let openUninstallGuide: () -> Void
    private var attached = false
    /// The Disk Breakdown card's switch and last scan.
    private let diskBreakdown: () -> DiskBreakdownStore?
    private var boundDisk: DiskBreakdownStore?
    private var diskObserver: UInt64?
    /// Haris became active: the person may come back from System Settings.
    private var activeObserver: NSObjectProtocol?
    private let now: () -> Date
    private let timeZone: TimeZone
    private let install: () -> InstallLocation?
    private let revealInstall: () -> Void
    /// 1.1.1 T1: whether Haris has Full Disk Access, and the way to System Settings.
    private let fullDiskAccess: () -> Bool
    private let openAccessSettings: () -> Void

    init(commands: @escaping () -> (any TopbarCommands)?, login: @escaping () -> LoginLaunchController?,
         reports: @escaping () -> ReportsRecorder? = { nil },
         trash: @escaping () -> SafeTrash? = { nil },
         updates: @escaping () -> (any AppUpdates)? = { nil }, contactSupport: @escaping () -> Void = {},
         reportProblem: @escaping () -> Void = {},
         openUninstallGuide: @escaping () -> Void = {},
         diskBreakdown: @escaping () -> DiskBreakdownStore? = { nil },
         now: @escaping () -> Date = Date.init, timeZone: TimeZone = .current,
         install: @escaping () -> InstallLocation? = { nil }, revealInstall: @escaping () -> Void = {},
         fullDiskAccess: @escaping () -> Bool = { false }, openAccessSettings: @escaping () -> Void = {},
         confirm: @escaping (String, String) -> Bool = { DestructiveAlert.ask($0, action: $1) }) {
        self.fullDiskAccess = fullDiskAccess
        self.openAccessSettings = openAccessSettings
        self.diskBreakdown = diskBreakdown
        self.install = install
        self.revealInstall = revealInstall
        self.now = now
        self.timeZone = timeZone
        self.updates = updates
        self.contactSupport = contactSupport
        self.reportProblemAction = reportProblem
        self.openUninstallGuide = openUninstallGuide
        self.commands = commands
        self.login = login
        self.reports = reports
        self.trash = trash
        self.confirm = confirm
        view.onRequest = { [weak self] in self?.handle($0) }
    }

    func attach() {
        detach()
        attached = true
        view.showError(nil)
        view.renderInstall(install())
        if let owner = commands() {
            bound = owner
            observer = owner.observe { [weak self] _, snapshot in
                guard let self, self.revision.map({ snapshot.revision >= $0 }) ?? true else { return }
                self.revision = snapshot.revision
                self.view.render(snapshot)
            }
            if observer == nil { bound = nil; view.render(nil) }
        } else {
            view.render(nil)
        }
        if let shared = login() {
            boundLogin = shared
            loginObserver = shared.observe { [weak self] in self?.view.renderLogin($0) }
            shared.refresh()
        } else {
            view.renderLogin(nil)
        }
        if let shared = updates() {
            boundUpdates = shared
            updatesObserver = shared.observe { [weak self] in self?.renderUpdates() }
        }
        renderUpdates()
        if let shared = reports() {
            boundReports = shared
            reportsObserver = shared.observe { [weak self] in self?.renderReports() }
        }
        renderReports()
        if let shared = trash() {
            boundTrash = shared
            trashObserver = shared.observe { [weak self] in self?.renderTrash() }
        }
        renderTrash()
        if let shared = diskBreakdown() {
            boundDisk = shared
            diskObserver = shared.observe { [weak self] in self?.renderDiskBreakdown() }
        }
        renderDiskBreakdown()
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                                object: nil, queue: nil) { [weak self] _ in self?.renderAccess() }
        renderAccess()
    }

    /// Full Disk Access may have changed (the sheet closed).
    func accessChanged() { if attached { renderAccess() } }
    private func renderAccess() { view.renderAccess(on: fullDiskAccess()) }

    /// Owners bound after the page was shown take effect at once.
    func ownersChanged() { if attached { attach() } }

    func detach() {
        attached = false
        if let observer { bound?.removeObserver(observer) }
        if let loginObserver { boundLogin?.removeObserver(loginObserver) }
        observer = nil; bound = nil; revision = nil
        loginObserver = nil; boundLogin = nil
        if let updatesObserver { boundUpdates?.removeObserver(updatesObserver) }
        updatesObserver = nil; boundUpdates = nil
        if let reportsObserver { boundReports?.removeObserver(reportsObserver) }
        reportsObserver = nil; boundReports = nil
        if let trashObserver { boundTrash?.removeObserver(trashObserver) }
        trashObserver = nil; boundTrash = nil
        if let diskObserver { boundDisk?.removeObserver(diskObserver) }
        diskObserver = nil; boundDisk = nil
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = nil
    }

    /// Keep it up to date waits for a first Home or Startup Disk scan, and says so.
    private func renderDiskBreakdown() {
        guard let store = boundDisk else { return view.renderDiskBreakdown(on: false, editable: false, status: "") }
        let status: String
        if let last = store.current {
            status = "Last scan: \(DiskBreakdown.when(last.date, now: now(), timeZone: timeZone))"
        } else {
            status = "Starts after you scan Home or the startup disk on the Disk page."
        }
        view.renderDiskBreakdown(on: store.keepUpToDate, editable: true, status: status)
    }

    private func renderUpdates() { view.renderUpdates(automatic: boundUpdates?.automaticallyChecks) }

    private func renderTrash() {
        guard let owner = boundTrash else {
            return view.renderTrash(allowed: false, editable: false, log: "Nothing moved to the Trash in the last 30 days", canShow: false)
        }
        let unit = bound?.snapshot.byteUnits.storage ?? .decimal
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM, HH:mm"
        let lines = owner.state.log.reversed().map { entry in
            "\(formatter.string(from: entry.at)) · \(entry.name)"
                + (entry.moved ? (entry.size.map { " · " + DiskText.size($0, unit: unit) } ?? "")
                               : " · not moved: " + (entry.reason ?? "unknown reason"))
        }
        let log = owner.readOnly ? "Haris's Trash settings were saved by a newer version or can't be read; Move to Trash stays off."
            : lines.isEmpty ? "Nothing moved to the Trash in the last 30 days" : lines.joined(separator: "\n")
        view.renderTrash(allowed: owner.allowed, editable: !owner.readOnly, log: log, canShow: true)
    }

    private func renderReports() {
        guard let owner = boundReports else { return view.renderReports(text: "Nothing recorded yet", canClear: false) }
        let days = owner.daysRecorded
        let text = owner.readOnly ? "Saved by a newer Haris version; can't be changed here."
            : owner.loadFailed ? "The saved history can't be read. Clear it to start again."
            : days == 0 ? "Nothing recorded yet"
            : "\(days) day\(days == 1 ? "" : "s") recorded on this Mac"
        let hasData = !owner.history.points.isEmpty || !owner.history.health.isEmpty
        view.renderReports(text: text, canClear: (hasData || owner.loadFailed) && !owner.readOnly)
    }

    private func handle(_ request: SettingsPageRequest) {
        switch request {
        case .toggleLogin:
            guard let boundLogin else { return }
            view.showError(Self.message(boundLogin.toggle()))
            // A click already flipped the box; show the real state even when nothing changed.
            view.renderLogin(boundLogin.state)
        case .automaticUpdates(let on):
            boundUpdates?.automaticallyChecks = on
            renderUpdates()
        case .contactSupport:
            guard attached else { return }
            contactSupport()
        case .reportProblem:
            guard attached else { return }
            reportProblemAction()
        case .uninstallGuide:
            guard attached else { return }
            openUninstallGuide()
        case .toggleTrash:
            guard let owner = boundTrash else { return }
            do {
                try owner.setAllowed(!owner.allowed)
                view.showError(nil)
            } catch {
                view.showError("Couldn't change Allow Move to Trash.")
            }
            // A click already flipped the box; show the real state even when nothing changed.
            renderTrash()
        case .openAccessSettings:
            openAccessSettings()
        case .toggleDiskRefresh:
            guard let store = boundDisk else { return }
            view.showError(store.setKeepUpToDate(!store.keepUpToDate) ? nil : "Couldn't change Keep it up to date.")
            renderDiskBreakdown()
        case .showTrash:
            boundTrash?.showTrash()
        case .showInstall:
            revealInstall()
        case .clearReports:
            guard let owner = boundReports, !owner.history.points.isEmpty || !owner.history.health.isEmpty || owner.loadFailed,
                  confirm("Clear all Reports history? The charge, use, temperature and battery health saved on this Mac are removed. This can't be undone.", "Delete")
            else { return }
            do {
                try owner.clear()
                view.showError(nil)
            } catch {
                view.showError("Couldn't clear the Reports history.")
            }
            renderReports()
        case .appearance, .temperature, .network, .memory, .storage, .restoreDefaults:
            change(request)
        }
    }

    private func change(_ request: SettingsPageRequest) {
        guard let owner = bound, let revision else { return }
        do {
            switch request {
            case .appearance(let appearance):
                try general(owner).setAppearance(appearance, expectedRevision: revision)
            case .temperature(let unit):
                try owner.setTemperatureUnit(unit, expectedRevision: revision)
            case .network(let unit):
                try owner.setNetworkUnit(unit, expectedRevision: revision)
            case .memory(let unit):
                try general(owner).setMemoryUnit(unit, expectedRevision: revision)
            case .storage(let unit):
                try general(owner).setStorageUnit(unit, expectedRevision: revision)
            case .restoreDefaults:
                try general(owner).restoreGeneralDefaults(expectedRevision: revision)
            default:
                return
            }
            view.showError(nil)
        } catch {
            NSLog("Haris: Settings page change refused: %@", "\(error)")
            view.showError(TopbarPageController.message(error))
            view.render(owner.snapshot)
        }
    }

    /// One message line for a Launch at Login click that changed nothing.
    static func message(_ result: LoginToggleResult) -> String? {
        switch result {
        case .changed, .openedApproval: return nil
        case .needsInstallation:
            return "Install Haris in Applications first: move Haris.app to the Applications folder, open it from there, then enable Launch at Login."
        case .failed(let reason):
            return "Couldn't change Launch at Login: \(reason)"
        }
    }

    private func general(_ owner: any TopbarCommands) throws -> GeneralSettingsCommands {
        guard let commands = owner as? GeneralSettingsCommands else { throw TopbarCommandFailure.unavailable }
        return commands
    }
}

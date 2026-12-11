import AppKit

/// The Extensions page (Issue #219, owner's layout A): a gallery of extension
/// cards. Each tool (Downloads and Smart Power from Issue #225, Drive Health,
/// Intel Apps from B5, Issue #453, and the rest) opens its own view in place of
/// the gallery; the last card invites suggestions.
final class ExtensionsView: NSView, TabLoopPage {
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let powerButton = NSButton(title: "Open", target: nil, action: nil)
    private let healthButton = NSButton(title: "Open", target: nil, action: nil)
    private let intelButton = NSButton(title: "Open", target: nil, action: nil)
    private let healthReportButton = NSButton(title: "Open", target: nil, action: nil)
    private let healthReport: () -> HealthReportController?
    private var healthReportView: HealthReportView?
    private let connectionHistoryButton = NSButton(title: "Open", target: nil, action: nil)
    private let connectionHistory: () -> ConnectionHistoryController?
    private var connectionHistoryView: ConnectionHistoryView?
    private let networkSpeedButton = NSButton(title: "Open", target: nil, action: nil)
    private let networkSpeed: () -> NetworkSpeedController?
    private var networkSpeedView: NetworkSpeedView?
    private let diskSpeedButton = NSButton(title: "Open", target: nil, action: nil)
    private let diskSpeed: () -> DiskSpeedController?
    private var diskSpeedView: DiskSpeedView?
    private let externalDisksButton = NSButton(title: "Open", target: nil, action: nil)
    private let externalDisks: () -> ExternalDisksController?
    private var externalDisksView: ExternalDisksView?
    private let openPortsButton = NSButton(title: "Open", target: nil, action: nil)
    private let openPorts: () -> OpenPortsController?
    private var openPortsView: OpenPortsView?
    private let crashHistoryButton = NSButton(title: "Open", target: nil, action: nil)
    private let crashHistory: () -> CrashHistoryController?
    private var crashHistoryView: CrashHistoryView?
    private let quitAppsButton = NSButton(title: "Open", target: nil, action: nil)
    private let quitApps: () -> QuitAppsController?
    private var quitAppsView: QuitAppsView?
    private let screenToolsButton = NSButton(title: "Open", target: nil, action: nil)
    private let screenTools: () -> ScreenToolsController?
    private var screenToolsView: ScreenToolsView?
    private let suggestButton = NSButton(title: "Send a Suggestion", target: nil, action: nil)
    private let gallery = NSStackView()
    private let galleryScroll = NSScrollView()
    /// The cards' buttons in the owner's topic order (#572); Tab follows it.
    private var cardButtons: [NSButton] {
        [healthReportButton, healthButton, crashHistoryButton, externalDisksButton, diskSpeedButton, openButton,
         networkSpeedButton, connectionHistoryButton, openPortsButton, quitAppsButton, intelButton, powerButton,
         screenToolsButton, suggestButton]
    }
    private var firstCard: NSButton { cardButtons[0] }
    private var toolOpen: Bool {
        downloadsView != nil || powerView != nil || healthView != nil || intelView != nil
            || externalDisksView != nil || diskSpeedView != nil || networkSpeedView != nil || connectionHistoryView != nil || healthReportView != nil
            || screenToolsView != nil || quitAppsView != nil || crashHistoryView != nil || openPortsView != nil
    }
    private let suggest: () -> Void
    private let downloads: () -> DownloadManager?
    private let smartPower: () -> SmartPowerController?
    private let diskHealth: () -> DiskHealthController?
    private let healthClock: () -> Double
    private let intelApps: () -> IntelAppsEnvironment?
    private let awake: () -> AwakeEnvironment?
    private var healthView: DriveHealthView?
    /// The Intel Apps view while it is open.
    private var intelView: IntelAppsView?
    /// The Downloads view while it is open.
    private var downloadsView: DownloadsView?
    /// The Smart Power view while it is open.
    private var powerView: SmartPowerView?
    private var attached = false
    var firstControl: NSView? {
        downloadsView?.firstControl ?? powerView?.firstControl ?? healthView?.firstControl ?? intelView?.firstControl ?? externalDisksView?.firstControl ?? diskSpeedView?.firstControl ?? networkSpeedView?.firstControl ?? connectionHistoryView?.firstControl ?? healthReportView?.firstControl ?? screenToolsView?.firstControl ?? quitAppsView?.firstControl ?? crashHistoryView?.firstControl ?? openPortsView?.firstControl ?? firstCard
    }
    /// Where Tab goes after the page's last control; the window shell sets it to its sidebar.
    weak var exitKeyView: NSView? {
        didSet {
            suggestButton.nextKeyView = exitKeyView
            downloadsView?.exitKeyView = exitKeyView
            powerView?.exitKeyView = exitKeyView
            healthView?.exitKeyView = exitKeyView
            intelView?.exitKeyView = exitKeyView
            externalDisksView?.exitKeyView = exitKeyView
            diskSpeedView?.exitKeyView = exitKeyView
            networkSpeedView?.exitKeyView = exitKeyView
            connectionHistoryView?.exitKeyView = exitKeyView
            healthReportView?.exitKeyView = exitKeyView
            screenToolsView?.exitKeyView = exitKeyView
            quitAppsView?.exitKeyView = exitKeyView
            crashHistoryView?.exitKeyView = exitKeyView
            openPortsView?.exitKeyView = exitKeyView
        }
    }

    init(suggest: @escaping () -> Void, downloads: @escaping () -> DownloadManager? = { nil },
         smartPower: @escaping () -> SmartPowerController? = { nil },
         diskHealth: @escaping () -> DiskHealthController? = { nil },
         healthClock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         intelApps: @escaping () -> IntelAppsEnvironment? = { nil },
         screenTools: @escaping () -> ScreenToolsController? = { nil },
         quitApps: @escaping () -> QuitAppsController? = { nil },
         crashHistory: @escaping () -> CrashHistoryController? = { nil },
         openPorts: @escaping () -> OpenPortsController? = { nil },
         awake: @escaping () -> AwakeEnvironment? = { nil },
         healthReport: @escaping () -> HealthReportController? = { nil },
         connectionHistory: @escaping () -> ConnectionHistoryController? = { nil },
         networkSpeed: @escaping () -> NetworkSpeedController? = { nil },
         diskSpeed: @escaping () -> DiskSpeedController? = { nil },
         externalDisks: @escaping () -> ExternalDisksController? = { nil }) {
        self.suggest = suggest
        self.downloads = downloads
        self.smartPower = smartPower
        self.diskHealth = diskHealth; self.healthClock = healthClock
        self.healthReport = healthReport
        self.intelApps = intelApps; self.awake = awake; self.externalDisks = externalDisks; self.diskSpeed = diskSpeed; self.networkSpeed = networkSpeed; self.connectionHistory = connectionHistory
        self.screenTools = screenTools; self.quitApps = quitApps; self.crashHistory = crashHistory; self.openPorts = openPorts
        super.init(frame: NSRect(x: 0, y: 0, width: 856, height: 640))
        setAccessibilityIdentifier("extensions.root")
        build()
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        OverviewPalette.pane(OverviewPalette.isDark(self)).setFill()
        bounds.fill()
    }

    /// The page is shown: an open Downloads view follows the app's downloads.
    func attach() {
        attached = true
        downloadsView?.start()
        powerView?.start()
        healthView?.start()
        intelView?.start()
        externalDisksView?.start()
        diskSpeedView?.start()
        networkSpeedView?.start()
        connectionHistoryView?.start()
        healthReportView?.start()
        screenToolsView?.start()
        quitAppsView?.start()
        crashHistoryView?.start()
        openPortsView?.start()
    }
    func detach() {
        attached = false
        downloadsView?.stop()
        powerView?.stop()
        healthView?.stop()
        intelView?.stop()
        externalDisksView?.stop()
        diskSpeedView?.stop()
        networkSpeedView?.stop()
        connectionHistoryView?.stop()
        healthReportView?.stop()
        screenToolsView?.stop()
        quitAppsView?.stop()
        crashHistoryView?.stop()
        openPortsView?.stop()
    }
    /// The app's downloads or Smart Power were bound after the page was made.
    func ownersChanged() {
        downloadsView?.ownersChanged()
        powerView?.ownersChanged()
        healthView?.ownersChanged()
        externalDisksView?.ownersChanged()
        diskSpeedView?.ownersChanged()
        networkSpeedView?.ownersChanged()
        connectionHistoryView?.ownersChanged()
        healthReportView?.ownersChanged()
        screenToolsView?.ownersChanged()
        quitAppsView?.ownersChanged()
        crashHistoryView?.ownersChanged()
        openPortsView?.ownersChanged()
    }

    func showDownloads() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = DownloadsView(downloads: downloads, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false
        view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        downloadsView = view
        if attached { view.start() }
        // The window's Tab loop led to Open; it now leads into the Downloads view.
        entry?.nextKeyView = view.firstControl
        window?.makeFirstResponder(view.linkControl)
    }

    func showSmartPower() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = SmartPowerView(power: smartPower, back: { [weak self] in self?.showGallery() }, awake: awake())
        view.translatesAutoresizingMaskIntoConstraints = false
        view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        powerView = view
        if attached { view.start() }
        // The window's Tab loop led to Open; it now leads into the Smart Power view.
        entry?.nextKeyView = view.firstControl
        window?.makeFirstResponder(view.firstControl)
    }

    func showDriveHealth() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = DriveHealthView(health: diskHealth, clock: healthClock,
                                   back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false
        view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        healthView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl
        window?.makeFirstResponder(view.firstControl)
    }

    func showIntelApps() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = IntelAppsView(environment: intelApps(), back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false
        view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        intelView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl
        window?.makeFirstResponder(view.firstControl)
    }

    func showExternalDisks() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = ExternalDisksView(controller: externalDisks, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        externalDisksView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }

    func showDiskSpeed() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = DiskSpeedView(controller: diskSpeed, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        diskSpeedView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }

    func showNetworkSpeed() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = NetworkSpeedView(controller: networkSpeed, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        networkSpeedView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }

    func showConnectionHistory() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = ConnectionHistoryView(controller: connectionHistory, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        connectionHistoryView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }
    func showHealthReport() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = HealthReportView(controller: healthReport, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        healthReportView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }
    func showScreenTools() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = ScreenToolsView(controller: screenTools, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        screenToolsView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }
    func showQuitApps() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = QuitAppsView(controller: quitApps, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        quitAppsView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }
    func showCrashHistory() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = CrashHistoryView(controller: crashHistory, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        crashHistoryView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }
    func showOpenPorts() {
        guard !toolOpen else { return }
        let entry = firstCard.previousKeyView
        let view = OpenPortsView(controller: openPorts, back: { [weak self] in self?.showGallery() })
        view.translatesAutoresizingMaskIntoConstraints = false; view.exitKeyView = exitKeyView
        galleryScroll.isHidden = true; addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
        openPortsView = view
        if attached { view.start() }
        entry?.nextKeyView = view.firstControl; window?.makeFirstResponder(view.firstControl)
    }

    func showGallery() {
        let shown: NSView?
        let entry: NSView?
        let returns: [(NSView?, NSButton)] = [
            (downloadsView, openButton), (powerView, powerButton), (healthView, healthButton), (intelView, intelButton),
            (healthReportView, healthReportButton), (connectionHistoryView, connectionHistoryButton), (networkSpeedView, networkSpeedButton),
            (diskSpeedView, diskSpeedButton), (externalDisksView, externalDisksButton),
            (openPortsView, openPortsButton), (crashHistoryView, crashHistoryButton), (quitAppsView, quitAppsButton), (screenToolsView, screenToolsButton)
        ]
        let focus: NSView = returns.first { $0.0 != nil }?.1 ?? firstCard
        if let view = healthReportView {
            entry = view.firstControl?.previousKeyView
            view.stop(); shown = view; healthReportView = nil
        } else if let view = connectionHistoryView {
            entry = view.firstControl?.previousKeyView
            view.stop(); shown = view; connectionHistoryView = nil
        } else if let view = networkSpeedView {
            entry = view.firstControl?.previousKeyView
            view.stop(); shown = view; networkSpeedView = nil
        } else if let view = diskSpeedView {
            entry = view.firstControl?.previousKeyView
            view.stop(); shown = view; diskSpeedView = nil
        } else if let view = externalDisksView {
            entry = view.firstControl?.previousKeyView
            view.stop(); shown = view; externalDisksView = nil
        } else if let view = openPortsView {
            entry = view.firstControl?.previousKeyView; view.stop(); shown = view; openPortsView = nil
        } else if let view = crashHistoryView {
            entry = view.firstControl?.previousKeyView; view.stop(); shown = view; crashHistoryView = nil
        } else if let view = quitAppsView {
            entry = view.firstControl?.previousKeyView; view.stop(); shown = view; quitAppsView = nil
        } else if let view = screenToolsView {
            entry = view.firstControl?.previousKeyView
            view.stop(); shown = view; screenToolsView = nil
        } else if let view = downloadsView {
            entry = view.firstControl?.previousKeyView
            view.stop()
            shown = view
            downloadsView = nil
        } else if let view = powerView {
            entry = view.firstControl?.previousKeyView
            view.stop()
            shown = view
            powerView = nil
        } else if let view = healthView {
            entry = view.firstControl?.previousKeyView
            view.stop()
            shown = view
            healthView = nil
        } else if let view = intelView {
            entry = view.firstControl?.previousKeyView
            view.stop()
            shown = view
            intelView = nil
        } else {
            return
        }
        shown?.removeFromSuperview()
        galleryScroll.isHidden = false
        entry?.nextKeyView = firstCard
        window?.makeFirstResponder(focus)
    }

    private func build() {
        let title = NSTextField(labelWithString: "Extensions")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.setAccessibilityIdentifier("extensions.title")
        let subtitle = NSTextField(labelWithString: "Extra tools for your Mac.")
        subtitle.font = .systemFont(ofSize: 15)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setAccessibilityIdentifier("extensions.subtitle")

        configure(openButton, id: "extensions.downloads.open", help: "Opens Downloads", action: #selector(openClicked(_:)))
        configure(powerButton, id: "extensions.smartPower.open", help: "Opens Smart Power", action: #selector(powerClicked(_:)))
        configure(healthButton, id: "extensions.driveHealth.open", help: "Opens Drive Health", action: #selector(healthClicked(_:)))
        configure(intelButton, id: "extensions.intelApps.open", help: "Opens Intel Apps", action: #selector(intelClicked(_:)))
        configure(healthReportButton, id: "extensions.healthReport.open", help: "Opens Mac Report", action: #selector(healthReportClicked(_:)))
        configure(connectionHistoryButton, id: "extensions.connectionHistory.open", help: "Opens Connection History", action: #selector(connectionHistoryClicked(_:)))
        configure(networkSpeedButton, id: "extensions.networkSpeed.open", help: "Opens Network Speed", action: #selector(networkSpeedClicked(_:)))
        configure(diskSpeedButton, id: "extensions.diskSpeed.open", help: "Opens Disk Speed", action: #selector(diskSpeedClicked(_:)))
        configure(externalDisksButton, id: "extensions.externalDisks.open", help: "Opens External Disks", action: #selector(externalDisksClicked(_:)))
        configure(openPortsButton, id: "extensions.openPorts.open", help: "Opens Open Ports", action: #selector(openPortsClicked(_:)))
        configure(crashHistoryButton, id: "extensions.crashHistory.open", help: "Opens Crash History", action: #selector(crashHistoryClicked(_:)))
        configure(quitAppsButton, id: "extensions.quitApps.open", help: "Opens Quit Apps Safely", action: #selector(quitAppsClicked(_:)))
        configure(screenToolsButton, id: "extensions.screenTools.open", help: "Opens Screen Tools", action: #selector(screenToolsClicked(_:)))
        configure(suggestButton, id: "extensions.suggest", help: "Opens a new message to Haris in your mail app",
                  action: #selector(suggestClicked(_:)))
        zip(cardButtons, cardButtons.dropFirst()).forEach { $0.nextKeyView = $1 }

        // Three cards a row, so each keeps room for its words and button.
        // Owner, 2026-11-02 (#572): reports and health, disks, network, apps and power, then the screen and your idea.
        let all = [
            card(id: "healthReport", symbol: "doc.richtext", tint: .controlAccentColor, title: "Mac Report",
                 text: "Preview and save a private current-state PDF.", button: healthReportButton),
            card(id: "driveHealth", symbol: "heart.text.square", tint: .systemOrange, title: "Drive Health",
                 text: "Check what your startup drive reports about itself.", button: healthButton),
            card(id: "crashHistory", symbol: "exclamationmark.triangle", tint: .controlAccentColor, title: "Crash History",
                 text: "Read available crash and unexpected-restart reports.", button: crashHistoryButton),
            card(id: "externalDisks", symbol: "eject", tint: .controlAccentColor, title: "External Disks",
                 text: "Eject external disks and see apps that may be using them.", button: externalDisksButton),
            card(id: "diskSpeed", symbol: "speedometer", tint: .controlAccentColor, title: "Disk Speed",
                 text: "Measure sequential file speed in a folder you choose.", button: diskSpeedButton),
            card(id: "downloads", symbol: "arrow.down.circle", tint: .controlAccentColor, title: "Downloads",
                 text: "Download files with pause and resume.", button: openButton),
            card(id: "networkSpeed", symbol: "network", tint: .controlAccentColor, title: "Network Speed",
                 text: "Test download, upload and connection responsiveness.", button: networkSpeedButton),
            card(id: "connectionHistory", symbol: "clock.arrow.circlepath", tint: .controlAccentColor, title: "Connection History",
                 text: "Keep an optional local connection timeline.", button: connectionHistoryButton),
            card(id: "openPorts", symbol: "cable.connector", tint: .controlAccentColor, title: "Open Ports",
                 text: "See local ports used by your own processes.", button: openPortsButton),
            card(id: "quitApps", symbol: "power", tint: .controlAccentColor, title: "Quit Apps Safely",
                 text: "Close chosen apps normally, keeping your exceptions open.", button: quitAppsButton),
            card(id: "intelApps", symbol: "cpu", tint: .controlAccentColor, title: "Intel Apps",
                 text: "Find apps that still need Rosetta.", button: intelButton),
            card(id: "smartPower", symbol: "bolt", tint: .systemGreen, title: "Smart Power",
                 text: "Keep your Mac awake when you need it.", button: powerButton),
            card(id: "screenTools", symbol: "display", tint: .controlAccentColor, title: "Screen Tools",
                 text: "A cleaning screen and a manual pixel check.", button: screenToolsButton),
            card(id: "idea", symbol: "lightbulb", tint: .secondaryLabelColor, title: "Your idea",
                 text: "Tell us what Haris should do next.", button: suggestButton)
        ]
        let rows = stride(from: 0, to: all.count, by: 3).map { start -> NSStackView in
            var views = Array(all[start..<min(start + 3, all.count)])
            while views.count < 3 { views.append(NSView()) }
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.alignment = .top
            row.spacing = 14
            return row
        }
        let cards = NSStackView(views: rows)
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 14
        rows.forEach { $0.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true }

        gallery.setViews([title, subtitle, cards], in: .top)
        gallery.orientation = .vertical
        gallery.alignment = .leading
        gallery.spacing = 6
        gallery.setCustomSpacing(22, after: subtitle)
        gallery.setAccessibilityIdentifier("extensions.gallery")
        gallery.translatesAutoresizingMaskIntoConstraints = false
        galleryScroll.hasVerticalScroller = true; galleryScroll.autohidesScrollers = true; galleryScroll.drawsBackground = false
        galleryScroll.setAccessibilityIdentifier("extensions.gallery.scroll")
        galleryScroll.translatesAutoresizingMaskIntoConstraints = false; addSubview(galleryScroll)
        let document = GalleryDocument(); document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(gallery); galleryScroll.documentView = document
        NSLayoutConstraint.activate([
            galleryScroll.leadingAnchor.constraint(equalTo: leadingAnchor), galleryScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            galleryScroll.topAnchor.constraint(equalTo: topAnchor), galleryScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.widthAnchor.constraint(equalTo: galleryScroll.contentView.widthAnchor),
            gallery.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 32),
            gallery.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -32),
            gallery.topAnchor.constraint(equalTo: document.topAnchor, constant: 44),
            gallery.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24),
            cards.widthAnchor.constraint(equalTo: gallery.widthAnchor)
        ])
    }

    private final class GalleryDocument: NSView { override var isFlipped: Bool { true } }

    private func configure(_ button: NSButton, id: String, help: String, action: Selector?) {
        button.bezelStyle = .rounded
        button.setAccessibilityIdentifier(id)
        button.setAccessibilityHelp(help)
        button.toolTip = help
        button.target = self
        button.action = action
    }

    private func card(id: String, symbol: String, tint: NSColor, title: String, text: String, button: NSButton) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = tint
        icon.symbolConfiguration = .init(pointSize: 22, weight: .regular)
        icon.setAccessibilityElement(false)
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        let words = NSTextField(wrappingLabelWithString: text)
        words.font = .systemFont(ofSize: 13)
        words.textColor = .secondaryLabelColor
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let content = NSStackView(views: [icon, name, words, button])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.setCustomSpacing(10, after: icon)
        content.setCustomSpacing(14, after: words)
        content.translatesAutoresizingMaskIntoConstraints = false
        let card = CardView()
        card.setAccessibilityIdentifier("extensions.card.\(id)")
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel(title)
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -16),
            words.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            content.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -16),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 168)
        ])
        return card
    }

    @objc private func healthReportClicked(_ sender: NSButton) { showHealthReport() }
    @objc private func connectionHistoryClicked(_ sender: NSButton) { showConnectionHistory() }
    @objc private func networkSpeedClicked(_ sender: NSButton) { showNetworkSpeed() }
    @objc private func diskSpeedClicked(_ sender: NSButton) { showDiskSpeed() }
    @objc private func externalDisksClicked(_ sender: NSButton) { showExternalDisks() }
    @objc private func openClicked(_ sender: NSButton) { showDownloads() }
    @objc private func powerClicked(_ sender: NSButton) { showSmartPower() }
    @objc private func healthClicked(_ sender: NSButton) { showDriveHealth() }
    @objc private func intelClicked(_ sender: NSButton) { showIntelApps() }
    @objc private func openPortsClicked(_ sender: NSButton) { showOpenPorts() }
    @objc private func crashHistoryClicked(_ sender: NSButton) { showCrashHistory() }
    @objc private func quitAppsClicked(_ sender: NSButton) { showQuitApps() }
    @objc private func screenToolsClicked(_ sender: NSButton) { showScreenTools() }
    @objc private func suggestClicked(_ sender: NSButton) { suggest() }

    /// The Overview's card look: rounded, filled and outlined for light and dark.
    class CardView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let dark = OverviewPalette.isDark(self)
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
            OverviewPalette.card(dark).setFill()
            path.fill()
            OverviewPalette.border(dark).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }
}

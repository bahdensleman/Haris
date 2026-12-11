import AppKit
import BatteryBarCore

/// Every native effect of the Full Disk Access sheet (1.1.1 T1), injected so
/// tests never probe the owner's access, open System Settings or relaunch Haris.
struct FullDiskAccessEnvironment {
    var granted: () -> Bool
    var openSettings: () -> Void
    var relaunch: () -> Void
    /// Runs `work` every `seconds` until the returned function is called.
    var every: (Double, @escaping () -> Void) -> (() -> Void)
    /// Runs `work` once after `seconds`, unless the returned function is called first.
    var after: (Double, @escaping () -> Void) -> (() -> Void)

    /// Privacy & Security › Full Disk Access.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// Access already on: nothing is asked.
    static let granted = FullDiskAccessEnvironment(granted: { true }, openSettings: {}, relaunch: {},
                                                   every: { _, _ in {} }, after: { _, _ in {} })
    /// Nothing granted, nothing opened: for compositions that don't ask.
    static let inert = FullDiskAccessEnvironment(granted: { false }, openSettings: {}, relaunch: {},
                                                 every: { _, _ in {} }, after: { _, _ in {} })

    static func live() -> FullDiskAccessEnvironment {
        FullDiskAccessEnvironment(granted: FullDiskAccess.live, openSettings: { NSWorkspace.shared.open(settingsURL) },
            relaunch: relaunchHaris,
            every: { seconds, work in
                let timer = Timer(timeInterval: seconds, repeats: true) { _ in work() }
                timer.tolerance = seconds / 4
                RunLoop.main.add(timer, forMode: .common)
                return { timer.invalidate() }
            },
            after: { seconds, work in
                let timer = Timer(timeInterval: seconds, repeats: false) { _ in work() }
                timer.tolerance = 0.2
                RunLoop.main.add(timer, forMode: .common)
                return { timer.invalidate() }
            })
    }

    /// macOS may give a running app Full Disk Access only once it opens again:
    /// a small shell waits until this Haris has quit, then opens the same copy.
    /// `$0` the app to open, `$1` the process to wait for, `$2` how many 0.2 s waits.
    /// A quit that was refused or is still waiting gives up (status 3): Haris is never reopened later out of the blue.
    static let relaunchScript = "n=0; while /bin/kill -0 \"$1\" 2>/dev/null; do [ \"$n\" -ge \"$2\" ] && exit 3; n=$((n+1)); /bin/sleep 0.2; done; exec /usr/bin/open \"$0\""
    static let relaunchTries = 50
    static func relaunchHaris() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", relaunchScript, Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier),
                          String(relaunchTries)]
        guard (try? task.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}

/// The sheet that asks once for Full Disk Access (approved mockup, 2026-10-22).
final class FullDiskAccessSheet: NSPanel {
    /// First run (or Allow access), or before a manual Disk scan.
    enum Kind { case intro, scan }
    static let title = "Let Haris measure all your folders"
    static let body = "macOS protects Documents, Desktop, Downloads and iCloud Drive. Give Haris Full Disk Access once, and it can measure them without asking again. Haris only reads sizes. It never opens, uploads or changes your files."
    static let steps = ["Click Open System Settings", "Turn on Haris in Full Disk Access", "Come back here. Haris notices by itself"]
    static let scanTitle = "Measure protected folders too?"
    static let scanBody = "With Full Disk Access, Haris measures everything without asking. Scan anyway, and macOS may ask about each protected folder."
    static let waiting = "Waiting for access…"
    static let granted = "Full Disk Access is on."

    var onNotNow: () -> Void = {}
    var onOpen: () -> Void = {}
    var onReopen: () -> Void = {}
    var onScanAnyway: () -> Void = {}
    private let status = FullDiskAccessSheet.label(waiting, id: "access.status", size: 12, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let done = NSImageView()
    private let reopen = NSButton(title: "Already turned it on? Reopen Haris", target: nil, action: nil)
    private let notNow = NSButton(title: "Not now", target: nil, action: nil)
    private let scanAnyway = NSButton(title: "Scan anyway", target: nil, action: nil)
    private let open = NSButton(title: "Open System Settings", target: nil, action: nil)
    private var state = NSStackView()
    private var isOn = false

    init(kind: Kind = .intro) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        // Quitting, or Reopen Haris, goes ahead while the sheet shows.
        preventsApplicationTerminationWhenModal = false
        let icon = NSImageView(image: NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 22, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        let title = Self.label(kind == .intro ? Self.title : Self.scanTitle, id: "access.title", size: 16, weight: .semibold)
        let header = NSStackView(views: [icon, title]).horizontal(spacing: 12)
        let body = NSTextField(wrappingLabelWithString: kind == .intro ? Self.body : Self.scanBody)
        body.font = .systemFont(ofSize: 13)
        body.textColor = .secondaryLabelColor
        body.setAccessibilityIdentifier("access.body")
        let steps = NSStackView(views: Self.steps.enumerated().map { index, step in
            Self.label("\(index + 1)   \(step)", id: "access.step.\(index + 1)", size: 13)
        }).vertical(spacing: 6)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.startAnimation(nil)
        done.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
        done.contentTintColor = .systemGreen
        done.isHidden = true
        state = NSStackView(views: [spinner, done, status]).horizontal(spacing: 6)
        // Before a scan, the waiting line shows only once System Settings was opened.
        state.isHidden = kind == .scan
        reopen.isBordered = false
        reopen.contentTintColor = .linkColor
        reopen.font = .systemFont(ofSize: 12)
        reopen.isHidden = true
        reopen.setAccessibilityIdentifier("access.reopen")
        for (button, id, action) in [(reopen, "access.reopen", #selector(reopenClicked(_:))),
                                     (notNow, "access.notNow", #selector(notNowClicked(_:))),
                                     (scanAnyway, "access.scanAnyway", #selector(scanAnywayClicked(_:))),
                                     (open, "access.open", #selector(openClicked(_:)))] {
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(id)
        }
        for button in [notNow, scanAnyway, open] { button.bezelStyle = .rounded }
        if kind == .scan { notNow.title = "Cancel" }
        notNow.keyEquivalent = "\u{1b}"
        open.keyEquivalent = "\r"
        notNow.nextKeyView = kind == .scan ? scanAnyway : open; scanAnyway.nextKeyView = open
        open.nextKeyView = reopen; reopen.nextKeyView = notNow
        initialFirstResponder = open
        let buttons = NSStackView(views: [NSView(), notNow] + (kind == .scan ? [scanAnyway] : []) + [open]).horizontal(spacing: 8)
        let stack = NSStackView(views: [header, body] + (kind == .intro ? [steps] : []) + [state, reopen, buttons]).vertical(spacing: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            body.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        // Fit the sheet to its copy, with no empty band above the buttons.
        content.frame.size.width = 480
        content.layoutSubtreeIfNeeded()
        setContentSize(NSSize(width: 480, height: ceil(stack.fittingSize.height) + 44))
    }

    required init?(coder: NSCoder) { nil }

    /// System Settings was opened: offer to reopen Haris, in case macOS wants that first.
    func showOpened() {
        guard !isOn else { return }
        reopen.isHidden = false
        state.isHidden = false
    }

    /// Access is on: say so; the only button left closes the sheet.
    func showGranted() {
        isOn = true
        spinner.stopAnimation(nil)
        done.isHidden = false
        status.stringValue = Self.granted
        state.isHidden = false
        reopen.isHidden = true
        notNow.isHidden = true
        scanAnyway.isHidden = true
        open.title = "Done"
    }

    private static func label(_ text: String, id: String, size: CGFloat, weight: NSFont.Weight = .regular,
                              color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.setAccessibilityIdentifier(id)
        return label
    }

    @objc private func notNowClicked(_ sender: NSButton) { onNotNow() }
    @objc private func openClicked(_ sender: NSButton) { isOn ? onNotNow() : onOpen() }
    @objc private func reopenClicked(_ sender: NSButton) { onReopen() }
    @objc private func scanAnywayClicked(_ sender: NSButton) { onScanAnyway() }
}

private extension NSStackView {
    func vertical(spacing: CGFloat) -> NSStackView {
        orientation = .vertical; alignment = .leading; self.spacing = spacing; return self
    }
    func horizontal(spacing: CGFloat) -> NSStackView {
        orientation = .horizontal; alignment = .centerY; self.spacing = spacing; return self
    }
}

/// Shows the sheet over a window and follows it: it checks for the grant by
/// itself while open, and closes itself shortly after access is on. Main thread only.
final class FullDiskAccessPrompt {
    static let checkEvery: Double = 2
    static let closeAfter: Double = 1.5
    private let environment: FullDiskAccessEnvironment
    private(set) var sheet: FullDiskAccessSheet?
    /// Told once when the sheet closes, with whether access is on.
    var onClose: (Bool) -> Void = { _ in }
    private var stopChecks: (() -> Void)?
    private var cancelClose: (() -> Void)?
    private var granted = false
    private var presented = false
    private var relaunching = false
    private let kind: FullDiskAccessSheet.Kind
    /// The scan sheet's Scan anyway, after it closed.
    var onScanAnyway: () -> Void = {}

    init(environment: FullDiskAccessEnvironment, kind: FullDiskAccessSheet.Kind = .intro) {
        self.environment = environment
        self.kind = kind
    }
    deinit { stopChecks?(); cancelClose?() }

    /// False when a sheet is already showing on `window`, or this prompt was already shown.
    @discardableResult func present(over window: NSWindow) -> Bool {
        guard !presented, window.attachedSheet == nil,
              !NSApp.windows.contains(where: { $0.sheetParent === window }) else { return false }
        presented = true
        let sheet = FullDiskAccessSheet(kind: kind)
        self.sheet = sheet
        sheet.onNotNow = { [weak self] in self?.close() }
        sheet.onOpen = { [weak self] in
            self?.environment.openSettings()
            self?.sheet?.showOpened()
        }
        sheet.onScanAnyway = { [weak self] in
            guard let self else { return }
            self.close()
            self.onScanAnyway()
        }
        sheet.onReopen = { [weak self] in
            guard let self, !self.relaunching else { return }
            self.relaunching = true
            self.environment.relaunch()
        }
        stopChecks = environment.every(Self.checkEvery) { [weak self] in self?.check() }
        // However the sheet ends, by a button, the window or AppKit itself, the checks stop.
        window.beginSheet(sheet) { [weak self] _ in self?.finish() }
        return true
    }

    private func check() {
        guard sheet != nil, !granted, environment.granted() else { return }
        granted = true
        stopChecks?(); stopChecks = nil
        sheet?.showGranted()
        cancelClose = environment.after(Self.closeAfter) { [weak self] in self?.close() }
    }

    /// Closes the sheet, if it shows; `onClose` is told once.
    func close() {
        guard let sheet else { return }
        sheet.sheetParent?.endSheet(sheet)
        finish()
    }

    private func finish() {
        guard let sheet else { return }
        self.sheet = nil
        stopChecks?(); stopChecks = nil
        cancelClose?(); cancelClose = nil
        sheet.orderOut(nil)
        onClose(granted)
    }
}

/// Where the first-run flag is kept: once shown, the sheet never comes back.
protocol FullDiskAccessIntroPersistence {
    func load() -> Bool
    func save(_ shown: Bool)
}

struct FullDiskAccessIntroDefaults: FullDiskAccessIntroPersistence {
    static let key = "fullDiskAccess.introShown.v1"
    let defaults: UserDefaults
    func load() -> Bool { defaults.bool(forKey: Self.key) }
    func save(_ shown: Bool) { defaults.set(shown, forKey: Self.key) }
}

/// Shows the Full Disk Access sheet once, the first time the person opens
/// Haris after an install or an update, while access is missing. Like the
/// install nudge: always deferred, never over another modal, never while
/// quitting; a login launch waits until the person opens the window. Main thread only.
final class FullDiskAccessIntro {
    private let persistence: FullDiskAccessIntroPersistence
    private let granted: () -> Bool
    private let present: () -> Bool
    private let schedule: (@escaping () -> Void) -> Void
    private let canPresent: () -> Bool
    private let terminating: () -> Bool
    private lazy var shown = persistence.load()
    private var pending = false

    /// `present` shows the sheet over the open window and returns false when it can't.
    init(persistence: FullDiskAccessIntroPersistence, granted: @escaping () -> Bool, present: @escaping () -> Bool,
         schedule: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         canPresent: @escaping () -> Bool = { true }, terminating: @escaping () -> Bool = { false }) {
        self.persistence = persistence; self.granted = granted; self.present = present
        self.schedule = schedule; self.canPresent = canPresent; self.terminating = terminating
    }

    func launched(_ reason: WindowLaunchReason) {
        if reason == .manual { userOpened() }
    }

    /// Always deferred out of the caller; repeated requests share one.
    func userOpened() {
        guard !shown, !pending else { return }
        pending = true
        schedule { [weak self] in self?.show() }
    }

    private func show() {
        pending = false
        // Another modal window or a quit: wait for the next time the person opens Haris.
        guard !shown, !terminating(), canPresent() else { return }
        // Access already on: nothing to ask, now or later.
        if granted() || present() {
            shown = true
            persistence.save(true)
        }
    }
}

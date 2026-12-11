import AppKit
import BatteryBarCore

/// What Reports' saved history is doing, as the report states it.
enum ReportsHistoryState: Equatable { case saved, saveFailed, loadFailed, newerVersion }

/// Task 1.12 (report only): a fixed, typed set of details. Only these lines
/// exist; nothing is collected for it, and no free text from the system is copied.
struct ProblemReport: Equatable {
    enum Architecture: String {
        case arm64, x86_64, unknown
        static var current: Architecture {
            #if arch(arm64)
            return .arm64
            #elseif arch(x86_64)
            return .x86_64
            #else
            return .unknown
            #endif
        }
    }

    let lines: [String]
    var text: String { lines.joined(separator: "\n") }

    /// A new message to support with room to write above the details. No other header.
    var mailURL: URL {
        var mail = URLComponents()
        mail.scheme = "mailto"
        mail.path = SupportMail.address
        mail.queryItems = [URLQueryItem(name: "subject", value: "Haris problem report"),
                           URLQueryItem(name: "body", value: "\r\n\r\n\r\n--\r\n" + lines.joined(separator: "\r\n"))]
        return mail.url!
    }

    static func make(version: String?, build: String?, system: OperatingSystemVersion, architecture: Architecture,
                     driveHealth: DiskHealthState?, notifications: NotificationPermission?,
                     history: ReportsHistoryState?) -> ProblemReport {
        var macOS = "\(system.majorVersion).\(system.minorVersion)"
        if system.patchVersion > 0 { macOS += ".\(system.patchVersion)" }
        var lines = ["Haris \(safe(version)) (\(safe(build)))", "macOS \(macOS) · \(architecture.rawValue)"]
        lines.append("Drive health: " + (driveHealth.map(DiskHealthText.summary) ?? "Not checked yet"))
        if let notifications { lines.append("Notifications: " + word(notifications)) }
        if let history { lines.append("Reports history: " + word(history)) }
        return ProblemReport(lines: lines)
    }

    /// Version text from the bundle, kept only when it looks like a version.
    static func safe(_ text: String?) -> String {
        guard let text, (1...32).contains(text.count),
              text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) }) else { return "unknown" }
        return text
    }

    private static func word(_ permission: NotificationPermission) -> String {
        switch permission {
        case .authorized: return "Allowed"
        case .denied: return "Not allowed"
        case .notDetermined: return "Not asked yet"
        case .unavailable: return "Not available in this copy"
        }
    }
    private static func word(_ history: ReportsHistoryState) -> String {
        switch history {
        case .saved: return "Saved"
        case .saveFailed: return "Couldn't save"
        case .loadFailed: return "Couldn't read"
        case .newerVersion: return "Saved by a newer version"
        }
    }
}

/// The Report a Problem panel: one frozen report per opening, shown in full,
/// and sent to Mail only on Open in Mail. Main thread only.
final class ProblemReporter: NSObject, NSWindowDelegate {
    private(set) var panel: NSPanel?
    private let snapshot: () -> ProblemReport
    private let open: (URL) -> Bool
    private let present: (NSWindow) -> Void
    private var report: ProblemReport?
    private var stopped = false
    private let error = NSTextField(wrappingLabelWithString: "")

    /// `open` returns false when no mail app took the message.
    init(snapshot: @escaping () -> ProblemReport, open: @escaping (URL) -> Bool,
         present: @escaping (NSWindow) -> Void = { NSApp.activate(ignoringOtherApps: true); $0.makeKeyAndOrderFront(nil) }) {
        self.snapshot = snapshot; self.open = open; self.present = present
    }

    func show() {
        guard !stopped else { return }
        if let panel { present(panel); return }
        let report = snapshot()
        self.report = report
        let panel = makePanel(report)
        self.panel = panel
        present(panel)
    }

    func shutdown() {
        stopped = true
        close()
    }

    private func close() {
        report = nil
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSPanel) === panel else { return }
        report = nil; panel = nil
    }

    @objc private func cancel(_ sender: Any?) { close() }

    @objc private func openInMail(_ sender: NSButton) {
        guard !stopped, let report, let panel, sender.window === panel else { return }
        if open(report.mailURL) {
            close()
        } else {
            error.stringValue = "Couldn't open your mail app. Email \(SupportMail.address) and include these details."
            error.isHidden = false
        }
    }

    private func makePanel(_ report: ProblemReport) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled, .closable],
                            backing: .buffered, defer: true)
        panel.title = "Report a Problem"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let intro = NSTextField(wrappingLabelWithString: "Haris adds these details to a new email. You write what happened, then send it from Mail.")
        intro.font = .systemFont(ofSize: 12); intro.textColor = .secondaryLabelColor
        let preview = NSTextField(wrappingLabelWithString: report.text)
        preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        preview.isSelectable = true
        preview.setAccessibilityIdentifier("report.preview")
        let box = NSBox()
        box.boxType = .custom; box.cornerRadius = 8; box.borderWidth = 0
        box.fillColor = .quaternaryLabelColor.withAlphaComponent(0.08)
        box.contentViewMargins = NSSize(width: 12, height: 10)
        box.contentView = preview
        let excluded = NSTextField(wrappingLabelWithString: "Not included: files, logs, app names or device names.")
        excluded.font = .systemFont(ofSize: 12); excluded.textColor = .secondaryLabelColor
        excluded.setAccessibilityIdentifier("report.excluded")
        error.font = .systemFont(ofSize: 12); error.textColor = .systemRed
        error.stringValue = ""; error.isHidden = true
        error.setAccessibilityIdentifier("report.error")
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        cancel.setAccessibilityIdentifier("report.cancel")
        let send = NSButton(title: "Open in Mail", target: self, action: #selector(openInMail(_:)))
        send.keyEquivalent = "\r"
        send.setAccessibilityIdentifier("report.open")
        for button in [cancel, send] { button.bezelStyle = .rounded }
        let buttons = NSStackView(views: [NSView(), cancel, send])
        buttons.orientation = .horizontal; buttons.spacing = 8
        let stack = NSStackView(views: [intro, box, excluded, error, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 460),
            box.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            intro.widthAnchor.constraint(equalTo: box.widthAnchor), excluded.widthAnchor.constraint(equalTo: box.widthAnchor),
            error.widthAnchor.constraint(equalTo: box.widthAnchor)
        ])
        panel.contentView = content
        panel.initialFirstResponder = send
        panel.center()
        return panel
    }
}
